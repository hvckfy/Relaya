import AppKit
import Observation
import RelayaCore
import SwiftUI

/// Открытая вкладка: терминал, файлы (SFTP), VNC или RDP.
struct Session: Identifiable, Hashable {
    enum Kind {
        case terminal(SessionController)
        case files(SFTPTab)
        case vnc(VNCSession)
        case rdp(RDPSession)
        /// Окно tmux в control mode (`tmux -CC`).
        case tmux(TmuxWindow)
    }

    let id = UUID()
    let kind: Kind

    /// SSH-хост вкладки (для терминала и файлов).
    var host: SSHHost? {
        switch kind {
        case .terminal(let c): c.host
        case .files(let t): t.host
        case .tmux(let w): w.client.host
        case .vnc, .rdp: nil
        }
    }

    var controller: SessionController? {
        if case .terminal(let c) = kind { return c }
        return nil
    }

    @MainActor var title: String {
        switch kind {
        case .terminal(let c): c.host.alias
        case .files(let t): t.host.alias
        case .vnc(let s): s.desktop.name.isEmpty ? s.desktop.address : s.desktop.name
        case .rdp(let s): s.desktop.name.isEmpty ? s.desktop.address : s.desktop.name
        case .tmux(let w): w.name.isEmpty ? w.client.host.alias : "\(w.client.host.alias) · \(w.name)"
        }
    }

    var systemImage: String {
        switch kind {
        case .terminal: "terminal"
        case .files: "folder"
        case .vnc: "display"
        case .rdp: "pc"
        case .tmux: "rectangle.stack"
        }
    }

    static func == (a: Session, b: Session) -> Bool { a.id == b.id }
    func hash(into h: inout Hasher) { h.combine(id) }
}

/// Что показывает левое меню.
enum SidebarMode: String, CaseIterable, Identifiable {
    case ssh, sftp, vnc, rdp
    var id: String { rawValue }
    var title: String { rawValue.uppercased() }
}

/// Раздел в основной области окна.
enum Screen: Hashable {
    case hosts, keys, tunnels, snippets, desktops, agents
}

/// Запуск мастера «Вход по ключу».
struct KeyWizardRequest: Identifiable {
    let id = UUID()
    let host: SSHHost
}

/// Открытие редактора хоста: `original == nil` — новый хост, `draft` — начальные значения полей.
struct EditorRequest: Identifiable {
    let id = UUID()
    let original: SSHHost?
    let draft: SSHHost

    init(original: SSHHost?, draft: SSHHost? = nil) {
        self.original = original
        self.draft = draft ?? original ?? SSHHost(alias: "")
    }
}

@MainActor
@Observable
final class AppModel {
    let store = SSHConfigStore()
    let keychain = KeychainStore()
    let settings = AppSettings()
    let sync = SyncManager()
    @ObservationIgnored lazy var tunnels = TunnelManager(askpassExecutable: askpassExecutable)

    var screen: Screen = .hosts
    var keyWizard: KeyWizardRequest?
    /// Режим левого меню: SSH, SFTP, VNC или RDP.
    var sidebarMode: SidebarMode = SidebarMode(rawValue: UserDefaults.standard.string(forKey: "sidebarMode") ?? "") ?? .ssh {
        didSet { UserDefaults.standard.set(sidebarMode.rawValue, forKey: "sidebarMode") }
    }
    var selectedDesktopID: RemoteDesktop.ID?
    /// Редактор подключения VNC/RDP.
    var desktopEditor: RemoteDesktop?
    var sftpHost: SSHHost?
    var snippetPalette = false
    /// Сниппет, выбранный в палитре ⌘K, — открывается в окне сниппетов сразу.
    var paletteSnippet: Snippet?
    /// Палитра команд ⌘K.
    var commandPalette = false
    /// Недавние пункты палитры (id), сверху при пустом запросе.
    var paletteRecents: [String] = UserDefaults.standard.stringArray(forKey: "paletteRecents") ?? [] {
        didSet { UserDefaults.standard.set(paletteRecents, forKey: "paletteRecents") }
    }
    var desktops: [RemoteDesktop] = RemoteDesktopStore().load() {
        didSet { saveList { try RemoteDesktopStore().save(desktops) } }
    }
    var desktopStatus: [RemoteDesktop.ID: String] = [:]
    var snippets: [Snippet] = SnippetStore().load() {
        didSet { saveList { try SnippetStore().save(snippets) } }
    }
    var showOnboarding = !UserDefaults.standard.bool(forKey: "onboardingDone") && !RelayaPaths.isDemo

    var hosts: [SSHHost] = []
    private(set) var configDocument: SSHConfigDocument?
    var loadError: String?
    var searchText = ""
    /// Выбранные метки: показываются хосты, у которых есть все из них.
    var tagFilter: Set<String> = []

    var selectedHostID: SSHHost.ID?
    var sessions: [Session] = []
    /// Ввод из одного терминала рассылается во все остальные (кроме исключённых).
    var broadcastInput = false
    var broadcastExcluded: Set<Session.ID> = []
    /// Все терминалы одновременно, сеткой.
    var gridMode = false {
        didSet { if gridMode { tileLayout = currentLayout } }
    }
    /// Раскладка плиток; закрытые вкладки убираются, новые добавляются при каждом показе.
    var tileLayout: TileLayout<Session.ID>?
    /// Вкладка или плитка, которую сейчас перетаскивают.
    @ObservationIgnored var draggingSessionID: Session.ID?

    var currentLayout: TileLayout<Session.ID>? {
        let ids = tileableSessions.map(\.id)
        return tileLayout?.synced(with: ids) ?? .automatic(ids)
    }

    /// Пристыковать вкладку `id` к краю плитки `target` (nil — к краю всей сетки).
    /// Из обычного режима — сетка из активной вкладки и перетащенной.
    func dock(_ id: Session.ID, at edge: TileLayout<Session.ID>.Edge, of target: Session.ID?) {
        guard tileableSessions.contains(where: { $0.id == id }) else { return }
        var base = gridMode ? currentLayout : activeSessionID.map { TileLayout.leaf($0) }
        if base == nil { base = .leaf(id) }
        tileLayout = base?.inserting(id, at: edge, of: target)
        gridMode = (tileLayout?.ids.count ?? 0) >= 2
        activeSessionID = id
    }

    func swapTiles(_ a: Session.ID, _ b: Session.ID) {
        tileLayout = currentLayout?.swapping(a, b)
    }

