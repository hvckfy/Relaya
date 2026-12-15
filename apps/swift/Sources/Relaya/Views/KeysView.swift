import RelayaCore
import SwiftUI

/// Экран «Ключи»: пары ключей из ~/.ssh и инспектор.
struct KeysView: View {
    @Environment(AppModel.self) private var model
    @State private var keys: [SSHKey] = []
    @State private var inAgent: Set<String> = []
    @State private var selection: SSHKey.ID?
    @State private var loading = true
    @State private var generate = false
    @State private var deploy: SSHKey?
    @State private var editHosts: SSHKey?
    @State private var confirmDelete: SSHKey?
    @State private var askPassphrase: SSHKey?
    @State private var message: String?

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 8) {
                Text(L("Ключи")).font(.system(size: 15, weight: .bold))
                Text("~/.ssh · \(keys.count)").font(.system(size: 12, design: .monospaced)).foregroundStyle(Theme.tx2)
                Spacer()
                Button(L("Сгенерировать…")) { generate = true }.buttonStyle(.relayaPrimary)
                Button(L("Показать в Finder")) {
                    NSWorkspace.shared.open(SSHPaths.sshDirectory)
                }
                .buttonStyle(.relaya)
            }
            .padding(.horizontal, 16)
            .frame(height: 48)
            .overlay(alignment: .bottom) { Rectangle().fill(Theme.line).frame(height: 0.5) }

            HStack(spacing: 0) {
                keysTable
                    .overlay {
                        if loading {
                            ProgressView()
                        } else if keys.isEmpty {
                            VStack(spacing: 8) {
                                Text(L("В ~/.ssh нет ключей")).foregroundStyle(Theme.tx2)
                                Button(L("Сгенерировать ed25519")) { generate = true }.buttonStyle(.relayaPrimary)
                            }
                        }
                    }

                if let key = keys.first(where: { $0.id == selection }) {
                    Rectangle().fill(Theme.line).frame(width: 0.5)
                    inspector(key)
                        .frame(width: 320)
                }
            }
        }
        .background(Theme.content)
        .task { await reload() }
        .sheet(isPresented: $generate) {
            GenerateKeySheet { path in
                Task {
                    await reload()
                    selection = path
                }
            }
        }
        .sheet(item: $editHosts) { key in
            KeyHostsSheet(key: key)
        }
        .sheet(item: $deploy) { key in
            DeployKeySheet(key: key) { Task { await reload() } }
                .environment(model)
        }
        .sheet(item: $askPassphrase) { key in
            PasswordSheet(title: L("Passphrase для %@", "\(key.name)"), saveLabel: L("Сохранить в Keychain macOS")) { phrase, _ in
                Task { await addToAgent(key, passphrase: phrase) }
            }
        }
        .confirmationDialog(
            L("Переместить %@ в Корзину?", "\(confirmDelete?.name ?? "")"),
            isPresented: Binding(get: { confirmDelete != nil }, set: { if !$0 { confirmDelete = nil } }),
            presenting: confirmDelete
        ) { key in
            Button(L("В Корзину"), role: .destructive) { trash(key) }
        } message: { key in
            let names = hosts(using: key).map(\.alias)
            Text(
                names.isEmpty
                    ? L("Ключ не указан ни у одного хоста в ~/.ssh/config. Файлы можно будет восстановить из Корзины.")
                    : L("Перестанут подключаться по этому ключу: %@. Файлы можно будет восстановить из Корзины.", "\(names.joined(separator: ", "))"))
        }
        .alert(L("Ключи"), isPresented: Binding(get: { message != nil }, set: { if !$0 { message = nil } })) {
            Button("OK", role: .cancel) {}
        } message: {
            Text(message ?? "")
        }
    }

    // Отдельно от body: иначе компилятор не успевает вывести типы всего экрана.
    private var keysTable: some View {
        Table(keys, selection: $selection) {
            TableColumn(L("Имя файла")) { (k: SSHKey) in Text(k.name).font(.system(size: 12.5, design: .monospaced)) }
            TableColumn(L("Тип")) { (k: SSHKey) in Text(k.type) }.width(70)
            TableColumn(L("Отпечаток")) { (k: SSHKey) in
                Text(k.fingerprint).font(.system(size: 11.5, design: .monospaced)).lineLimit(1).truncationMode(.middle)
            }
            TableColumn("Passphrase") { (k: SSHKey) in Text(k.hasPassphrase ? L("да") : L("нет")) }.width(80)
            TableColumn(L("В агенте ⓘ")) { (k: SSHKey) in AgentCell(inAgent: inAgent.contains(k.fingerprint)) }.width(80)
            TableColumn(L("Хосты")) { (k: SSHKey) in Text("\(hosts(using: k).count)") }.width(50)
        }
        // Заголовки Table не показывают свои подсказки — даём её всей таблице, ячейкам «В агенте» — свою.
        .help(Self.agentHelp)
    }

    // Инспектор ключа по HIG: сгруппированная форма с секциями, LabeledContent и системные кнопки,
    // а не свои подписи-капсом и плашки.
    private func inspector(_ key: SSHKey) -> some View {
        let using = (try? model.store.loadDocument().text).map { KeyHosts.hosts($0, key: key.path) } ?? []
        return Form {
            Section {
                LabeledContent(L("Тип"), value: key.type)
                if let created = key.created {
                    LabeledContent(L("Создан"), value: created.formatted(date: .abbreviated, time: .omitted))
                }
                LabeledContent(L("Passphrase"), value: key.hasPassphrase ? L("есть") : L("нет"))
                LabeledContent(L("Отпечаток")) {
                    Text(key.fingerprint).font(.system(.caption, design: .monospaced)).textSelection(.enabled)
                        .multilineTextAlignment(.trailing)
                }
            } header: {
                Text(key.name).font(.headline)
            }

            Section {
                Text(key.publicKey)
                    .font(.system(.caption, design: .monospaced))
                    .textSelection(.enabled)
                    .lineLimit(5)
                Button(L("Копировать публичный ключ")) {
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString(key.publicKey, forType: .string)
                }
            } header: {
                Text(L("Публичный ключ"))
            }

            Section {
                if using.isEmpty {
                    Text(L("Ни один хост не указывает этот ключ в IdentityFile."))
                        .foregroundStyle(.secondary)
                }
                ForEach(using, id: \.self) { alias in
                    let h = model.hosts.first { $0.alias == alias }
                    LabeledContent {
                        Text(h?.subtitle ?? "")
                    } label: {
                        Label(alias, systemImage: h?.isGitService ?? true ? "arrow.triangle.branch" : "server.rack")
                    }
                }
                Button(L("Изменить хосты…")) { editHosts = key }
            } header: {
                Text(L("Используется хостами · %@", "\(using.count)"))
            } footer: {
                Text(
                    L(
                        "Выбранные хосты и git-серверы ходят только с этим ключом (IdentitiesOnly), без перебора ключей агента. Git-серверы (User git) не показываются в списке хостов и не синхронизируются."
                    ))
            }

            Section {
                Button(L("Разложить на хосты…")) { deploy = key }
                if inAgent.contains(key.fingerprint) {
                    LabeledContent(L("ssh-agent"), value: L("ключ загружен"))
                    Button(L("Убрать из агента")) { Task { await removeFromAgent(key) } }
                        .help(L("ssh-add -d: выгрузить ключ из памяти ssh-agent. Файлы ключа и passphrase в Keychain остаются."))
                } else {
                    Button(L("Добавить в агент")) {
                        if key.hasPassphrase { askPassphrase = key } else { Task { await addToAgent(key, passphrase: nil) } }
                    }
                    .help(Self.agentHelp)
                }
            } header: {
                Text(L("Действия"))
            }

            Section {
                Button(L("В Корзину…"), role: .destructive) { confirmDelete = key }
            } footer: {
                Text(L("При удалении покажем, какие хосты перестанут подключаться."))
            }
        }
        .formStyle(.grouped)
    }

    /// Хосты ключа — по всем IdentityFile (ядро), как и в инспекторе.
    private func hosts(using key: SSHKey) -> [SSHHost] {
        let aliases = Set((try? model.store.loadDocument().text).map { KeyHosts.hosts($0, key: key.path) } ?? [])
        return model.hosts.filter { aliases.contains($0.alias) }
    }

    private func reload() async {
        loading = true
        keys = await KeyScanner.scan()
        inAgent = await KeyScanner.agentFingerprints()
        loading = false
        if selection == nil { selection = keys.first?.id }
    }

    static let agentHelp = L(
        """
        ssh-agent — системная служба macOS, которая держит ключи расшифрованными в памяти.
        Ключ «в агенте»: ssh использует его без ввода passphrase (она сохраняется в Keychain), и его можно пробросить на сервер через ForwardAgent.
        Минус: если в агенте много ключей, ssh перебирает их все, и сервер может оборвать вход («Too many authentication failures») раньше, чем спросит пароль.
        """)

    private func removeFromAgent(_ key: SSHKey) async {
        do {
            try await KeyInstaller(askpassExecutable: model.askpassExecutable).removeFromAgent(keyPath: key.path)
            inAgent = await KeyScanner.agentFingerprints()
        } catch {
            message = error.localizedDescription
        }
    }

    private func addToAgent(_ key: SSHKey, passphrase: String?) async {
        let installer = KeyInstaller(askpassExecutable: model.askpassExecutable)
        let temp = KeyInstaller.temporaryKeychain
        let account = UUID().uuidString
        defer { try? temp.deletePassword(for: account) }
        do {
            var ref: KeyInstaller.SecretRef?
            if let passphrase {
                try temp.setPassword(passphrase, for: account)
                ref = .init(store: temp, account: account, kind: .passphrase)
            }
            try await installer.addToAgent(keyPath: key.path, passphrase: ref)
            inAgent = await KeyScanner.agentFingerprints()
        } catch {
            message = error.localizedDescription
        }
    }

    private func trash(_ key: SSHKey) {
        do {
            for path in [key.path, key.path + ".pub"] {
                try FileManager.default.trashItem(at: URL(fileURLWithPath: path), resultingItemURL: nil)
            }
            selection = nil
            Task { await reload() }
        } catch {
            message = error.localizedDescription
        }
    }
}

