import RelayaCore
import SwiftUI

/// Настройки → Синхронизация. Как «Учётные записи интернета» в Системных настройках: одна сгруппированная форма
/// со списком профилей; профиль открывается листом. Без своей колонки-списка — она не выглядит как macOS
/// и подсвечивается иначе, чем остальная вкладка.
struct SyncSettings: View {
    @Environment(AppModel.self) private var model
    @State private var editing: Sync.Profile.ID?
    @State private var passphrase = ""

    var body: some View {
        let sync = model.sync
        Form {
            if let notice = sync.skippedKeysNotice {
                Section {
                    Label(notice, systemImage: "exclamationmark.triangle").foregroundStyle(.orange)
                }
            }
            Section {
                if sync.profiles.isEmpty {
                    Text(
                        L(
                            "Профиль — это ваш git-репозиторий (или папка в iCloud Drive) и набор хостов: все, группы или отдельные хосты. Пароли не синхронизируются никогда."
                        )
                    )
                    .foregroundStyle(.secondary)
                }
                ForEach(sync.profiles) { p in
                    Button {
                        editing = p.id
                    } label: {
                        HStack {
                            stateIcon(sync.state(p)).frame(width: 20)
                            VStack(alignment: .leading, spacing: 1) {
                                Text(p.name)
                                Text(scopeSummary(p)).font(.caption).foregroundStyle(.secondary).lineLimit(1)
                            }
                            Spacer()
                            if !p.enabled { Text(L("Выключен")).foregroundStyle(.secondary) }
                            Image(systemName: "chevron.right").font(.caption).foregroundStyle(.tertiary)
                        }
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .contextMenu {
                        Button(L("Удалить профиль…"), role: .destructive) { askRemove(p.id, name: p.name) }
                    }
                }
            } header: {
                Text(L("Профили"))
            } footer: {
                HStack {
                    Spacer()
                    Button(L("Новый профиль…")) { editing = sync.addProfile().id }
                }
            }
        }
        .formStyle(.grouped)
        .frame(height: 520)
        .alert(
            L("Ключи с другой машины сохранены отдельно"),
            isPresented: Binding(get: { !sync.renamedKeys.isEmpty }, set: { if !$0 { sync.renamedKeys = [] } })
        ) {
            Button("OK") { sync.renamedKeys = [] }
        } message: {
            Text(
                L("У этих ключей на другой машине другое содержимое. Ваши файлы не тронуты, пришедшие лежат рядом:")
                    + "\n\n" + sync.renamedKeys.map { "\($0.name) → \($0.savedAs)" }.joined(separator: "\n"))
        }
        .sheet(item: Binding(get: { editing.map(Edited.init) }, set: { editing = $0?.id })) { e in
            if let i = sync.profiles.firstIndex(where: { $0.id == e.id }) {
                VStack(spacing: 0) {
                    ProfileForm(profile: Binding(get: { sync.profiles[i] }, set: { sync.profiles[i] = $0 }), passphrase: $passphrase)
                    Divider()
                    HStack {
                        Button(L("Удалить профиль…"), role: .destructive) {
                            // Лист закрывается, подтверждение — уже в окне настроек.
                            let name = sync.profiles[i].name
                            editing = nil
                            askRemove(e.id, name: name)
                        }
                        Spacer()
                        Button(L("Готово")) { editing = nil }.keyboardShortcut(.defaultAction)
                    }
                    .padding()
                }
                .frame(width: 560, height: 600)
            }
        }
    }

    private struct Edited: Identifiable { let id: Sync.Profile.ID }

    private func scopeSummary(_ p: Sync.Profile) -> String {
        if p.scope.allHosts { return L("все хосты") }
        let n = p.scope.groups.count + p.scope.hosts.count
        return L("групп и хостов: %@", "\(n)")
    }

    /// Удаление профиля удаляет и локальный клон репозитория — только после подтверждения (UI-M1).
    private func askRemove(_ id: Sync.Profile.ID, name: String) {
        model.pendingRemoval = PendingDelete(
            title: L("Удалить профиль «%@»?", name),
            message: L("Синхронизация по нему остановится, локальная копия репозитория будет удалена. Данные на этой машине и в самом репозитории останутся.")
        ) {
            model.sync.remove(id)
        }
    }

    @ViewBuilder private func stateIcon(_ s: SyncManager.State) -> some View {
        switch s {
        case .idle: Image(systemName: "checkmark.circle").foregroundStyle(.secondary)
        case .cacheRestored: Image(systemName: "arrow.triangle.2.circlepath").foregroundStyle(.secondary)
        case .syncing: ProgressView().controlSize(.small)
        case .conflict: Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.orange)
        case .failed: Image(systemName: "xmark.octagon.fill").foregroundStyle(.red)
        }
    }
}