    /// ⌘D / ⇧⌘D (как в iTerm2): ещё одна вкладка того же хоста — справа или снизу от активной плитки.
    func splitActive(_ edge: TileLayout<Session.ID>.Edge) {
        guard let active = activeSession, let host = active.host else { return }
        let before = active.id
        if case .files = active.kind { openFiles(host, newTab: true) } else { connect(host) }
        guard let new = activeSessionID, new != before else { return }
        if !gridMode { tileLayout = .leaf(before) }
        dock(new, at: edge, of: before)
    }

    /// ⌥⌘стрелки: перейти в соседнюю плитку.
    func focusTile(_ edge: TileLayout<Session.ID>.Edge) {
        guard gridMode, let id = activeSessionID, let next = currentLayout?.neighbor(of: id, toward: edge) else { return }
        activeSessionID = next
        sessions.first { $0.id == next }?.controller?.focus()
    }

    // MARK: - Сохранённые раскладки

    /// Раскладка из хостов: «мои 4 сервера плитками» одной командой.
    typealias SavedLayout = LayoutStore.Saved

    /// Раскладки — в общем с Windows/Linux файле layouts.json; старые из UserDefaults переносятся один раз.
    var savedLayouts: [SavedLayout] = {
        if let data = UserDefaults.standard.data(forKey: "savedLayouts"),
            let old = try? JSONDecoder().decode([LegacySavedLayout].self, from: data)
        {
            let merged = LayoutStore.load() + old.map { SavedLayout(id: $0.id, name: $0.name, layout: $0.layout) }
            LayoutStore.save(merged)
            UserDefaults.standard.removeObject(forKey: "savedLayouts")
            return merged
        }
        return LayoutStore.load()
    }()
    {
        didSet { LayoutStore.save(savedLayouts) }
    }

    /// Прежний формат (UserDefaults) — только для переноса.
    private struct LegacySavedLayout: Codable {
        var id = UUID()
        var name: String
        var layout: TileLayout<String>
    }
    var savingLayout = false
    /// Раскладка, которую переименовывают (меню «Раскладки» → «Переименовать»).
    var renamingLayout: SavedLayout?

    /// Плитки терминалов → раскладка по алиасам хостов (файлы и рабочие столы не сохраняются).
    var layoutToSave: TileLayout<String>? {
        currentLayout?.map { id in sessions.first { $0.id == id }?.controller?.host.alias }
    }

    func saveLayout(named name: String) {
        guard let layout = layoutToSave else { return }
        savedLayouts.append(SavedLayout(name: name, layout: layout))
    }

    /// Открыть по вкладке на каждый хост раскладки и сразу расставить их плитками.
    func openLayout(_ saved: SavedLayout) {
        var opened: [String: [Session.ID]] = [:]
        for alias in saved.layout.ids {
            guard let host = hosts.first(where: { $0.alias == alias }) else { continue }
            connect(host)
            if let id = activeSessionID { opened[alias, default: []].append(id) }
        }
        var used: [String: Int] = [:]
        let mapped = saved.layout.map { alias -> Session.ID? in
            let n = used[alias, default: 0]
            used[alias] = n + 1
            return opened[alias].flatMap { $0.indices.contains(n) ? $0[n] : nil }
        }
        guard let mapped else { return }
        // Вкладки, открытые раньше, — ниже, отдельными рядами.
        let others = tileableSessions.map(\.id).filter { !mapped.ids.contains($0) }
        tileLayout = others.reduce(mapped) { $0.appending($1) }
        gridMode = (tileLayout?.ids.count ?? 0) >= 2
    }
    var terminalSessions: [Session] { sessions.filter { $0.controller != nil } }
    /// Вкладки, которые можно ставить плитками: терминалы и файлы SFTP.
    var tileableSessions: [Session] {
        sessions.filter {
            switch $0.kind {
            case .files, .tmux, .terminal: true
            case .vnc, .rdp: false
            }
        }
    }
    var activeSessionID: Session.ID?

    var editor: EditorRequest?
    struct HostDeletion {
        let alias: String
        let snapshot: SSHConfigDocument
    }

    var pendingDelete: HostDeletion?

    func confirmDeletion(of host: SSHHost) {
        guard let configDocument else {
            alertMessage = L("Не удалось прочитать ~/.ssh/config. Обновите список хостов и откройте редактор заново.")
            return
        }
        pendingDelete = HostDeletion(alias: host.alias, snapshot: configDocument)
    }
    var alertMessage: String?
    /// Удаление, ждущее подтверждения (UI-M1).
    var pendingRemoval: PendingDelete?

    /// Сохранение сниппетов и столов: ошибка записи показывается, а не теряется (Н16).
    private func saveList(_ save: () throws -> Void) {
        do { try save() } catch { alertMessage = error.localizedDescription }
    }
    /// Запуск (хосты, автостарт туннелей, синхронизация) уже выполнен — второе окно его не повторяет.
    @ObservationIgnored var started = false
    /// Хост, для которого запрошено имя новой группы.
    var newGroupFor: SSHHost?
    /// Ждёт подтверждения: запретить вход по паролю на хосте.
    var pendingDisablePassword: SSHHost?
    /// Разрешить вход по паролю — тоже с подтверждением: это ослабляет сервер (как на Windows/Linux).
    var pendingEnablePassword: SSHHost?

    /// Свёрнутые группы в sidebar — удобство одного пользователя, поэтому в UserDefaults, а не в конфиге.
    var collapsedGroups: Set<String> = Set(UserDefaults.standard.stringArray(forKey: "collapsedGroups") ?? []) {
        didSet { UserDefaults.standard.set(Array(collapsedGroups), forKey: "collapsedGroups") }
    }

    var hiddenAddressCards = SSHHostPresentation.hidden() {
        didSet { SSHHostPresentation.saveHidden(hiddenAddressCards) }
    }

    var hostCards: [SSHHost] { SSHHostPresentation.cards(hosts, hiding: hiddenAddressCards) }

    func hideAddressCard(_ alias: String) {
        guard SSHHostPresentation.isAddress(alias) else { return }
        hiddenAddressCards.insert(alias)
        if selectedHostID == alias { selectedHostID = nil }
    }

    func actionHost(_ id: String?) -> SSHHost? { SSHHostPresentation.actionHost(id, in: hosts) }

    var selectedHost: SSHHost? { actionHost(selectedHostID) }
    var selectedDesktop: RemoteDesktop? { desktops.first { $0.id == selectedDesktopID } }

    /// Рабочие столы VNC и RDP с учётом поиска.
    var visibleDesktops: [RemoteDesktop] {
        let q = searchText.trimmingCharacters(in: .whitespaces).lowercased()
        return desktops.filter { d in
            q.isEmpty || d.name.lowercased().contains(q) || d.summary.lowercased().contains(q)
        }
    }