private struct AgentCell: View {
    let inAgent: Bool

    var body: some View {
        Text(inAgent ? L("да") : L("нет"))
            .foregroundStyle(inAgent ? Theme.grn : Theme.tx2)
            .help(KeysView.agentHelp)
    }
}

/// «Сгенерировать…» на экране ключей.
private struct GenerateKeySheet: View {
    @Environment(AppModel.self) private var model
    @Environment(\.dismiss) private var dismiss
    let created: (String) -> Void
    @State private var name = "id_ed25519"
    @State private var comment = "\(NSUserName())@\(KeyComment.machine)"
    @State private var passphrase = ""
    @State private var error: String?
    @State private var working = false

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text(L("Новый ключ ed25519")).font(.system(size: 15, weight: .bold))
            LabeledContent(L("Имя файла")) {
                HStack(spacing: 2) {
                    Text("~/.ssh/").foregroundStyle(Theme.tx2)
                    TextField("", text: $name).textFieldStyle(.roundedBorder).frame(width: 220)
                }
                .font(.system(size: 12.5, design: .monospaced))
            }
            LabeledContent(L("Комментарий")) { TextField("", text: $comment).textFieldStyle(.roundedBorder).frame(width: 260) }
            LabeledContent("Passphrase") {
                SecureField(L("необязательно"), text: $passphrase).textFieldStyle(.roundedBorder).frame(width: 260)
            }
            if let error { Text(error).font(.system(size: 12)).foregroundStyle(Theme.red) }
            HStack {
                Spacer()
                Button(L("Отмена")) { dismiss() }.buttonStyle(.relaya).keyboardShortcut(.cancelAction)
                Button(L("Создать")) { Task { await create() } }
                    .buttonStyle(.relayaPrimary).keyboardShortcut(.defaultAction)
                    .disabled(name.isEmpty || name.contains("/") || working)
            }
        }
        .padding(20)
        .frame(width: 460)
        .background(Theme.bg)
    }

    private func create() async {
        working = true
        defer { working = false }
        let path = SSHPaths.sshDirectory.appending(path: name).path
        let installer = KeyInstaller(askpassExecutable: model.askpassExecutable)
        do {
            try await installer.generate(path: path, comment: comment, passphrase: passphrase)
            if !passphrase.isEmpty {
                let temp = KeyInstaller.temporaryKeychain
                let account = UUID().uuidString
                defer { try? temp.deletePassword(for: account) }
                try temp.setPassword(passphrase, for: account)
                try await installer.addToAgent(keyPath: path, passphrase: .init(store: temp, account: account, kind: .passphrase))
            }
            created(path)
            dismiss()
        } catch {
            self.error = error.localizedDescription
        }
    }
}

