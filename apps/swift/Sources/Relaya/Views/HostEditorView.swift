import RelayaCore
import SwiftUI

/// Редактор хоста. Пишет прямо в ~/.ssh/config.
struct HostEditorView: View {
    @Environment(AppModel.self) private var model
    @Environment(\.dismiss) private var dismiss

    private let requestedAlias: String?
    @State private var host: SSHHost
    @State private var portText: String
    @State private var keepAliveText: String
    @State private var error: String?
    @State private var showPreview = true
    @State private var password = ""
    @State private var passwordEdited = false
    @State private var hasSavedPassword = false
    @State private var storeInKeychain = true
    /// ~/.ssh/config и список ключей читаются один раз при открытии, а не на каждую перерисовку (П6).
    @State private var didLoadDocument = false
    @State private var document: SSHConfigDocument?
    @State private var editorSnapshot: SSHHostEditorSnapshot?
    @State private var keyFiles: [String] = []

    private enum RouteKind: Hashable {
        case inherit, direct, jump, command, unavailable
    }
    @State private var routeKind: RouteKind = .inherit
    @State private var jumpTarget = ""
    @State private var routeCommand = ""
    /// Маршрут в снимке ~/.ssh/config на момент открытия редактора — базис сравнения «изменено ли».
    @State private var snapshotRoute: SSHBlockRoute = .inherit

    init(original: SSHHost?, draft: SSHHost) {
        requestedAlias = original?.alias
        let initial = original.map { SSHHost(alias: $0.alias) } ?? draft
        _host = State(initialValue: initial)
        _portText = State(initialValue: initial.port.map(String.init) ?? "22")
        _keepAliveText = State(initialValue: initial.serverAliveInterval.map(String.init) ?? "")
    }

    var body: some View {
        VStack(spacing: 0) {
            header
            ScrollView {
                VStack(alignment: .leading, spacing: 14) {
                    if let block = existingBlock, block.isShared {
                        Banner(
                            text: L("Хост объявлен вместе с другими алиасами (Host a b). Чтобы не разорвать блок, отредактируйте ~/.ssh/config вручную."),
                            color: Theme.org, tint: Theme.orgTint)
                    }
                    if document != nil {
                        basics
                        auth
                        network
                        preview
                    }
                }
                .padding(.horizontal, 24)
                .padding(.bottom, 14)
            }
            footer
        }
        // UI-M3: the sheet never outgrows a 13" MacBook Air screen.
        .frame(minWidth: 560, idealWidth: 640, maxWidth: 900, minHeight: 480, idealHeight: 760, maxHeight: .infinity)
        .background(Theme.bg)
        .onAppear(perform: loadDocumentOnce)
    }

    private func loadDocumentOnce() {
        guard !didLoadDocument else { return }
        didLoadDocument = true
        do {
            let loaded = try model.store.loadDocument()
            if let requestedAlias {
                let snapshot = try SSHHostEditorSnapshot(document: loaded, alias: requestedAlias)
                editorSnapshot = snapshot
                host = snapshot.host
                portText = snapshot.portText
                keepAliveText = snapshot.keepAliveText
                if !snapshot.block.isShared {
                    hasSavedPassword = model.keychain.hasPassword(for: snapshot.credentialAccount)
                }
            }
            loadRouteFromSnapshot()
            keyFiles = Self.scanKeyFiles()
            document = loaded
        } catch {
            self.error = error.localizedDescription
        }
    }

    // MARK: - Разделы

    private var header: some View {
        HStack(spacing: 12) {
            Text(requestedAlias == nil ? L("Новый хост") : L("Изменить хост"))
                .font(.system(size: 17, weight: .bold))
            Spacer()
        }
        .padding(.horizontal, 24)
        .padding(.top, 18)
        .padding(.bottom, 14)
    }