private struct ProfileForm: View {
    @Environment(AppModel.self) private var model

    /// Сервер из адреса репозитория: `git@host:path`, `ssh://user@host:port/path`. https — без ssh, nil.
    static func sshTarget(_ remote: String) -> (user: String?, host: String, port: Int?)? {
        let r = remote.trimmingCharacters(in: .whitespaces)
        if r.hasPrefix("ssh://") {
            let rest = r.dropFirst(6).split(separator: "/", maxSplits: 1).first.map(String.init) ?? ""
            let d = Destination.parse(rest)
            return d.host.isEmpty ? nil : d
        }
        guard !r.contains("://"), let colon = r.firstIndex(of: ":") else { return nil }
        let d = Destination.parse(String(r[..<colon]))
        return d.host.isEmpty ? nil : d
    }
    @Binding var profile: Sync.Profile
    @Binding var passphrase: String
    @State private var showConflict = false
    /// Подтверждение «синхронизировать ключи без пароля» — прямо в форме, без отдельного окна.
    @State private var confirmEmptyPassphrase = false
    @State private var passphraseError: String?
    @FocusState private var passphraseFocused: Bool

    var body: some View {
        let sync = model.sync
        let state = sync.state(profile)
        Form {
            Section {
                TextField(L("Название"), text: $profile.name)
                Toggle(L("Включён"), isOn: $profile.enabled)
                Picker(L("Где хранить"), selection: $profile.backend) {
                    Text(L("Git-репозиторий")).tag(Sync.Backend.git)
                    Text("iCloud Drive").tag(Sync.Backend.iCloud)
                }
                if profile.backend == .git {
                    LabeledContent(L("Репозиторий")) {
                        HStack {
                            TextField("", text: $profile.remote, prompt: Text("git@server:relaya.git"))
                                .labelsHidden()
                            Menu {
                                ForEach(model.hosts) { h in
                                    Button(h.alias) { profile.remote = "\(h.alias):relaya.git" }
                                }
                            } label: {
                                Image(systemName: "server.rack")
                            }
                            .menuStyle(.borderlessButton).fixedSize()
                            .help(L("Взять хост из ~/.ssh/config"))
                        }
                    }
                    // Проверка адреса ядром сразу при вводе (S-GIT): неподдерживаемый адрес видно до синхронизации.
                    if let e = Sync.remoteError(profile.remote) {
                        Text(e).font(.caption).foregroundStyle(.red)
                    }
                    Text(L("Любой git: свой сервер по SSH-ключу (`git init --bare relaya.git`), Gitea, GitLab или GitHub. Доступ — вашими ключами из ~/.ssh."))
                        .font(.caption).foregroundStyle(.secondary)
                } else {
                    Text(L("Папка: iCloud Drive/Relaya Sync/%@", profile.name)).font(.caption).foregroundStyle(.secondary)
                }
            }

            Section(L("Хосты профиля")) {
                Toggle(L("Все хосты"), isOn: $profile.scope.allHosts)
                if !profile.scope.allHosts {
                    ForEach(model.groups, id: \.self) { g in
                        Toggle(
                            isOn: Binding(
                                get: { profile.scope.groups.contains(g) },
                                set: { if $0 { profile.scope.groups.insert(g) } else { profile.scope.groups.remove(g) } })
                        ) {
                            Label(L("Группа «%@»", g), systemImage: "folder")
                        }
                    }
                    DisclosureGroup(L("Отдельные хосты")) {
                        ForEach(model.hosts.filter { !$0.isGitService }) { h in
                            let viaGroup = h.group.map { profile.scope.groups.contains($0) } ?? false
                            Toggle(
                                isOn: Binding(
                                    get: { viaGroup || profile.scope.hosts.contains(h.alias) },
                                    set: { if $0 { profile.scope.hosts.insert(h.alias) } else { profile.scope.hosts.remove(h.alias) } })
                            ) {
                                Text(h.alias)
                            }
                            .disabled(viaGroup)
                        }
                    }
                }
            }

            Section(L("Что синхронизировать")) {
                ForEach(Sync.Item.allCases) { item in
                    let hostless = item == .snippets || item == .agents
                    Toggle(
                        item.title,
                        isOn: Binding(
                            get: { profile.items.contains(item) },
                            set: { if $0 { profile.items.insert(item) } else { profile.items.remove(item) } })
                    )
                    .disabled(hostless && !profile.scope.allHosts)
                    .help(hostless && !profile.scope.allHosts ? L("Только для профиля «все хосты»") : "")
                }
                // П4: ключи лежат в репозитории, но этот профиль их не берёт — сказать почему и предложить включить.
                if sync.remoteHasKeys(profile), !profile.items.contains(.keys) || !sync.hasPassphrase {
                    Label {
                        VStack(alignment: .leading, spacing: 4) {
                            Text(
                                profile.items.contains(.keys)
                                    ? L("Пароль шифрования ключей не задан — ключи не загружаются. Задайте тот же пароль, что на другой машине.")
                                    : L(
                                        "Пункт «SSH-ключи» выключен — ключи не загружаются. Включите его и задайте тот же пароль шифрования, что на другой машине."
                                    ))
                            if !profile.items.contains(.keys) {
                                Button(L("Включить")) { profile.items.insert(.keys) }
                            }
                        }
                    } icon: {
                        Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.yellow)
                            .accessibilityLabel(L("Предупреждение"))
                    }
                }
                if profile.items.contains(.keys) {
                    LabeledContent(L("Пароль ключей")) {
                        HStack {
                            SecureField(
                                "", text: $passphrase,
                                prompt: Text(
                                    sync.keysWithoutPassword
                                        ? L("без пароля")
                                        : sync.hasPassphrase ? L("сохранён в Keychain") : L("не задан"))
                            )
                            .labelsHidden()
                            .focused($passphraseFocused)
                            // Пустое поле — синхронизация без пароля, но только после подтверждения ниже.
                            Button(L("Сохранить")) {
                                if passphrase.isEmpty {
                                    confirmEmptyPassphrase = true
                                } else {
                                    do { try sync.setPassphrase(passphrase); passphrase = ""; passphraseError = nil } catch {
                                        passphraseError = error.localizedDescription
                                    }
                                }
                            }
                            .disabled(passphrase.isEmpty && sync.keysWithoutPassword)
                        }
                    }
                    if let passphraseError {
                        Text(passphraseError).foregroundStyle(.red).textSelection(.enabled)
                    }
                    if confirmEmptyPassphrase {
                        Label {
                            VStack(alignment: .leading, spacing: 6) {
                                Text(L("Синхронизировать ключи без пароля?")).bold()
                                Text(
                                    L(
                                        "Это небезопасно: приватные ключи попадут в репозиторий фактически открытыми, и любой с доступом к нему сможет войти на ваши серверы. Из истории git их уже не убрать — если передумаете, ключи придётся заменить."
                                    ))
                                HStack {
                                    Button(L("Отмена")) {
                                        confirmEmptyPassphrase = false; passphraseFocused = true
                                    }
                                    .keyboardShortcut(.cancelAction)
                                    Button(L("Синхронизировать без пароля"), role: .destructive) {
                                        do { try sync.allowKeysWithoutPassword(); passphraseError = nil } catch { passphraseError = error.localizedDescription }
                                        confirmEmptyPassphrase = false
                                    }
                                }
                            }
                        } icon: {
                            Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.yellow)
                                .accessibilityLabel(L("Предупреждение"))
                        }
                    } else if sync.keysWithoutPassword {
                        Text(L("Ключи синхронизируются без пароля — в репозитории они фактически открыты. Чтобы защитить их, введите пароль и сохраните."))
                            .font(.caption).foregroundStyle(.orange)
                    }
                    // П3: при прошлой синхронизации ключи не уехали — сказать почему.
                    if !sync.unexportedKeys.isEmpty {
                        Label {
                            VStack(alignment: .leading, spacing: 4) {
                                Text(L("Ключи не выгружены")).bold()
                                if sync.unexportedKeys.noPassphrase {
                                    Text(L("Задайте пароль шифрования ключей — без него ключи этой машины не уходят в синхронизацию."))
                                }
                                if !sync.unexportedKeys.missing.isEmpty {
                                    Text(L("Нет файлов ключей из IdentityFile: %@", sync.unexportedKeys.missing.joined(separator: ", ")))
                                        .textSelection(.enabled)
                                }
                            }
                        } icon: {
                            Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.yellow)
                                .accessibilityLabel(L("Предупреждение"))
                        }
                    }
                    Text(
                        L(
                            "Ключи шифруются этим паролем до отправки; на другом Mac введите тот же пароль. Существующие ключи с тем же именем не перезаписываются."
                        )
                    )
                    .font(.caption).foregroundStyle(.secondary)
                }
                Text(L("Пароли от серверов не синхронизируются никогда. Удаления передаются на другие машины; если удаляется сразу много, Relaya спросит."))
                    .font(.caption).foregroundStyle(.secondary)
            }

            Section {
                Toggle(L("Синхронизировать автоматически (каждые 10 минут и при запуске)"), isOn: $profile.auto)
                LabeledContent(L("Состояние")) {
                    HStack {
                        switch state {
                        case .idle:
                            Text(
                                sync.lastSync(profile).map { L("синхронизировано %@", $0.formatted(.relative(presentation: .named))) }
                                    ?? L("ещё не синхронизировалось")
                            ).foregroundStyle(.secondary)
                        case .cacheRestored:
                            Text(L("Локальная база SSH восстановлена; повторите синхронизацию."))
                        case .syncing:
                            ProgressView().controlSize(.small)
                            Text(L("синхронизация…")).foregroundStyle(.secondary)
                        case .conflict(let c):
                            Text(L("конфликт в %@ файлах", "\(c.count)")).foregroundStyle(.orange)
                            Button(L("Разобрать…")) { showConflict = true }
                        case .failed(let m):
                            Text(m).foregroundStyle(.red).lineLimit(3).textSelection(.enabled)
                            // UI-M7: сервер репозитория ещё не в known_hosts — подтвердить его ключ в обычном окне
                            // первого подключения (отпечаток виден), а не доверять вслепую.
                            if m.contains(L("Сервер ещё не знаком")), let target = Self.sshTarget(profile.remote) {
                                Button(L("Подтвердить ключ сервера…")) {
                                    model.connect(SSHHost(alias: target.host, hostName: target.host, user: target.user, port: target.port))
                                    NSApp.activate()
                                    NSApp.windows.first { $0.canBecomeMain && $0.identifier?.rawValue != "com_apple_SwiftUI_Settings_window" }?
                                        .makeKeyAndOrderFront(nil)
                                }
                                .help(L("Откроет терминал к серверу репозитория: сверьте отпечаток и подтвердите, затем синхронизируйте снова."))
                            }
                        }
                    }
                }
                Button(L("Синхронизировать сейчас")) { Task { await sync.sync(profile.id) } }
                    .disabled(state == .syncing || !profile.enabled)
            }
        }
        .formStyle(.grouped)
        .sheet(isPresented: $showConflict) {
            if case .conflict(let c) = state { ConflictSheet(profileID: profile.id, conflicts: c) }
        }
    }
}