    /// Рабочие столы по группам; без группы — в конце.
    var groupedDesktops: [(name: String, desktops: [RemoteDesktop])] {
        let byGroup = Dictionary(grouping: visibleDesktops) { d in
            d.group.flatMap { $0.isEmpty ? nil : $0 } ?? Self.ungrouped
        }
        return byGroup.keys
            .sorted { a, b in a == Self.ungrouped ? false : b == Self.ungrouped ? true : a < b }
            .map { ($0, byGroup[$0]!.sorted { $0.displayName.localizedStandardCompare($1.displayName) == .orderedAscending }) }
    }

    /// Выбор в боковой панели: хост, рабочий стол или раздел-инструмент.
    func select(host id: SSHHost.ID) {
        selectedHostID = id
        selectedDesktopID = nil
        sidebarMode = .ssh
        activeSessionID = nil
        screen = .hosts
    }

    func select(desktop d: RemoteDesktop) {
        selectedDesktopID = d.id
        selectedHostID = nil
        sidebarMode = d.kind == .vnc ? .vnc : .rdp
        activeSessionID = nil
        screen = .hosts
    }

    /// Свёрнутые секции и группы боковой панели.
    func isExpanded(_ key: String) -> Binding<Bool> {
        Binding(
            get: { [unowned self] in !self.searchText.isEmpty || !self.collapsedGroups.contains(key) },
            set: { [unowned self] open in
                if open { self.collapsedGroups.remove(key) } else { self.collapsedGroups.insert(key) }
            })
    }

    /// «Подключить» в тулбаре — по выбранному в текущем режиме.
    func connectSelection() {
        switch sidebarMode {
        case .ssh: if let h = selectedHost { connect(h) }
        case .sftp: if let h = selectedHost { openFiles(h) }
        case .vnc, .rdp: if let d = selectedDesktop { openDesktop(d) }
        }
    }

    var canConnectSelection: Bool {
        sidebarMode == .vnc || sidebarMode == .rdp ? selectedDesktop != nil : selectedHost != nil
    }

    func add(_ kind: RemoteDesktop.Kind?) {
        switch kind {
        case nil: editor = EditorRequest(original: nil)
        case .vnc?: desktopEditor = RemoteDesktop(name: "", kind: .vnc, address: "")
        case .rdp?: desktopEditor = RemoteDesktop(name: "", kind: .rdp, address: "")
        }
    }

    /// «+» в тулбаре — новое подключение текущего типа.
    func addForCurrentMode() {
        switch sidebarMode {
        case .ssh, .sftp: editor = EditorRequest(original: nil)
        case .vnc: desktopEditor = RemoteDesktop(name: "", kind: .vnc, address: "")
        case .rdp: desktopEditor = RemoteDesktop(name: "", kind: .rdp, address: "")
        }
    }
    var activeSession: Session? { sessions.first { $0.id == activeSessionID } }

    static let ungrouped = L("Без группы")

    /// Все метки, в порядке частоты, без учёта регистра.
    var allTags: [String] {
        var counts: [String: (name: String, n: Int)] = [:]
        for tag in hosts.flatMap(\.tags) {
            counts[tag.lowercased(), default: (tag, 0)].n += 1
        }
        return counts.values.sorted { $0.n != $1.n ? $0.n > $1.n : $0.name < $1.name }.map(\.name)
    }

    func toggleTagFilter(_ tag: String) {
        if tagFilter.contains(tag) { tagFilter.remove(tag) } else { tagFilter.insert(tag) }
    }

    var groups: [String] {
        Array(Set(hosts.compactMap(\.group).filter { !$0.isEmpty })).sorted()
    }

    /// Хосты без группы идут в «Без группы», остальные — по имени группы.
    var groupedHosts: [(name: String, hosts: [SSHHost])] {
        let query = searchText.trimmingCharacters(in: .whitespaces).lowercased()
        let wanted = Set(tagFilter.map { $0.lowercased() })
        let visible = hostCards.filter { host in
            guard !host.isGitService else { return false }
            let tags = Set(host.tags.map { $0.lowercased() })
            guard wanted.isSubset(of: tags) else { return false }
            return query.isEmpty
                || host.alias.lowercased().contains(query)
                || host.subtitle.lowercased().contains(query)
                || tags.contains { $0.contains(query) }
        }
        return Dictionary(grouping: visible) { $0.group ?? "" }
            .sorted { lhs, rhs in
                if lhs.key.isEmpty != rhs.key.isEmpty { return rhs.key.isEmpty }
                return lhs.key < rhs.key
            }
            .map { (name: $0.key.isEmpty ? Self.ungrouped : $0.key, hosts: $0.value) }
    }

    /// После синхронизации: перечитать то, что пришло с другого Mac.
    func applySynced(_ items: [Sync.Item]) {
        if items.contains(.sshConfig) { reloadHosts() }
        if items.contains(.snippets) { snippets = SnippetStore().load() }
        if items.contains(.desktops) { desktops = RemoteDesktopStore().load() }
        if items.contains(.tunnels) { tunnels.reloadFromDisk() }
    }

    func reloadHosts() {
        let moved = StoreRecovery.takeMoved()
        if !moved.isEmpty {
            alertMessage = L("Не удалось прочитать файлы данных — они не перезаписаны, а отложены рядом:") + "\n" + moved.joined(separator: "\n")
        }
        do {
            let document = try store.loadDocument()
            configDocument = document
            hosts = SSHConfigParser.parse(document.text)
            loadError = nil
        } catch {
            configDocument = nil
            loadError = error.localizedDescription
        }
    }

    // MARK: - Хосты

    func persistConfig(_ document: SSHConfigDocument, replacing snapshot: SSHConfigDocument? = nil, backup: Bool = true) throws {
        do {
            if let snapshot {
                try store.save(document, replacing: snapshot)
            } else {
                try store.save(document, backup: backup)
            }
        } catch let warning as SSHConfigStore.CommittedButBackupPublicationFailed {
            alertMessage = warning.localizedDescription
        }
    }

    func save(_ host: SSHHost, originalAlias: String?) throws {
        let snapshot = try store.loadDocument()
        var doc = snapshot
        try doc.upsert(host, originalAlias: originalAlias)
        try persistConfig(doc)
        didSave(host, originalAlias: originalAlias, snapshot: snapshot)
    }

    func save(_ host: SSHHost, originalAlias: String?, preview: SSHConfigDocument, snapshot: SSHConfigDocument) throws {
        try persistConfig(preview, replacing: snapshot)
        didSave(host, originalAlias: originalAlias, snapshot: snapshot)
    }