    private var basics: some View {
        FormGroup(title: L("Основное")) {
            FieldRow(L("Алиас (Host)")) {
                MonoField(text: aliasInput, placeholder: "staging-web", width: 300)
                    .help(L("Короткое имя без «@» и пробелов. Можно вставить user@host:port — разложим по полям."))
            }
            FieldRow(L("Адрес (HostName)")) {
                MonoField(text: optional(\.hostName), placeholder: "staging.example.com", width: 300)
            }
            FieldRow(L("Порт")) {
                MonoField(text: $portText, placeholder: "22", width: 80)
            }
            FieldRow(L("Пользователь")) {
                MonoField(text: optional(\.user), placeholder: "ubuntu", width: 300)
            }
            FieldRow(L("Группа")) {
                HStack(spacing: 4) {
                    MonoField(text: optional(\.group), placeholder: L("без группы"), width: 270)
                    Menu {
                        ForEach(model.groups, id: \.self) { g in
                            Button(g) { host.group = g }
                        }
                    } label: {
                        Image(systemName: "chevron.down")
                    }
                    .menuStyle(.borderlessButton)
                    .menuIndicator(.hidden)
                    .frame(width: 26)
                    .disabled(model.groups.isEmpty)
                }
            }
            FieldRow(L("Метки")) {
                TagEditor(tags: $host.tags, suggestions: model.allTags)
            }
            // Е.17: ОС можно задать вручную, если определение не сработало (OpenWrt без /etc/os-release и т. п.).
            FieldRow(L("ОС")) {
                Picker(L("ОС"), selection: $host.os) {
                    Text(L("определить автоматически")).tag(ServerOS?.none)
                    ForEach(ServerOS.allCases, id: \.self) { Text($0.title).tag(ServerOS?.some($0)) }
                }
                .labelsHidden()
                .frame(width: 300)
            }
            FieldRow(L("Цвет"), last: true) {
                HStack(spacing: 8) {
                    ColorDot(color: nil, label: L("Без цвета"), selected: host.color == nil) { host.color = nil }
                    ForEach(Theme.hostColors, id: \.name) { c in
                        ColorDot(color: c.color, label: c.label, selected: host.color == c.name) { host.color = c.name }
                    }
                }
            }
        }
    }

    private var auth: some View {
        FormGroup(title: L("Аутентификация")) {
            FieldRow(L("Ключ")) {
                Picker(L("Ключ"), selection: optional(\.identityFile)) {
                    Text(L("по умолчанию / пароль")).tag("")
                    ForEach(keyFiles, id: \.self) { Text($0).tag($0) }
                    if let f = host.identityFile, !f.isEmpty, !keyFiles.contains(f) { Text(f).tag(f) }
                }
                .labelsHidden()
                .frame(width: 300)
            }
            // Дополнительные IdentityFile блока: ssh пробует их по порядку после первого (чек-лист 2.3).
            FieldRow(L("Ещё ключи")) {
                VStack(alignment: .leading, spacing: 4) {
                    ForEach(Array(extraKeys.enumerated()), id: \.offset) { i, f in
                        HStack(spacing: 6) {
                            Text(f).font(.system(size: 12, design: .monospaced))
                            Button {
                                removeExtraKey(at: i)
                            } label: {
                                Image(systemName: "minus.circle")
                            }
                            .buttonStyle(.borderless).accessibilityLabel(L("Убрать ключ %@", f))
                        }
                    }
                    Menu(L("Добавить ключ")) {
                        ForEach(keyFiles.filter { $0 != host.identityFile && !extraKeys.contains($0) }, id: \.self) { f in
                            Button(f) { addExtraKey(f) }
                        }
                    }
                    .fixedSize()
                    .disabled(host.identityFile?.isEmpty != false)
                }
            }
            FieldRow(L("Хранить пароль в Keychain")) {
                Toggle("", isOn: $storeInKeychain).labelsHidden().toggleStyle(.checkbox)
                    .help(L("Включено — Relaya сама подставит пароль при подключении. Выключено — пароль не сохраняется, ssh спросит его в терминале."))
            }
            FieldRow(L("Пароль")) {
                HStack(spacing: 6) {
                    Text(passwordStatus)
                        .font(.system(size: 12))
                        .foregroundStyle(Theme.tx2)
                    SecureField(hasSavedPassword ? "••••••••" : L("не сохранён"), text: $password)
                        .textFieldStyle(.roundedBorder)
                        .frame(width: 160)
                        .disabled(!storeInKeychain)
                        .onChange(of: password) { passwordEdited = true }
                    if hasSavedPassword, let account = editorSnapshot?.credentialAccount, let document {
                        Button(L("Удалить из Keychain")) {
                            do {
                                let current = try model.store.loadDocument()
                                guard current.text.utf8.elementsEqual(document.text.utf8) else {
                                    throw SSHConfigDocument.EditError.stalePreview
                                }
                                try model.keychain.deletePassword(for: account)
                                hasSavedPassword = false
                                password = ""
                                passwordEdited = false
                            } catch {
                                self.error = error.localizedDescription
                            }
                        }
                        .buttonStyle(.relaya(.ghost, height: 24))
                    }
                }
            }
            FieldRow(L("Агент-форвардинг"), last: true) {
                Picker(L("Агент-форвардинг"), selection: tri(\.forwardAgentValue, \.forwardAgent)) { triOptions }
                    .labelsHidden().frame(width: 200)
            }
        }
    }