/// «Разложить на хосты…»: публичный ключ → authorized_keys выбранных хостов (+ IdentityFile в config).
private struct DeployKeySheet: View {
    @Environment(AppModel.self) private var model
    @Environment(\.dismiss) private var dismiss
    let key: SSHKey
    let done: () -> Void

    enum Result { case running, ok, failed(String) }
    @State private var chosen: Set<String> = []
    @State private var writeConfig = true
    @State private var results: [String: Result] = [:]
    @State private var working = false

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text(L("Разложить %@ на хосты", "\(key.name)")).font(.system(size: 15, weight: .bold))
            Text(L("Ключ добавится в ~/.ssh/authorized_keys на сервере. Для входа используется сохранённый в Keychain пароль или уже настроенный ключ."))
                .font(.system(size: 12)).foregroundStyle(Theme.tx2).fixedSize(horizontal: false, vertical: true)
            List(model.hosts) { h in
                HStack {
                    Toggle(
                        isOn: Binding(
                            get: { chosen.contains(h.alias) },
                            set: { if $0 { chosen.insert(h.alias) } else { chosen.remove(h.alias) } })
                    ) {
                        VStack(alignment: .leading, spacing: 1) {
                            Text(h.alias)
                            Text(h.subtitle).font(.system(size: 11)).foregroundStyle(Theme.tx2)
                        }
                    }
                    .toggleStyle(.checkbox)
                    .disabled(working)
                    Spacer()
                    switch results[h.alias] {
                    case .running?: ProgressView().controlSize(.small)
                    case .ok?: Image(systemName: "checkmark.circle.fill").foregroundStyle(Theme.grn)
                    case .failed(let m)?: Image(systemName: "xmark.circle.fill").foregroundStyle(Theme.red).help(m)
                    case nil: EmptyView()
                    }
                }
            }
            .frame(height: 240)
            Toggle(L("Прописать IdentityFile в ~/.ssh/config (после успешной проверки)"), isOn: $writeConfig)
            failures
            HStack {
                Spacer()
                Button(results.isEmpty ? L("Отмена") : L("Закрыть")) {
                    done(); dismiss()
                }
                .buttonStyle(.relaya).keyboardShortcut(.cancelAction).disabled(working)
                Button(L("Разложить")) { Task { await run() } }
                    .buttonStyle(.relayaPrimary).keyboardShortcut(.defaultAction)
                    .disabled(chosen.isEmpty || working)
            }
        }
        .padding(20)
        .frame(width: 520)
        .background(Theme.bg)
    }

    @ViewBuilder private var failures: some View {
        let failed = results.compactMap { alias, r -> String? in
            if case .failed(let m) = r { return "\(alias): \(m)" } else { return nil }
        }
        if !failed.isEmpty {
            Text(failed.sorted().joined(separator: "\n"))
                .font(.system(size: 11.5)).foregroundStyle(Theme.red).textSelection(.enabled)
        }
    }

    private func run() async {
        working = true
        defer { working = false }
        let needsPassword = model.hosts.contains { chosen.contains($0.alias) && model.keychain.hasPassword(for: $0.keychainAccount) }
        if needsPassword, !(await SecretGate.shared.authorize(L("Разложить ключ на хосты"))) { return }
        let installer = KeyInstaller(askpassExecutable: model.askpassExecutable)
        for host in model.hosts where chosen.contains(host.alias) {
            results[host.alias] = .running
            do {
                let secret: KeyInstaller.SecretRef? =
                    model.keychain.hasPassword(for: host.keychainAccount)
                    ? .init(store: model.keychain, account: host.keychainAccount, kind: .password, alias: host.alias) : nil
                try await installer.install(publicKey: key.publicKey, alias: host.alias, password: secret)
                try await installer.verify(alias: host.alias, keyPath: key.path)
                if writeConfig, host.identityFile.map(SSHPaths.expand) != key.path {
                    var updated = host
                    updated.identityFile = key.displayPath
                    try model.save(updated, originalAlias: host.alias)
                }
                results[host.alias] = .ok
            } catch {
                results[host.alias] = .failed(error.localizedDescription)
            }
        }
    }
}