/// Конфликт: обе версии файла рядом, выбор по каждому файлу.
struct ConflictSheet: View {
    @Environment(AppModel.self) private var model
    @Environment(\.dismiss) private var dismiss
    let profileID: Sync.Profile.ID
    let conflicts: [GitSync.Conflict]
    @State private var keepMine: [String: Bool] = [:]

    private func isRecovery(_ conflict: GitSync.Conflict) -> Bool {
        model.sync.profiles.first(where: { $0.id == profileID })?.backend == .iCloud && FolderSync.isBaselineRecovery(conflict.path)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text(L("Конфликт синхронизации")).font(.title3.bold())
            Text(
                conflicts.contains(where: isRecovery)
                    ? L("Повреждена локальная база SSH. Можно отложить обмен или восстановить только базу из общей папки. Рабочие конфиги не изменятся.")
                    : L("Этот файл изменился и здесь, и на другом Mac. Выберите, какую версию оставить; вся история остаётся в репозитории.")
            )
            .foregroundStyle(.secondary)
            ScrollView {
                VStack(alignment: .leading, spacing: 16) {
                    ForEach(conflicts) { c in
                        VStack(alignment: .leading, spacing: 6) {
                            HStack {
                                let recovery = isRecovery(c)
                                Text(recovery ? "base/ssh/config" : c.path).font(.headline.monospaced())
                                Spacer()
                                Picker("", selection: Binding(get: { keepMine[c.path] ?? true }, set: { keepMine[c.path] = $0 })) {
                                    Text(recovery ? L("Отложить") : L("Моя версия")).tag(true)
                                    Text(recovery ? L("Восстановить базу") : L("С другого Mac")).tag(false)
                                }
                                .pickerStyle(.segmented).labelsHidden().fixedSize()
                            }
                            HStack(alignment: .top, spacing: 8) {
                                version(L("Моя"), isRecovery(c) ? L(c.mine) : c.mine, chosen: keepMine[c.path] ?? true)
                                version(L("С другого Mac"), isRecovery(c) ? L(c.theirs) : c.theirs, chosen: !(keepMine[c.path] ?? true))
                            }
                        }
                    }
                }
            }
            HStack {
                Button(L("Отложить")) {
                    Task {
                        await model.sync.postpone(profileID); dismiss()
                    }
                }
                Spacer()
                Button(L("Применить")) {
                    let choices = Dictionary(uniqueKeysWithValues: conflicts.map { ($0.path, keepMine[$0.path] ?? true) })
                    Task {
                        await model.sync.resolve(profileID, choices); dismiss()
                    }
                }
                .keyboardShortcut(.defaultAction)
                .buttonStyle(.borderedProminent)
            }
        }
        .padding(20)
        // UI-M3: the sheet never outgrows a 13" MacBook Air screen.
        .frame(minWidth: 640, idealWidth: 820, maxWidth: .infinity, minHeight: 420, idealHeight: 560, maxHeight: .infinity)
    }

    private func version(_ title: String, _ text: String, chosen: Bool) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(title).font(.caption.weight(.semibold)).foregroundStyle(.secondary)
            ScrollView {
                Text(text).font(.system(size: 11, design: .monospaced)).textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(8)
            }
            .frame(height: 220)
            .background(Color(nsColor: .textBackgroundColor), in: .rect(cornerRadius: 6))
            .overlay(
                RoundedRectangle(cornerRadius: 6).strokeBorder(
                    chosen ? Color.accentColor : Color.secondary.opacity(0.3),
                    lineWidth: chosen ? 2 : 0.5))
        }
        .frame(maxWidth: .infinity)
    }
}