    private var network: some View {
        FormGroup(title: L("Сеть")) {
            FieldRow(L("Маршрут")) {
                VStack(alignment: .trailing, spacing: 4) {
                    Picker(L("Тип маршрута"), selection: $routeKind) {
                        Text(L("Как в конфиге")).tag(RouteKind.inherit)
                        Text(L("Напрямую")).tag(RouteKind.direct)
                        Text(L("Через хост (ProxyJump)")).tag(RouteKind.jump)
                        Text(L("Через команду (ProxyCommand)")).tag(RouteKind.command)
                        if snapshotRoute == .unavailable {
                            Text(L("Требует ручной настройки")).tag(RouteKind.unavailable)
                        }
                    }
                    .labelsHidden()
                    .frame(width: 300)
                    .disabled(snapshotRoute == .unavailable)
                    if snapshotRoute == .unavailable {
                        Text(L("Измените маршрут вручную в ~/.ssh/config."))
                            .font(.system(size: 11))
                            .foregroundStyle(Theme.org)
                            .fixedSize(horizontal: false, vertical: true)
                            .frame(width: 300, alignment: .trailing)
                    }
                }
            }
            routeDetails
            FieldRow("Keepalive") {
                HStack(spacing: 6) {
                    MonoField(text: $keepAliveText, placeholder: "—", width: 60)
                    Text(L("сек")).font(.system(size: 12)).foregroundStyle(Theme.tx2)
                }
            }
            FieldRow(L("Сжатие")) {
                Picker(L("Сжатие"), selection: tri(\.compressionValue, \.compression)) { triOptions }
                    .labelsHidden().frame(width: 200)
            }
            FieldRow(L("Сессия tmux"), last: true) {
                Toggle(L("Переподключение возвращает в ту же сессию"), isOn: $host.tmux).toggleStyle(.checkbox)
                    .help(L("Закрытие вкладки завершает сессию; после обрыва сервер сам закроет её, если не подключиться вовремя."))
            }
        }
    }

    /// Локализованная подсказка %h/%p: доверие к команде из конфига и запрет секретов.
    private static let routeHint =
        "При подключении SSH выполнит команду на Mac. Используйте только доверенную команду без секретов. %h — адрес, %p — порт."

    /// Поля выбранного маршрута: хост-прыжок или однострочная команда.
    @ViewBuilder private var routeDetails: some View {
        switch routeKind {
        case .jump:
            FieldRow("ProxyJump") {
                VStack(alignment: .trailing, spacing: 4) {
                    Picker("ProxyJump", selection: $jumpTarget) {
                        if jumpTarget.isEmpty {
                            Text(L("выберите хост")).tag("").disabled(true)
                        }
                        ForEach(model.hosts.filter { $0.alias != originalAlias }) { h in
                            Text("\(h.alias) (\(h.subtitle))").tag(h.alias)
                        }
                        if !jumpTarget.isEmpty, !model.hosts.contains(where: { $0.alias == jumpTarget }) {
                            Text(jumpTarget).tag(jumpTarget)
                        }
                    }
                    .labelsHidden()
                    .frame(width: 300)
                    routeErrorLine
                }
            }
        case .command:
            FieldRow("ProxyCommand") {
                VStack(alignment: .trailing, spacing: 4) {
                    // Строго одна строка: директива конфига не может переноситься.
                    MonoField(text: $routeCommand, placeholder: "ssh -W %h:%p bastion", width: 300)
                        .lineLimit(1)
                        .accessibilityLabel("ProxyCommand")
                        .help(L(Self.routeHint))
                    Text(L(Self.routeHint))
                        .font(.system(size: 11))
                        .foregroundStyle(Theme.tx2)
                        .fixedSize(horizontal: false, vertical: true)
                        .frame(width: 300, alignment: .trailing)
                    routeErrorLine
                }
            }
        default:
            EmptyView()
        }
    }