    private func didSave(_ host: SSHHost, originalAlias: String?, snapshot: SSHConfigDocument) {
        // Без подтверждённого снимка переносить пароль небезопасно.
        // Пароль привязан к адресу — при смене адреса/пользователя/порта переносим его.
        // Запись Keychain общая для всех хостов с тем же user@адрес:порт: копируем, только если у нового адреса
        // пароля нет, а старую удаляем, только если ею больше никто не пользуется.
        if let originalAlias, let old = try? SSHHostEditorSnapshot(document: snapshot, alias: originalAlias),
            !old.block.isShared, old.credentialAccount != host.keychainAccount,
            let pw = try? keychain.password(for: old.credentialAccount)
        {
            if !keychain.hasPassword(for: host.keychainAccount) { try? keychain.setPassword(pw, for: host.keychainAccount) }
            if !old.sharesCredentialAccount { try? keychain.deletePassword(for: old.credentialAccount) }
        }
        reloadHosts()
        selectedHostID = host.alias
    }

    /// Только строка `# relaya:` хоста — директивы блока не трогаются (смена группы, ОС).
    private func saveMeta(_ host: SSHHost, backup: Bool = true) throws {
        guard var doc = configDocument else { throw SSHConfigDocument.EditError.stalePreview }
        try doc.setMeta(of: host)
        try persistConfig(doc, backup: backup)
        reloadHosts()
    }

    /// Переносит хост в группу (`nil` — «Без группы»), меняя только комментарий `# relaya:` над блоком.
    func move(_ host: SSHHost, toGroup group: String?) {
        var updated = host
        let trimmed = group?.trimmingCharacters(in: .whitespaces)
        updated.group = trimmed?.isEmpty == false ? trimmed : nil
        guard updated.group != host.group else { return }
        do {
            try saveMeta(updated)
            if let g = updated.group { collapsedGroups.remove(g) }
        } catch {
            alertMessage = error.localizedDescription
        }
    }

    func toggleCollapsed(_ group: String) {
        if collapsedGroups.contains(group) { collapsedGroups.remove(group) } else { collapsedGroups.insert(group) }
    }

    func delete(_ request: HostDeletion) {
        do {
            var doc = request.snapshot
            try doc.remove(alias: request.alias)
            try persistConfig(doc, replacing: request.snapshot)
            if selectedHostID == request.alias { selectedHostID = nil }
            reloadHosts()
        } catch {
            alertMessage = error.localizedDescription
        }
    }

    // MARK: - Сессии

    /// `tmuxSession` — подключиться к уже существующей сессии tmux (из списка в карточке хоста).
    func connect(_ host: SSHHost, tmuxSession: String? = nil) {
        screen = .hosts
        let useTmux = host.tmux && !RelayaPaths.isDemo
        let id = UUID()
        let name = tmuxSession ?? (useTmux ? Tmux.sessionName(alias: host.alias, id: id) : nil)
        let controller = SessionController(host: host, tmuxName: name, tmuxIdleMinutes: settings.tmuxIdleMinutes)
        let loginAlias = current(host).alias
        controller.onLogin = { [weak self] in self?.loginMayRetry(loginAlias) }
        if useTmux { Task { await cleanTmux(host) } }
        controller.onOSGuessed = { [weak self] os in self?.setOS(os, for: host.alias, onlyIfUnknown: true) }
        controller.onOpenServerPort = { [weak self] port in Task { await self?.openRemotePort(port, on: host) } }
        controller.onUserInput = { [weak self, weak controller] data in
            guard let self, let controller else { return }
            self.broadcast(data, from: controller)
        }
        let session = Session(kind: .terminal(controller))
        // Not after a refused login: this separate ssh would be one more failure for fail2ban (B-4).
        if host.os == nil, !RelayaPaths.isDemo, loginRefused[host.alias] == nil { Task { await detectOS(for: host.alias) } }
        sessions.append(session)
        activeSessionID = session.id
    }

    func close(_ session: Session) {
        guard let index = sessions.firstIndex(of: session) else { return }
        switch session.kind {
        case .terminal(let c):
            c.terminate()
            // Вкладку закрыли сами — сессия tmux больше не нужна. Не вышло (нет доступа) — её уберёт таймер на сервере.
            if let name = c.tmuxName, !keepTmux.contains(name) {
                let host = c.host
                Task { _ = try? await exec(Tmux.killCommand([name]), on: host, interactive: false, reason: "") }
            }
            keepTmux.remove(c.tmuxName ?? "")
        case .vnc(let s): s.close()
        case .rdp(let s): s.close()
        case .files: break
        case .tmux(let w): if !w.client.ended { w.client.close(w) }
        }
        sessions.remove(at: index)
        broadcastExcluded.remove(session.id)
        if tileableSessions.count < 2 { gridMode = false }
        if terminalSessions.count < 2 { broadcastInput = false }
        if activeSessionID == session.id {
            activeSessionID = sessions.indices.contains(index) ? sessions[index].id : sessions.last?.id
        }
    }

    /// Открывает вкладку и выполняет команду, как только появится приглашение shell.
    /// Только по явному действию пользователя. Под root `sudo` убирается.
    func run(_ command: String, on host: SSHHost) {
        connect(host)
        sessions.last?.controller?.pendingCommand = commandForUser(command, user: host.user)
    }

    /// Включает или отключает вход по паролю на сервере командой под его ОС.
    func setPasswordLogin(_ enabled: Bool, on host: SSHHost) {
        let host = current(host)
        run((host.os ?? .linux).passwordLoginCommand(enabled: enabled), on: host)
    }