/// Кнопка в тулбаре: состояние синхронизации, клик — синхронизировать всё; при конфликте — разобрать.
struct SyncToolbarButton: View {
    @Environment(AppModel.self) private var model
    @State private var conflict: (Sync.Profile.ID, [GitSync.Conflict])?

    var body: some View {
        let sync = model.sync
        Button {
            if let p = sync.activeProfiles.first(where: { if case .conflict = sync.state($0) { true } else { false } }),
                case .conflict(let c) = sync.state(p)
            {
                conflict = (p.id, c)
            } else {
                Task { await sync.syncAll() }
            }
        } label: {
            switch sync.overall {
            case .syncing: Label(L("Синхронизация…"), systemImage: "arrow.triangle.2.circlepath.circle")
            case .conflict: Label(L("Конфликт синхронизации"), systemImage: "exclamationmark.arrow.triangle.2.circlepath")
            case .failed: Label(L("Ошибка синхронизации"), systemImage: "exclamationmark.icloud")
            case .idle, .cacheRestored: Label(L("Синхронизировать"), systemImage: "arrow.triangle.2.circlepath")
            }
        }
        .help(
            {
                switch sync.overall {
                case .failed(let m): return m
                case .conflict: return L("Конфликт синхронизации — нажмите, чтобы разобрать")
                default: return L("Синхронизировать все профили")
                }
            }()
        )
        .sheet(isPresented: Binding(get: { conflict != nil }, set: { if !$0 { conflict = nil } })) {
            if let conflict { ConflictSheet(profileID: conflict.0, conflicts: conflict.1).environment(model) }
        }
    }
}