    @ViewBuilder private var routeErrorLine: some View {
        if let message = routeError ?? candidateError {
            Text(message)
                .font(.system(size: 11))
                .foregroundStyle(Theme.red)
                .fixedSize(horizontal: false, vertical: true)
                .frame(width: 300, alignment: .trailing)
        }
    }

    private var preview: some View {
        let lines = diffLines
        let added = lines.filter { $0.kind == .added }.count
        let removed = lines.filter { $0.kind == .removed }.count
        return VStack(alignment: .leading, spacing: 0) {
            Button {
                showPreview.toggle()
            } label: {
                HStack(spacing: 8) {
                    Image(systemName: showPreview ? "chevron.down" : "chevron.right")
                        .font(.system(size: 10, weight: .semibold))
                    Text(L("Превью ~/.ssh/config")).fontWeight(.bold)
                    Spacer()
                    if added > 0 { Text("+\(added)").foregroundStyle(Theme.grn) }
                    if removed > 0 { Text("−\(removed)").foregroundStyle(Theme.red) }
                    if added + removed == 0 { Text(L("без изменений")).foregroundStyle(Theme.tx2) }
                }
                .font(.system(size: 13))
                .padding(.horizontal, 12)
                .padding(.vertical, 8)
                .contentShape(.rect)
            }
            .buttonStyle(.plain)
            .foregroundStyle(Theme.tx)

            if showPreview {
                Divider().overlay(Theme.line2)
                VStack(alignment: .leading, spacing: 0) {
                    ForEach(Array(lines.enumerated()), id: \.offset) { _, line in
                        DiffRow(line: line)
                    }
                }
                .padding(.vertical, 6)
                .textSelection(.enabled)
            }
        }
        .background(Theme.bg2, in: .rect(cornerRadius: 12, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 12, style: .continuous).strokeBorder(Theme.line, lineWidth: 0.5))
    }

    private var footer: some View {
        HStack(spacing: 8) {
            if let error {
                Label(error, systemImage: "exclamationmark.triangle.fill")
                    .font(.system(size: 12))
                    .foregroundStyle(Theme.red)
                    .lineLimit(2)
            } else {
                Text(locationText)
                    .font(.system(size: 11, design: .monospaced))
                    .foregroundStyle(Theme.tx2)
            }
            Spacer()
            Button(L("Отмена")) { dismiss() }
                .buttonStyle(.relaya)
                .keyboardShortcut(.cancelAction)
            Button(L("Сохранить")) { save() }
                .buttonStyle(.relayaPrimary)
                .keyboardShortcut(.defaultAction)
                .disabled(saveDisabledReason != nil || existingBlock?.isShared == true)
                .help(saveDisabledReason ?? "")
        }
        .padding(.horizontal, 24)
        .padding(.vertical, 14)
        .overlay(alignment: .top) { Divider().overlay(Theme.line) }
    }

    // MARK: - Данные

    private var originalAlias: String? { editorSnapshot?.host.alias }
    private var existingBlock: SSHConfigDocument.Block? { editorSnapshot?.block }

    private var locationText: String {
        if let block = existingBlock { return L("~/.ssh/config : строка %@", "\(block.hostLine + 1)") }
        return L("~/.ssh/config : в конец файла")
    }

    /// Хост из полей формы в том виде, в каком он попадёт в конфиг.
    private var normalized: SSHHost {
        var h = host
        func clean(_ s: String?) -> String? {
            let t = s?.trimmingCharacters(in: .whitespaces) ?? ""
            return t.isEmpty ? nil : t
        }
        h.alias = h.alias.trimmingCharacters(in: .whitespaces)
        h.hostName = clean(h.hostName)
        h.user = clean(h.user)
        h.group = clean(h.group)
        h.identityFile = clean(h.identityFile)
        h.proxyJump = clean(h.proxyJump)
        let port = Int(portText.trimmingCharacters(in: .whitespaces))
        // Явный «Port 22» из конфига сохраняется; новый 22 не пишется (это значение по умолчанию).
        h.port = port == 22 && editorSnapshot?.host.port != 22 ? nil : port
        h.serverAliveInterval = Int(keepAliveText.trimmingCharacters(in: .whitespaces))
        h.tags = SSHConfigParser.splitTags(h.tags.joined(separator: ","))
        return h
    }

    // MARK: - Маршрут