/// Хосты ключа: какие хосты и git-серверы ходят только с ним (IdentityFile + IdentitiesOnly yes в ~/.ssh/config).
/// Так лечится «Too many authentication failures»: ssh не перебирает все ключи агента.
private struct KeyHostsSheet: View {
    @Environment(AppModel.self) private var model
    @Environment(\.dismiss) private var dismiss
    let key: SSHKey
    @State private var all: [String] = []
    @State private var assignment: KeyHosts.Assignment?
    @State private var listedHosts: [SSHHost] = []
    @State private var selected: Set<String> = []
    @State private var newHost = ""
    @State private var gitAdded: Set<String> = []
    @State private var error: String?

    var body: some View {
        VStack(spacing: 0) {
            Form {
                let isGit: (String) -> Bool = { alias in listedHosts.first { $0.alias == alias }?.isGitService ?? gitAdded.contains(alias) }
                Section {
                    ForEach(all.filter { !isGit($0) }, id: \.self) { alias in row(alias) }
                } header: {
                    Text(L("Серверы"))
                } footer: {
                    Text(
                        L(
                            "Для выбранных в ~/.ssh/config ставится IdentityFile этого ключа и IdentitiesOnly yes — ssh не будет перебирать другие ключи агента. Прежняя конфигурация сохраняется в config.bak."
                        ))
                }
                Section {
                    ForEach(all.filter(isGit), id: \.self) { alias in row(alias) }
                    HStack {
                        TextField(L("Git-сервер"), text: $newHost, prompt: Text("gitlab.com"))
                            .onSubmit(add)
                        Button(L("Добавить"), action: add)
                            .disabled(newHost.trimmingCharacters(in: .whitespaces).isEmpty)
                    }
                } header: {
                    Text(L("Git-серверы"))
                } footer: {
                    Text(
                        L("GitHub, GitLab, свой Gitea или Forgejo: вход как git с этим ключом. Git-серверы не показываются среди хостов и не синхронизируются.")
                    )
                }
                if let error { Text(error).foregroundStyle(.red) }
            }
            .formStyle(.grouped)
            Divider()
            HStack {
                Spacer()
                Button(L("Отмена")) { dismiss() }.keyboardShortcut(.cancelAction)
                Button(L("Сохранить"), action: save).keyboardShortcut(.defaultAction)
                    .disabled(assignment == nil)
            }
            .padding()
        }
        .frame(width: 520, height: 560)
        .onAppear {
            guard assignment == nil else { return }
            do {
                let opened = try KeyHosts.Assignment(store: model.store, key: key.path)
                all = opened.aliases
                selected = opened.selected
                listedHosts = SSHConfigParser.parse(opened.snapshot.text)
                assignment = opened
            } catch {
                self.error = error.localizedDescription
            }
        }
    }