/// Синхронизация хочет удалить сразу много элементов (пришло с другой машины): по HIG — лист с формой,
/// по умолчанию ничего не удаляется, удалить можно только отмеченное.
struct PendingDeletionsSheet: View {
    let items: [Sync.PendingDeletion]
    let done: ([Sync.PendingDeletion]) -> Void
    @State private var checked: Set<String> = []

    var body: some View {
        VStack(spacing: 0) {
            Form {
                Section {
                    ForEach(items) { item in
                        Toggle(
                            isOn: Binding(
                                get: { checked.contains(item.id) },
                                set: { if $0 { checked.insert(item.id) } else { checked.remove(item.id) } })
                        ) {
                            VStack(alignment: .leading, spacing: 1) {
                                Text(item.name)
                                Text("\(Self.kindTitle(item.kind)) · \(item.machine) · \(item.deletedAt)")
                                    .font(.caption).foregroundStyle(.secondary)
                            }
                        }
                    }
                } header: {
                    Text(L("Синхронизация хочет удалить %@ элемент(ов)", "\(items.count)"))
                } footer: {
                    Text(
                        L(
                            "Удаления пришли с другой машины. Отмеченное будет удалено, остальное останется и больше не будет предлагаться к удалению. Перед удалением делается резервная копия."
                        ))
                }
            }
            .formStyle(.grouped)
            Divider()
            HStack {
                Button(L("Выбрать все")) { checked = Set(items.map(\.id)) }
                Spacer()
                Button(L("Оставить все")) { done([]) }.keyboardShortcut(.cancelAction)
                Button(L("Удалить отмеченные"), role: .destructive) { done(items.filter { checked.contains($0.id) }) }
                    .disabled(checked.isEmpty)
            }
            .padding()
        }
        .frame(width: 520, height: 460)
    }