    /// Инициализация полей маршрута из снимка, загруженного при открытии, а не из host.proxyJump.
    private func loadRouteFromSnapshot() {
        guard let route = editorSnapshot?.route else {
            if let jump = host.proxyJump, !jump.isEmpty {
                routeKind = .jump
                jumpTarget = jump
            }
            return
        }
        snapshotRoute = route
        switch route {
        case .inherit: routeKind = .inherit
        case .direct: routeKind = .direct
        case .jump(let destination):
            routeKind = .jump
            jumpTarget = destination
        case .command(let command):
            routeKind = .command
            routeCommand = command
        case .unavailable:
            // Ядро не может безопасно переписать директиву (Include, общий блок, перекрывающие Host/Match).
            routeKind = .unavailable
        }
    }

    private var routeError: String? {
        switch routeKind {
        case .jump where !Self.isRouteLine(jumpTarget):
            return L("Укажите маршрут одной непустой строкой.")
        case .command where !Self.isRouteLine(routeCommand):
            return L("Укажите маршрут одной непустой строкой.")
        default:
            return nil
        }
    }

    /// Директива маршрута — одна строка: без CR/LF, NUL и состоять не только из пробелов.
    private static func isRouteLine(_ s: String) -> Bool {
        if s.utf8.contains(where: { $0 == 0 || $0 == 10 || $0 == 13 }) { return false }
        return !s.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    private var chosenRouteValue: SSHBlockRoute? {
        switch routeKind {
        case .inherit: return .inherit
        case .direct: return .direct
        case .jump:
            guard Self.isRouteLine(jumpTarget) else { return nil }
            return .jump(jumpTarget.trimmingCharacters(in: .whitespacesAndNewlines))
        case .command:
            guard Self.isRouteLine(routeCommand) else { return nil }
            return .command(routeCommand)
        case .unavailable: return nil
        }
    }

    /// Маршрут для записи; nil — оставить в конфиге как есть (и если выбор совпадает со снимком).
    private var desiredRoute: SSHBlockRoute? {
        guard let value = chosenRouteValue, value != snapshotRoute else { return nil }
        return value
    }

    /// Документ, который будет записан: снимок + поля хоста + выбранный маршрут. Превью и сохранение считают одно и то же.
    private var candidate: Result<SSHConfigDocument, any Error>? {
        guard let document, validationError == nil, routeError == nil else { return nil }
        return Result { try document.updated(host: normalized, originalAlias: originalAlias, route: desiredRoute) }
    }

    private var candidateError: String? {
        if case .failure(let failure) = candidate { return failure.localizedDescription }
        return nil
    }

    /// Причина, по которой «Сохранить» недоступна: поля, маршрут, отсутствие снимка или ошибка сборки кандидата.
    private var saveDisabledReason: String? {
        if document == nil { return error ?? L("Не удалось прочитать ~/.ssh/config. Обновите список хостов и откройте редактор заново.") }
        if let validationError { return validationError }
        if let routeError { return routeError }
        return candidateError
    }

    /// IdentityFile после первого.
    private var extraKeys: [String] { Array(host.identityFiles.dropFirst()) }

    private func addExtraKey(_ f: String) {
        guard let first = host.identityFile, !first.isEmpty else { return }
        host.identityFiles = [first] + extraKeys + [f]
    }

    private func removeExtraKey(at i: Int) {
        var rest = extraKeys
        rest.remove(at: i)
        host.identityFiles = rest.isEmpty ? [] : [host.identityFile ?? ""] + rest
    }

    /// Вставили `user@host:port` в алиас — раскладываем по полям (чек-лист 2.4, как на Windows/Linux).
    private func splitDestination(_ value: String) {
        guard value.contains("@") || value.contains("ssh://") || value.filter({ $0 == ":" }).count == 1 else { return }
        let d = Destination.parse(value)
        guard !d.host.isEmpty else { return }
        if let u = d.user { host.user = u }
        host.hostName = d.host
        if let p = d.port { portText = String(p) }
        host.alias = d.host.split(separator: ".").first.map(String.init) ?? d.host
    }

    private var validationError: String? {
        let h = normalized
        if h.alias.isEmpty { return L("Укажите алиас") }
        if h.alias.contains(where: \.isWhitespace) || SSHConfigParser.isPattern(h.alias) {
            return L("Алиас без пробелов и символов * ? !")
        }
        if h.alias != originalAlias, document?.block(for: h.alias) != nil {
            return L("Хост «%@» уже есть", "\(h.alias)")
        }
        let p = portText.trimmingCharacters(in: .whitespaces)
        if !p.isEmpty, !(1...65535).contains(Int(p) ?? 0) { return L("Порт — число от 1 до 65535") }
        let k = keepAliveText.trimmingCharacters(in: .whitespaces)
        if !k.isEmpty, (Int(k) ?? -1) < 0 { return L("Keepalive — число секунд") }
        return nil
    }

    private var diffLines: [LineDiff.Line] {
        guard let snapshot = document, case .success(let new)? = candidate else { return [] }
        let old = originalAlias.map { snapshot.currentLines(for: $0) } ?? []
        return LineDiff.diff(old, new.currentLines(for: normalized.alias))
    }

    /// Файлы приватных ключей в ~/.ssh — те, у которых рядом лежит `.pub`.
    private static func scanKeyFiles() -> [String] {
        let dir = RelayaPaths.sshDirectory
        let names = (try? FileManager.default.contentsOfDirectory(atPath: dir.path)) ?? []
        return
            names
            .filter { names.contains($0 + ".pub") }
            .sorted()
            .map { "~/.ssh/\($0)" }
    }

    private var passwordStatus: String {
        if !storeInKeychain { return hasSavedPassword ? L("удалим из Keychain") : L("не храним") }
        if passwordEdited, !password.isEmpty { return L("сохраним в Keychain") }
        return hasSavedPassword ? L("в Keychain") : ""
    }

    private func save() {
        guard let document, case .success(let preview)? = candidate, validationError == nil, routeError == nil,
            existingBlock?.isShared != true
        else { return }
        do {
            // Превью и запись идут по одному кандидату; сохранение отклоняется, если конфиг на диске изменился.
            try model.save(normalized, originalAlias: originalAlias, preview: preview, snapshot: document)
            let account = normalized.keychainAccount
            if !storeInKeychain {
                // Галочка снята — в Keychain для этого хоста ничего не остаётся.
                try model.keychain.deletePassword(for: account)
            } else if passwordEdited, !password.isEmpty {
                try model.keychain.setPassword(password, for: account)
            }
            // New credentials: background probes may log in again (B-2).
            model.loginMayRetry(normalized.alias)
            dismiss()
        } catch {
            self.error = error.localizedDescription
        }
    }

    // MARK: - Привязки полей

    private var aliasInput: Binding<String> {
        Binding(
            get: { host.alias },
            set: {
                host.alias = $0
                splitDestination($0)
            })
    }

    private func optional(_ keyPath: WritableKeyPath<SSHHost, String?>) -> Binding<String> {
        Binding(get: { host[keyPath: keyPath] ?? "" }, set: { host[keyPath: keyPath] = $0 })
    }

    /// Тристейт как в ssh_config: «Как в конфиге» (директивы нет — наследуется от Host *), «Да», «Нет».
    private func tri(_ value: WritableKeyPath<SSHHost, String?>, _ flag: WritableKeyPath<SSHHost, Bool?>) -> Binding<String> {
        Binding(
            get: { host[keyPath: value] ?? (host[keyPath: flag] == true ? "yes" : "") },
            set: {
                host[keyPath: value] = $0.isEmpty ? nil : $0
                host[keyPath: flag] = $0.isEmpty ? nil : $0 == "yes"
            })
    }

    @ViewBuilder private var triOptions: some View {
        Text(L("Как в конфиге")).tag("")
        Text(L("Да")).tag("yes")
        Text(L("Нет")).tag("no")
    }
}

// MARK: - Элементы формы из макета

private struct FormGroup<Content: View>: View {
    let title: String
    @ViewBuilder let content: Content

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(title.uppercased())
                .font(.system(size: 11, weight: .semibold))
                .foregroundStyle(Theme.tx2)
                .padding(.leading, 4)
            VStack(spacing: 0) { content }
                .background(Theme.bg2, in: .rect(cornerRadius: 12, style: .continuous))
                .overlay(RoundedRectangle(cornerRadius: 12, style: .continuous).strokeBorder(Theme.line, lineWidth: 0.5))
        }
    }
}