    private func row(_ alias: String) -> some View {
        Toggle(
            isOn: Binding(
                get: { selected.contains(alias) },
                set: { if $0 { selected.insert(alias) } else { selected.remove(alias) } })
        ) {
            VStack(alignment: .leading, spacing: 1) {
                Text(alias)
                if let h = listedHosts.first(where: { $0.alias == alias }) {
                    Text(h.subtitle).font(.caption).foregroundStyle(.secondary)
                }
            }
        }
    }

    private func add() {
        // `git@gitlab.com` → `gitlab.com`: пользователь git ставит ядро для нового блока git-сервера.
        var name = newHost.trimmingCharacters(in: .whitespaces)
        if let at = name.lastIndex(of: "@") { name = String(name[name.index(after: at)...]) }
        guard !name.isEmpty, !name.contains(" ") else { return }
        gitAdded.insert(name)
        if !all.contains(name) { all.append(name) }
        selected.insert(name)
        newHost = ""
    }

    private func save() {
        do {
            guard let assignment else { throw SSHConfigDocument.EditError.stalePreview }
            do {
                try assignment.save(all.filter(selected.contains), to: model.store)
            } catch let warning as SSHConfigStore.CommittedButBackupPublicationFailed {
                model.alertMessage = warning.localizedDescription
            }
            model.reloadHosts()
            dismiss()
        } catch {
            self.error = error.localizedDescription
        }
    }
}