    /// Открывает VNC в «Общем экране», RDP — в Windows App; при необходимости через SSH-туннель.
    func open(_ desktop: RemoteDesktop) async {
        desktopStatus[desktop.id] = nil
        var host = desktop.address
        var port = desktop.port
        let localPort = RemoteDesktop.freeLocalPort()
        if let tunnel = desktop.tunnel(localPort: localPort) {
            desktopStatus[desktop.id] = L("Поднимаю SSH-туннель…")
            tunnels.start(tunnel, hosts: hosts)
            for _ in 0..<20 {
                try? await Task.sleep(for: .milliseconds(250))
                if case .failed(let m) = tunnels.status(of: tunnel) { desktopStatus[desktop.id] = L("Туннель: %@", "\(m)"); return }
                if tunnels.status(of: tunnel) == .running { break }
            }
            guard tunnels.status(of: tunnel) == .running else {
                tunnels.stop(tunnel.id)
                desktopStatus[desktop.id] = L("SSH-туннель не поднялся за %@ с", "5")
                return
            }
            host = "localhost"
            port = localPort
        }
        switch desktop.kind {
        case .vnc:
            guard let url = desktop.vncURL(host: host, port: port) else { return }
            NSWorkspace.shared.open(url)
            desktopStatus[desktop.id] = nil
        case .rdp:
            let dir = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0].appending(path: "Relaya")
            try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            // Имя файла из названия стола: «/» и «:» дали бы вложенный путь или недопустимое имя.
            let safe = (desktop.name.isEmpty ? "desktop" : desktop.name).replacingOccurrences(of: "/", with: "-").replacingOccurrences(of: ":", with: "-")
            let file = dir.appending(path: "\(safe).rdp")
            do {
                try desktop.rdpFile(host: host, port: port).write(to: file, atomically: true, encoding: .utf8)
            } catch {
                desktopStatus[desktop.id] = error.localizedDescription
                return
            }
            if NSWorkspace.shared.urlForApplication(toOpen: file) == nil {
                desktopStatus[desktop.id] = L("Нет приложения для RDP. Установите бесплатное Windows App от Microsoft из App Store.")
                if let store = URL(string: "macappstore://apps.apple.com/app/id1295203466") { NSWorkspace.shared.open(store) }
                return
            }
            NSWorkspace.shared.open(file)
            desktopStatus[desktop.id] = nil
        }
    }

    /// Файлы хоста во вкладке (уже открытая вкладка того же хоста — активируется).
    func openFiles(_ host: SSHHost, newTab: Bool = false) {
        screen = .hosts
        if !newTab,
            let existing = sessions.first(where: {
                if case .files(let t) = $0.kind { return t.host.alias == host.alias }; return false
            })
        {
            activeSessionID = existing.id
            return
        }
        let session = Session(kind: .files(SFTPTab(host: host)))
        sessions.append(session)
        activeSessionID = session.id
    }

    /// VNC или RDP во вкладке окна.
    func openDesktop(_ desktop: RemoteDesktop) {
        screen = .hosts
        let session: Session
        switch desktop.kind {
        case .vnc:
            let s = VNCSession(desktop: desktop, model: self)
            session = Session(kind: .vnc(s))
            Task { await s.connect() }
        case .rdp:
            let s = RDPSession(desktop: desktop, model: self)
            session = Session(kind: .rdp(s))
            // Даём холсту разложиться: размер рабочего стола берётся из размера вкладки.
            Task {
                try? await Task.sleep(for: .milliseconds(300))
                await s.start()
            }
        }
        sessions.append(session)
        activeSessionID = session.id
    }

    func receivesBroadcast(_ session: Session) -> Bool {
        broadcastInput && session.controller != nil && !broadcastExcluded.contains(session.id)
    }

    /// Рассылка набранного пользователем во все другие терминалы, участвующие в рассылке.
    func broadcast(_ data: ArraySlice<UInt8>, from source: SessionController) {
        guard broadcastInput,
            let sourceSession = sessions.first(where: { $0.controller === source }),
            !broadcastExcluded.contains(sourceSession.id)
        else { return }
        // Пароль, набранный в ответ на запрос (ssh, sudo, su), в другие терминалы не уходит.
        if source.secretPromptActive { return }
        for s in sessions where s.id != sourceSession.id && !broadcastExcluded.contains(s.id) {
            if let c = s.controller, !c.ended { c.terminal?.receiveBroadcast(data) }
        }
    }

    func closeActiveSession() {
        if let activeSession { close(activeSession) }
    }

    /// Удалить стол вместе с его паролями в Keychain — подключения, шлюза и старой записи (Е.21).
    func deleteDesktop(_ d: RemoteDesktop) {
        desktops.removeAll { $0.id == d.id }
        if selectedDesktopID == d.id { selectedDesktopID = nil }
        let service = d.kind == .vnc ? "app.relaya.vnc-password" : "app.relaya.rdp-password"
        let store = KeychainStore(service: service)
        for account in [d.keychainAccount, d.legacyKeychainAccount, d.gatewayKeychainAccount] {
            try? store.deletePassword(for: account)
        }
    }

    /// Соседняя вкладка по кругу (⌃Tab / ⌃⇧Tab).
    func selectAdjacentSession(_ step: Int) {
        guard !sessions.isEmpty else { return }
        let i = sessions.firstIndex { $0.id == activeSessionID } ?? 0
        activeSessionID = sessions[(i + step + sessions.count) % sessions.count].id
    }

    func selectSession(at index: Int) {
        guard sessions.indices.contains(index) else { return }
        activeSessionID = sessions[index].id
    }

    /// Актуальная версия хоста из config (во вкладке может лежать снимок на момент подключения).
    func current(_ host: SSHHost) -> SSHHost {
        hosts.first { $0.alias == host.alias } ?? host
    }

    var detectingOS: Set<String> = []

    // MARK: - Команды на хосте

    /// Неинтерактивная команда на хосте: ключ/агент или пароль из Keychain (после Touch ID).
    /// `interactive` — вызвано пользователем: можно спросить Touch ID; иначе пароль берём, только если уже подтверждён.
    func exec(
        _ command: String, on host: SSHHost, interactive: Bool, reason: String,
        timeout: Duration = .seconds(20)
    ) async throws -> ProcessResult {
        let alias = current(host).alias
        // B-4: until a login to this host has worked, background probes go one at a time; the first one also opens
        // the shared master connection, and if it is refused the rest stop with the same reason.
        if !interactive, !loginWorked.contains(alias), let pending = firstLogin[alias] { await pending.value }
        if !interactive, let refused = loginRefused[alias] { throw LoginRefused(errorDescription: refused) }
        // The user asked for this call (Refresh): agents may try the host again too (B-7).
        if interactive { loginMayRetry(alias) }
        var finish: (() -> Void)?
        if !interactive, !loginWorked.contains(alias), firstLogin[alias] == nil {
            let (signal, continuation) = AsyncStream<Void>.makeStream()
            firstLogin[alias] = Task { for await _ in signal {} }
            finish = { continuation.finish() }
        }
        defer {
            if let finish { finish(); firstLogin[alias] = nil }
        }
        let ssh = await invocation(for: host, interactive: interactive, reason: reason)
        let r = try await ProcessRunner.run(
            "/usr/bin/ssh", ssh.options + [ssh.alias, command],
            environment: ssh.environment, timeout: timeout)
        noteLogin(alias, r)
        return r
    }

    // MARK: - Refused logins (B-2, B-4)

    /// Hosts whose last background login the server refused or cut off before login, with the reason to show.
    /// Background probes (stats, Docker, tmux, services) do not run for them until the user presses Refresh,
    /// changes the password or a login succeeds: repeating the same credentials only feeds fail2ban.
    var loginRefused: [String: String] = [:]

    struct LoginRefused: LocalizedError { var errorDescription: String? }

    /// Hosts where a login has worked this run: their probes no longer wait for one another.
    private var loginWorked: Set<String> = []
    /// The background login in flight for a host whose login has not worked yet.
    private var firstLogin: [String: Task<Void, Never>] = [:]

    /// Exit code 255 is ssh's own failure; a command failing on the server never latches the host.
    /// The rule is the core's (`login_outcome`); the result also goes to the gate file the MCP server reads (B-7).
    func noteLogin(_ alias: String, _ r: ProcessResult) {
        switch LoginGateFile.outcome(r) {
        case .worked:
            loginRefused[alias] = nil
            loginWorked.insert(alias)
            writeGate { try LoginGateFile.open(alias) }
        case .refused:
            let reason = SSHErrorText.describe(r.stderr, fallback: L("Сервер не принял вход."))
            loginRefused[alias] = reason
            writeGate { try LoginGateFile.close(alias, reason: LoginGateFile.entry(r.stderr)) }
        case .unknown:
            break
        }
    }

    /// The user changed credentials or asked to retry: background probes and agents may log in again.
    func loginMayRetry(_ alias: String) {
        loginRefused[alias] = nil
        writeGate { try LoginGateFile.open(alias) }
    }

    /// A gate file that cannot be written leaves agents with the old state, so the user sees why.
    private func writeGate(_ body: () throws -> Void) {
        do { try body() } catch { alertMessage = L("Не удалось сохранить состояние входа: %@", error.localizedDescription) }
    }

    /// Аргументы и окружение ssh для хоста — общие для exec и потоковых передач SFTP.
    /// `multiplex` — служебный вызов идёт через общее соединение хоста (П-9); окна tmux — своим.
    func invocation(for host: SSHHost, interactive: Bool, reason: String, multiplex: Bool = true) async -> SSHInvocation {
        let h = current(host)
        var args = ["-o", "StrictHostKeyChecking=yes", "-o", "ConnectTimeout=10"]
        if multiplex { args += SSHMux.options(alias: h.alias) }
        args += KeyInstaller.keyOptions(for: h)
        var env: [String: String] = [:]
        var usePassword = false
        if !h.usesKey, keychain.hasPassword(for: h.keychainAccount) {
            usePassword = SecretGate.shared.isUnlocked
            if !usePassword, interactive { usePassword = await SecretGate.shared.authorize(reason) }
        }
        if usePassword {
            env = KeyInstaller(askpassExecutable: askpassExecutable)
                .askpassEnvironment(.init(store: keychain, account: h.keychainAccount, kind: .password, alias: h.alias))
            args += KeyInstaller.askpassOptions
        } else {
            args += ["-o", "BatchMode=yes"]
        }
        return SSHInvocation(alias: h.alias, options: args, environment: env)
    }

    // MARK: - tmux

    var tmux: [String: [TmuxSession]] = [:]
    var tmuxError: [String: String] = [:]
    /// Сессии, которые при закрытии вкладки остаются на сервере.
    @ObservationIgnored private var keepTmux: Set<String> = []

    private var openTmuxNames: Set<String> {
        Set(terminalSessions.compactMap { $0.controller?.tmuxName })
    }

    /// Включить или выключить tmux в открытой вкладке. Вкладка переподключается:
    /// при включении — уже внутри новой сессии tmux, при выключении — сессия на сервере закрывается.
    func setTmux(_ on: Bool, for session: Session) {
        guard let c = session.controller, (c.tmuxName != nil) != on else { return }
        if on {
            c.tmuxName = Tmux.sessionName(alias: c.host.alias, id: session.id)
        } else if let name = c.tmuxName {
            c.tmuxName = nil
            let host = c.host
            Task {
                _ = try? await exec(
                    Tmux.killCommand([name]), on: host, interactive: true,
                    reason: L("Завершить сессии tmux на %@", host.alias))
            }
        }
        c.terminate()
        c.reconnect()
    }

    /// «Отсоединить и оставить на сервере»: срок — сутки без подключения, затем сервер её закроет.
    func detachKeeping(_ session: Session) async {
        guard let c = session.controller, let name = c.tmuxName else { return }
        do {
            let r = try await exec(
                Tmux.keepCommand(name: name), on: c.host, interactive: true,
                reason: L("Оставить сессию на %@", c.host.alias))
            guard r.succeeded else { alertMessage = r.message.isEmpty ? L("Команда не выполнена.") : r.message; return }
        } catch {
            alertMessage = error.localizedDescription
            return
        }
        keepTmux.insert(name)
        close(session)
    }

    func refreshTmux(_ host: SSHHost, interactive: Bool) async {
        do {
            let r = try await exec(
                Tmux.listCommand, on: host, interactive: interactive,
                reason: L("Показать сессии tmux на %@", host.alias))
            guard r.succeeded else {
                tmuxError[host.alias] = L("Нет доступа к хосту без пароля.")
                return
            }
            tmux[host.alias] = Tmux.parse(r.stdout).filter { $0.name.hasPrefix(Tmux.hostPrefix(host.alias)) }
            tmuxError[host.alias] = nil
        } catch {
            tmuxError[host.alias] = error.localizedDescription
        }
    }

    /// Убрать брошенные и просроченные сессии хоста (подстраховка к таймеру на сервере).
    func cleanTmux(_ host: SSHHost) async {
        await refreshTmux(host, interactive: false)
        let stale = Tmux.stale(
            tmux[host.alias] ?? [], alias: host.alias, open: openTmuxNames,
            ttlMinutes: settings.tmuxIdleMinutes)
        guard !stale.isEmpty else { return }
        _ = try? await exec(Tmux.killCommand(stale), on: host, interactive: false, reason: "")
        await refreshTmux(host, interactive: false)
    }

    func killTmux(_ names: [String], on host: SSHHost) async {
        // Открытые вкладки с этими сессиями закрываем без повторного kill.
        for s in terminalSessions where names.contains(s.controller?.tmuxName ?? "") { close(s) }
        do {
            _ = try await exec(
                Tmux.killCommand(names), on: host, interactive: true,
                reason: L("Завершить сессии tmux на %@", host.alias))
        } catch {
            alertMessage = error.localizedDescription
        }
        await refreshTmux(host, interactive: false)
    }

    // MARK: - SFTP как диск в Finder

    /// Подключённые диски: алиас хоста → мост WebDAV.
    private(set) var finderBridges: [String: WebDAVBridge] = [:]
    var finderMounting: Set<String> = []

    /// Открыть файлы хоста в Finder: мост поднимается сам, диск подключается и появляется в боковой панели Finder.
    /// Хост, для которого спрашиваем папку для диска в Finder.
    var finderMountRequest: SSHHost?
    /// Последняя введённая папка для каждого хоста.
    var finderLastPath: [String: String] = UserDefaults.standard.dictionary(forKey: "finderLastPath") as? [String: String] ?? [:] {
        didSet { UserDefaults.standard.set(finderLastPath, forKey: "finderLastPath") }
    }

    func openInFinder(_ host: SSHHost, path: String) async {
        let h = current(host)
        let path = path.trimmingCharacters(in: .whitespaces).isEmpty ? "/" : path.trimmingCharacters(in: .whitespaces)
        finderLastPath[h.alias] = path
        // Не проверяем диск через FileManager из главного потока: он обслуживается нашим же мостом.
        if let b = finderBridges[h.alias], b.mountPoint != nil, b.remoteRoot == path {
            b.reveal()
            return
        }
        finderBridges[h.alias]?.stop()
        finderMounting.insert(h.alias)
        defer { finderMounting.remove(h.alias) }
        let ssh = await invocation(for: h, interactive: true, reason: L("Открыть файлы на %@", h.alias))
        let usePassword = !ssh.environment.isEmpty
        let sftp = SFTPClient(
            alias: h.alias,
            password: usePassword ? .init(store: keychain, account: h.keychainAccount, kind: .password, alias: h.alias) : nil,
            askpassExecutable: askpassExecutable)
        let bridge = WebDAVBridge(host: h, remoteRoot: path, sftp: sftp, ssh: ssh)
        bridge.onStopped = { [weak self] in self?.finderBridges[h.alias] = nil }
        bridge.onRefused = { [weak self] reason in
            self?.alertMessage = L("Диск %@ отключён: сервер не принял пароль или ключ.", h.alias) + "\n" + reason
        }
        do {
            try await bridge.start()
            finderBridges[h.alias] = bridge
            if !unmountOnQuitInstalled {
                unmountOnQuitInstalled = true
                NotificationCenter.default.addObserver(
                    forName: NSApplication.willTerminateNotification, object: nil,
                    queue: .main
                ) { [weak self] _ in
                    // Выход: диски отключаются, а не остаются привязанными к остановленному серверу; не дольше 3 с на диск.
                    MainActor.assumeIsolated { self?.finderBridges.values.forEach { $0.stop(wait: .seconds(3)) } }
                }
            }
        } catch {
            bridge.stop()
            alertMessage = error.localizedDescription
        }
    }

    func ejectFinder(_ host: SSHHost) {
        finderBridges[host.alias]?.stop()
    }

    @ObservationIgnored private var unmountOnQuitInstalled = false

    // MARK: - Порт сервера в браузере

    /// Временные туннели «порт с сервера → браузер», по хосту и порту.
    @ObservationIgnored private var portTunnels: [String: Tunnel] = [:]

    /// Открыть `localhost:PORT` сервера у себя: временный туннель `-L` (если ещё нет) и браузер.
    func openRemotePort(_ port: Int, on host: SSHHost) async {
        let h = current(host)
        let key = "\(h.alias):\(port)"
        let tunnel =
            portTunnels[key]
            ?? Tunnel(
                name: "localhost:\(port)", hostAlias: h.alias,
                listenPort: RemoteDesktop.preferredLocalPort(for: port),
                targetHost: "localhost", targetPort: port)
        portTunnels[key] = tunnel
        if tunnels.status(of: tunnel) != .running {
            tunnels.start(tunnel, hosts: hosts)
            for _ in 0..<40 {
                try? await Task.sleep(for: .milliseconds(250))
                if case .failed(let m) = tunnels.status(of: tunnel) { alertMessage = m; return }
                if tunnels.status(of: tunnel) == .running { break }
            }
        }
        if let url = URL(string: "http://localhost:\(tunnel.listenPort)") { NSWorkspace.shared.open(url) }
    }

    // MARK: - tmux control mode

    @ObservationIgnored private var tmuxClients: [TmuxControlClient] = []

    /// Открыть tmux-сессию хоста так, что каждое её окно — отдельная вкладка Relaya (как `tmux -CC` в iTerm2).
    func openTmuxControl(_ host: SSHHost) async {
        let h = current(host)
        let name = Tmux.hostPrefix(h.alias) + "cc"
        if let existing = tmuxClients.first(where: { $0.sessionName == name && !$0.ended }) {
            existing.newWindow()
            return
        }
        do {
            let r = try await exec(
                Tmux.prepareControlCommand(name: name, ttlMinutes: settings.tmuxIdleMinutes), on: h,
                interactive: true, reason: L("Открыть tmux на %@", h.alias))
            if r.stdout.contains("RELAYA_NO_TMUX") { alertMessage = L("На %@ не установлен tmux.", h.alias); return }
            guard r.succeeded else { alertMessage = r.message.isEmpty ? L("Команда не выполнена.") : r.message; return }
        } catch {
            alertMessage = error.localizedDescription
            return
        }
        let client = TmuxControlClient(host: h, sessionName: name)
        client.onWindowAdded = { [weak self] w in
            guard let self else { return }
            let s = Session(kind: .tmux(w))
            self.sessions.append(s)
            self.activeSessionID = s.id
            self.screen = .hosts
        }
        client.onWindowClosed = { [weak self] w in
            guard let self, let s = self.sessions.first(where: { if case .tmux(let x) = $0.kind { x === w } else { false } })
            else { return }
            self.removeTab(s)
        }
        client.onOpenServerPort = { [weak self] port in Task { await self?.openRemotePort(port, on: h) } }
        client.onExit = { [weak self, weak client] in
            guard let self, let client else { return }
            for s in self.sessions { if case .tmux(let w) = s.kind, w.client === client { self.removeTab(s) } }
            self.tmuxClients.removeAll { $0 === client }
            if let e = client.error { self.alertMessage = e }
        }
        tmuxClients.append(client)
        client.start(await invocation(for: h, interactive: true, reason: L("Открыть tmux на %@", h.alias), multiplex: false))
    }

    /// Убрать вкладку без побочных действий (окно tmux уже закрыто на сервере).
    private func removeTab(_ session: Session) {
        guard let index = sessions.firstIndex(of: session) else { return }
        sessions.remove(at: index)
        if tileableSessions.count < 2 { gridMode = false }
        if activeSessionID == session.id {
            activeSessionID = sessions.indices.contains(index) ? sessions[index].id : sessions.last?.id
        }
    }

    // MARK: - Мини-панель хоста

    var hostPanel: [String: HostPanel] = [:]
    var hostPanelLoading: Set<String> = []
    var hostPanelBusy: Set<String> = []

    func refreshPanel(_ host: SSHHost, interactive: Bool) async {
        let h = current(host)
        if RelayaPaths.isDemo { hostPanel[h.alias] = DemoData.panel(for: h); return }
        guard !hostPanelLoading.contains(h.alias) else { return }
        hostPanelLoading.insert(h.alias)
        defer { hostPanelLoading.remove(h.alias) }
        guard
            let r = try? await exec(
                HostPanel.probeCommand(for: h.os), on: h, interactive: interactive,
                reason: L("Показать сервисы на %@", h.alias), timeout: .seconds(30)),
            r.status != 255
        else { return }
        hostPanel[h.alias] = HostPanel.parse(r.stdout)
    }

    /// Действие над сервисом: под root — сразу (после подтверждения в UI), иначе — во вкладке, где sudo спросит пароль.
    func serviceAction(_ action: String, _ unit: ServiceUnit, on host: SSHHost) async {
        let h = current(host)
        let root = h.user == "root"
        let command = HostPanel.serviceCommand(action, unit, root: root)
        guard root else { run(command, on: h); return }
        hostPanelBusy.insert(unit.id)
        defer { hostPanelBusy.remove(unit.id) }
        do {
            let r = try await exec(
                command, on: h, interactive: true, reason: L("Управлять сервисами на %@", h.alias),
                timeout: .seconds(60))
            if !r.succeeded { alertMessage = r.message.isEmpty ? L("Команда не выполнена.") : r.message }
        } catch {
            alertMessage = error.localizedDescription
        }
        await refreshPanel(h, interactive: false)
    }

    // MARK: - Docker

    var docker: [String: Docker.ListResult] = [:]
    var dockerLoading: Set<String> = []
    var dockerBusy: Set<String> = []

    func refreshDocker(_ host: SSHHost, interactive: Bool) async {
        if RelayaPaths.isDemo { docker[host.alias] = DemoData.docker(for: host); return }
        guard !dockerLoading.contains(host.alias) else { return }
        dockerLoading.insert(host.alias)
        defer { dockerLoading.remove(host.alias) }
        do {
            let r = try await exec(
                Docker.listCommand, on: host, interactive: interactive,
                reason: L("Показать контейнеры на %@", host.alias))
            // Без доступа (нужен пароль, а Touch ID не подтверждён) — тихо, блок просто не показываем.
            if !r.succeeded, r.stderr.contains("Permission denied") || r.status == 255 {
                if interactive { docker[host.alias] = .failed(SSHErrorText.describe(r.stderr, fallback: L("Нет доступа к хосту без пароля."))) }
                return
            }
            docker[host.alias] = Docker.parse(stdout: r.stdout, stderr: r.stderr, status: r.status)
        } catch {
            docker[host.alias] = .failed(error.localizedDescription)
        }
    }

    /// start / stop / restart контейнера, затем обновить список.
    func dockerAction(_ action: String, _ container: DockerContainer, on host: SSHHost) async {
        dockerBusy.insert(container.id)
        defer { dockerBusy.remove(container.id) }
        do {
            let r = try await exec(
                Docker.actionCommand(action, container: container), on: host, interactive: true,
                reason: L("Управлять контейнерами на %@", host.alias), timeout: .seconds(60))
            if !r.succeeded { alertMessage = r.message.isEmpty ? L("Команда не выполнена.") : r.message }
        } catch {
            alertMessage = error.localizedDescription
        }
        await refreshDocker(host, interactive: false)
    }

    // MARK: - Состояние хоста

    var hostStats: [String: HostStats] = [:]
    var hostStatsError: [String: String] = [:]
    var hostStatsLoading: Set<String> = []

    /// Нагрузка/память/диск/аптайм одной командой по ssh. `interactive` — по кнопке: можно спросить Touch ID.
    func refreshStats(_ host: SSHHost, interactive: Bool) async {
        let h = current(host)
        if RelayaPaths.isDemo { hostStats[h.alias] = DemoData.stats(for: h); return }
        guard !hostStatsLoading.contains(h.alias) else { return }
        hostStatsLoading.insert(h.alias)
        defer { hostStatsLoading.remove(h.alias) }

        do {
            let r = try await exec(
                HostStats.probeCommand, on: h, interactive: interactive,
                reason: L("Показать состояние %@", h.alias))
            if let stats = HostStats.parse(r.stdout) {
                hostStats[h.alias] = stats
                hostStatsError[h.alias] = nil
            } else {
                hostStatsError[h.alias] =
                    r.succeeded
                    ? L("Сервер не отдаёт данные (нужен Linux с /proc).")
                    : L("Нет доступа без пароля: настройте ключ или нажмите «Обновить», чтобы использовать пароль из Keychain.")
            }
        } catch {
            hostStatsError[h.alias] = error.localizedDescription
        }
    }

    /// Фоновая проверка ОС: отдельный неинтерактивный вход по ключу/агенту или паролю из Keychain.
    func detectOS(for alias: String) async {
        guard let host = hosts.first(where: { $0.alias == alias }), !detectingOS.contains(alias) else { return }
        detectingOS.insert(alias)
        defer { detectingOS.remove(alias) }
        let installer = KeyInstaller(askpassExecutable: askpassExecutable)
        // Фоновая проверка не вызывает Touch ID: пароль берём, только если доступ уже подтверждён.
        let secret: KeyInstaller.SecretRef? =
            keychain.hasPassword(for: host.keychainAccount) && SecretGate.shared.isUnlocked
            ? .init(store: keychain, account: host.keychainAccount, kind: .password, alias: host.alias) : nil
        if let os = await installer.detectOS(alias: alias, password: secret, keyOptions: KeyInstaller.keyOptions(for: host)) {
            setOS(os, for: alias, onlyIfUnknown: false)
        }
    }

    func setOS(_ os: ServerOS, for alias: String, onlyIfUnknown: Bool) {
        guard var host = hosts.first(where: { $0.alias == alias }), host.os != os else { return }
        if onlyIfUnknown, host.os != nil { return }
        host.os = os
        // Фоновое определение ОС не трогает config.bak — там остаётся копия до последней правки пользователя.
        try? saveMeta(host, backup: false)
    }

    func finishOnboarding() {
        UserDefaults.standard.set(true, forKey: "onboardingDone")
        showOnboarding = false
    }

    /// Путь к самому Relaya — он же askpass-помощник для ssh.
    var askpassExecutable: String { Bundle.main.executablePath ?? CommandLine.arguments[0] }

    func isConnected(_ host: SSHHost) -> Bool {
        sessions.contains { $0.controller?.host.id == host.id }
    }
}