private struct FieldRow<Content: View>: View {
    let label: String
    var last = false
    @ViewBuilder let content: Content

    init(_ label: String, last: Bool = false, @ViewBuilder content: () -> Content) {
        self.label = label
        self.last = last
        self.content = content()
    }

    var body: some View {
        HStack(spacing: 10) {
            Text(label)
                .font(.system(size: 13))
                .foregroundStyle(Theme.tx)
            Spacer(minLength: 12)
            content
        }
        .padding(.horizontal, 12)
        .frame(minHeight: 38)
        .overlay(alignment: .bottom) {
            if !last { Divider().overlay(Theme.line2).padding(.leading, 12) }
        }
    }
}

private struct MonoField: View {
    @Binding var text: String
    let placeholder: String
    let width: CGFloat

    var body: some View {
        TextField(placeholder, text: $text)
            .textFieldStyle(.roundedBorder)
            .font(.system(size: 12.5, design: .monospaced))
            .frame(width: width)
            .autocorrectionDisabled()
    }
}

/// Метки: пилюли с крестиком + поле ввода (Enter или запятая добавляют) + меню существующих.
private struct TagEditor: View {
    @Binding var tags: [String]
    let suggestions: [String]
    @State private var input = ""

    var body: some View {
        VStack(alignment: .trailing, spacing: 6) {
            if !tags.isEmpty {
                HStack(spacing: 4) {
                    ForEach(tags, id: \.self) { tag in
                        TagChip(tag: tag) { tags.removeAll { $0 == tag } }
                    }
                }
            }
            HStack(spacing: 4) {
                TextField(L("prod, личное, db…"), text: $input)
                    .textFieldStyle(.roundedBorder)
                    .font(.system(size: 12.5))
                    .frame(width: 270)
                    .onSubmit(commit)
                    .onChange(of: input) { _, new in
                        if new.contains(",") { commit() }
                    }
                Menu {
                    ForEach(available, id: \.self) { tag in
                        Button(tag) { tags.append(tag) }
                    }
                } label: {
                    Image(systemName: "chevron.down")
                }
                .menuStyle(.borderlessButton)
                .menuIndicator(.hidden)
                .frame(width: 26)
                .disabled(available.isEmpty)
                .help(L("Существующие метки"))
            }
        }
    }