    static func kindTitle(_ kind: String) -> String {
        switch kind {
        case "host": L("хост")
        case "snippet": L("сниппет")
        case "tunnel": L("туннель")
        case "desktop": L("удалённый стол")
        default: kind
        }
    }
}

/// Синхронизация хочет расширить права AI-агентов — применяется только после явного согласия.
struct AgentEscalationsSheet: View {
    let items: [Sync.AgentEscalation]
    let done: (Bool) -> Void

    var body: some View {
        VStack(spacing: 0) {
            Form {
                Section {
                    ForEach(items) { item in
                        LabeledContent(item.host == "*" ? L("Все хосты") : item.host) {
                            if let from = item.from, let to = item.to {
                                Text("\(from.title) → \(to.title)")
                            } else if let rule = item.rule {
                                Text(L("Разрешить без подтверждения: %@", rule)).font(.body.monospaced())
                            }
                        }
                    }
                } header: {
                    Text(L("Синхронизация расширяет права агентов"))
                } footer: {
                    Text(L("Изменения пришли с другой машины. Без вашего согласия они не применяются; отклонённые больше не предлагаются."))
                }
            }
            .formStyle(.grouped)
            Divider()
            HStack {
                Spacer()
                Button(L("Отклонить")) { done(false) }.keyboardShortcut(.cancelAction)
                Button(L("Применить")) { done(true) }.keyboardShortcut(.defaultAction)
            }
            .padding()
        }
        .frame(width: 520, height: 400)
    }
}