    private var available: [String] {
        let have = Set(tags.map { $0.lowercased() })
        return suggestions.filter { !have.contains($0.lowercased()) }
    }

    private func commit() {
        tags = SSHConfigParser.splitTags((tags + [input]).joined(separator: ","))
        input = ""
    }
}

private struct ColorDot: View {
    let color: Color?
    let label: String
    let selected: Bool
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            ZStack {
                if let color {
                    Circle().fill(color)
                } else {
                    Circle().strokeBorder(Theme.line, lineWidth: 1)
                }
            }
            .frame(width: 18, height: 18)
            .padding(2.5)
            .overlay {
                if selected { Circle().strokeBorder(color ?? Theme.tx2, lineWidth: 1.5) }
            }
            .contentShape(.circle)
        }
        .buttonStyle(.plain)
        .help(label)
        .accessibilityLabel(label)
        .accessibilityAddTraits(selected ? .isSelected : [])
    }
}

private struct DiffRow: View {
    let line: LineDiff.Line

    var body: some View {
        HStack(spacing: 0) {
            Text(sign)
                .frame(width: 22)
                .foregroundStyle(color)
            Text(line.text.isEmpty ? " " : line.text)
                .foregroundStyle(line.kind == .same ? Theme.tx2 : Theme.tx)
            Spacer(minLength: 0)
        }
        .font(.system(size: 12, design: .monospaced))
        .padding(.vertical, 1)
        .background(background)
    }

    private var sign: String {
        switch line.kind {
        case .same: " "
        case .added: "+"
        case .removed: "−"
        }
    }

    private var color: Color {
        switch line.kind {
        case .same: Theme.tx2
        case .added: Theme.grn
        case .removed: Theme.red
        }
    }

    private var background: Color {
        switch line.kind {
        case .same: .clear
        case .added: Theme.grnTint
        case .removed: Theme.redTint
        }
    }
}

struct Banner: View {
    let text: String
    let color: Color
    let tint: Color

    var body: some View {
        HStack(alignment: .top, spacing: 8) {
            Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(color)
            Text(text).fixedSize(horizontal: false, vertical: true)
        }
        .font(.system(size: 12))
        .padding(10)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(tint, in: .rect(cornerRadius: 12, style: .continuous))
    }
}
