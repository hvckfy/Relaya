import Foundation
import Testing

@testable import RelayaCore

@Suite struct SSHConfigDocumentTests {
    static let sample = """
        # мои хосты
        Host *
            ServerAliveInterval 60

        # relaya: group=prod env=prod
        Host db-main
            HostName db.internal
            User postgres
            LocalForward 5432 localhost:5432

        Host a b
            User shared
        """

    @Test func addsHostAtEnd() throws {
        var doc = SSHConfigDocument(text: "Host x\n    User u\n")
        try doc.upsert(
            SSHHost(alias: "new", hostName: "1.2.3.4", user: "root", group: "dev", tags: ["dev"]),
            originalAlias: nil)
        #expect(
            doc.text == """
                Host x
                    User u

                # relaya: group=dev tags=dev
                Host new
                    HostName 1.2.3.4
                    User root

                """)
    }

    @Test func addsToEmptyFile() throws {
        var doc = SSHConfigDocument(text: "")
        try doc.upsert(SSHHost(alias: "h", hostName: "h.example"), originalAlias: nil)
        #expect(doc.text == "Host h\n    HostName h.example\n")
    }

    @Test func danglingLinkIsNeverAnAbsentConfigAtLoadOrCommit() throws {
        let fm = FileManager.default
        let dir = fm.temporaryDirectory.appending(path: UUID().uuidString)
        try fm.createDirectory(at: dir, withIntermediateDirectories: false)
        defer { try? fm.removeItem(at: dir) }
        let store = SSHConfigStore(url: dir.appending(path: "config"))
        let missing = try store.loadDocument()
        try fm.createSymbolicLink(atPath: store.url.path, withDestinationPath: "absent-target")
        for backup in [nil, Data("previous".utf8)] {
            if let backup { try backup.write(to: store.backupURL) }
            #expect(throws: (any Error).self) { try store.loadDocument() }
            #expect(throws: (any Error).self) { try store.save(SSHConfigDocument(text: "Host new\n"), replacing: missing) }
            #expect(try fm.destinationOfSymbolicLink(atPath: store.url.path) == "absent-target")
            #expect((try? Data(contentsOf: store.backupURL)) == backup)
            #expect(!fm.fileExists(atPath: dir.appending(path: "absent-target").path))
        }
    }

    @Test func quotedAliasCannotPublishAnEquivalentBlock() throws {
        let fm = FileManager.default
        let dir = fm.temporaryDirectory.appending(path: UUID().uuidString)
        try fm.createDirectory(at: dir, withIntermediateDirectories: false)
        defer { try? fm.removeItem(at: dir) }
        let store = SSHConfigStore(url: dir.appending(path: "config"))
        let original = Data("Host box\n    User first\n".utf8), backup = Data([0, 255])
        try original.write(to: store.url)
        try backup.write(to: store.backupURL)
        let snapshot = try store.loadDocument()
        func save(_ alias: String) throws {
            let updated = try snapshot.updated(host: SSHHost(alias: alias), originalAlias: nil, route: nil)
            try store.save(updated, replacing: snapshot)
        }
        #expect(throws: (any Error).self) { try save("\"box\"") }
        #expect(try Data(contentsOf: store.url) == original)
        #expect(try Data(contentsOf: store.backupURL) == backup)
        try save("db-2.lab")
        #expect(try store.loadDocument().block(for: "db-2.lab") != nil)
        #expect(try Data(contentsOf: store.backupURL) == original)
    }

    @Test func trustedConnectorCommandRoundTripsWithoutChangingKeyPolicy() throws {
        let command = "ssh -T -o BatchMode=yes -o StrictHostKeyChecking=yes -o ForwardAgent=no timeweb-moscow docker exec -i tailscale-connector nc -w 8 %h %p"
        let base = "Host openwrt-chebi\n    HostName 100.64.0.2\n    User root\n    IdentityFile ~/.ssh/id_ed25519_openwrt-chebi\n    IdentitiesOnly yes\n"
        let doc = SSHConfigDocument(text: base)
        let host = try #require(SSHConfigParser.parse(base).first)
        let updated = try doc.updated(host: host, originalAlias: host.alias, route: .command(command))
        #expect(updated.text == base + "    ProxyCommand \(command)\n")
        #expect(SSHConfigDocument(text: updated.text).route(for: host.alias) == .command(command))
    }

    @Test func savesApprovedCommandAndRejectsChangedSnapshot() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: directory) }
        let url = directory.appendingPathComponent("config")
        let store = SSHConfigStore(url: url)
        let initial =
            "Host unit\n  IdentityFile test-key\n  IdentitiesOnly yes\n  ProxyUseFdpass=no # user setting\n  ProxyJump relay\nHost unrelated\n  Include local.conf"
        try Data(initial.utf8).write(to: url)
        let snapshot = try store.loadDocument()
        let host = try #require(SSHConfigParser.parse(initial).first)
        let route = SSHBlockRoute.command("ssh -T relay nc '%h' %p # trusted")
        let preview = try snapshot.updated(host: host, originalAlias: host.alias, route: route)
        #expect(preview.text == initial.replacingOccurrences(of: "  ProxyJump relay", with: "    ProxyCommand ssh -T relay nc '%h' %p # trusted"))
        for external in [initial + "\n", initial.replacingOccurrences(of: "local.conf", with: "external.conf")] {
            try Data(external.utf8).write(to: url)
            #expect(throws: SSHConfigDocument.EditError.stalePreview) { try store.save(preview, replacing: snapshot) }
            #expect(try store.loadDocument().text == external)
            #expect(!FileManager.default.fileExists(atPath: store.backupURL.path))
        }
        try Data(initial.utf8).write(to: url)
        try store.save(preview, replacing: snapshot)
        let reopened = try store.loadDocument()
        #expect(reopened.route(for: host.alias) == route)
        #expect(reopened.text == preview.text)
    }

    @Test func routeCannotInsertDirectivesOrOverrideAnInclude() throws {
        let host = SSHHost(alias: "unit")
        let empty = SSHConfigDocument(text: "")
        for value in ["   ", "a\rb", "a\nb", "a\0b"] {
            #expect(throws: SSHConfigDocument.EditError.invalidRoute) {
                try empty.updated(host: host, originalAlias: nil, route: .command(value))
            }
        }
        let included = SSHConfigDocument(text: "Include routes.conf\n")
        #expect(throws: SSHConfigDocument.EditError.manualEdit("none отключает прокси. Выберите прямое подключение.")) {
            try empty.updated(host: host, originalAlias: nil, route: .command("  NoNe "))
        }
        let inheritedFd = SSHConfigDocument(text: "Host *\n ProxyUseFdpass yes\n")
        #expect(
            throws: SSHConfigDocument.EditError.manualEdit("Нельзя подтвердить потоковый режим. Проверьте маршрут и ProxyUseFdpass вручную в ~/.ssh/config.")
        ) {
            try inheritedFd.updated(host: host, originalAlias: nil, route: .command("relay %h %p"))
        }
        #expect(throws: SSHConfigDocument.EditError.manualRoute) {
            try included.updated(host: host, originalAlias: nil, route: .command("relay %h %p"))
        }
        let duplicate = SSHConfigDocument(text: "Host unit\n  User first\nHost Unit\n  User other\n")
        #expect(throws: SSHConfigDocument.EditError.manualRoute) {
            try duplicate.updated(host: host, originalAlias: "unit", route: nil)
        }
    }

    @Test func overlappingExternalWritePreservesConfigAndPreviousBackup() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = SSHConfigStore(url: dir.appendingPathComponent("config"))
        try Data("Host original\n".utf8).write(to: store.url)
        let backup = Data("Host previous-backup\n".utf8)
        try backup.write(to: store.backupURL)
        let original = try store.loadDocument()
        let external = Data("Host external\n".utf8)
        #expect(throws: SSHConfigDocument.EditError.stalePreview) {
            try store.commit(SSHConfigDocument(text: "Host candidate\n"), expected: original.fileSnapshot, backup: true) {
                let fd = open(dir.path, O_RDONLY | O_DIRECTORY | O_EXLOCK | O_NONBLOCK)
                let lockError = errno
                if fd >= 0 { close(fd) }
                #expect(fd == -1 && lockError == EWOULDBLOCK)
                try external.write(to: store.url, options: .atomic)
            }
        }
        #expect(try Data(contentsOf: store.url) == external)
        #expect(try Data(contentsOf: store.backupURL) == backup)
        #expect(try FileManager.default.contentsOfDirectory(atPath: dir.path).sorted() == ["config", "config.bak"])
    }

    @Test func failedConfigRenamePreservesConfigAndPreviousBackup() throws {
        let fm = FileManager.default
        let dir = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try fm.createDirectory(at: dir, withIntermediateDirectories: false)
        defer { try? fm.removeItem(at: dir) }
        let store = SSHConfigStore(url: dir.appendingPathComponent("config"))
        let original = Data("Host original\n".utf8)
        let backup = Data("Host previous-backup\n".utf8)
        let candidate = SSHConfigDocument(text: "Host candidate\n")
        try original.write(to: store.url)
        try backup.write(to: store.backupURL)

        do {
            try store.commit(candidate, expected: .file(original), backup: true) {
                let staged = try fm.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil)
                    .filter { $0.lastPathComponent.hasPrefix(".config.relaya-") }
                let stagedCandidate = try staged.first { try Data(contentsOf: $0) == Data(candidate.text.utf8) }
                try fm.removeItem(at: #require(stagedCandidate))
            }
            Issue.record("Expected the config rename to fail")
        } catch {
            #expect(!(error is SSHConfigStore.CommittedButBackupPublicationFailed))
            let failure = error as NSError
            #expect(failure.domain == NSPOSIXErrorDomain)
            #expect(failure.code == Int(ENOENT))
        }
        #expect(try Data(contentsOf: store.url) == original)
        #expect(try Data(contentsOf: store.backupURL) == backup)
        #expect(try fm.contentsOfDirectory(atPath: dir.path).sorted() == ["config", "config.bak"])
    }

    @Test func failedBackupPublicationReportsCommittedConfigAndRetainsPrivateCopy() throws {
        let fm = FileManager.default
        let dir = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try fm.createDirectory(at: dir, withIntermediateDirectories: false)
        defer { try? fm.removeItem(at: dir) }
        let store = SSHConfigStore(url: dir.appendingPathComponent("config"))
        let original = Data("Host original\n".utf8)
        let candidate = SSHConfigDocument(text: "Host candidate\n")
        try original.write(to: store.url)
        try fm.setAttributes([.posixPermissions: 0o644], ofItemAtPath: store.url.path)
        try fm.createDirectory(at: store.backupURL, withIntermediateDirectories: false)
        let obstruction = store.backupURL.appendingPathComponent("keep")
        let marker = Data("existing backup destination".utf8)
        try marker.write(to: obstruction)

        do {
            try store.save(candidate, replacing: store.loadDocument())
            Issue.record("Expected backup publication to fail after the config was saved")
        } catch let failure as SSHConfigStore.CommittedButBackupPublicationFailed {
            #expect(failure.underlyingError.domain == NSPOSIXErrorDomain)
            #expect(failure.localizedDescription.contains(failure.recoveryURL.path))
            #expect(try Data(contentsOf: failure.recoveryURL) == original)
            let recoveryMode = try fm.attributesOfItem(atPath: failure.recoveryURL.path)[.posixPermissions] as? Int
            #expect(recoveryMode == 0o600)
            #expect(
                try fm.contentsOfDirectory(atPath: dir.path).sorted()
                    == [failure.recoveryURL.lastPathComponent, "config", "config.bak"].sorted())
        }
        #expect(try Data(contentsOf: store.url) == Data(candidate.text.utf8))
        #expect(try Data(contentsOf: obstruction) == marker)
        let configMode = try fm.attributesOfItem(atPath: store.url.path)[.posixPermissions] as? Int
        #expect(configMode == 0o600)
    }

    @Test func secondStoreSaveInvalidatesEditorAndBackgroundSnapshots() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let store = SSHConfigStore(url: root.appending(path: "config"))
        try store.save(SSHConfigDocument(text: "Host mine\n"))
        let snapshot = try store.loadDocument()
        var metadata = snapshot
        try metadata.setMeta(of: SSHHost(alias: "mine", group: "local"))
        let other = SSHConfigStore(url: store.url)
        try other.save(SSHConfigDocument(text: "Host incoming\n"), replacing: other.loadDocument())
        #expect(throws: SSHConfigDocument.EditError.stalePreview) { try store.save(metadata, backup: false) }
        #expect(throws: SSHConfigDocument.EditError.stalePreview) { try store.save(metadata, replacing: snapshot) }
        #expect(try store.loadDocument().text.contains("Host incoming"))
        #expect(try String(contentsOf: store.backupURL, encoding: .utf8) == snapshot.text)
    }

    @Test func editKeepsUnknownDirectivesAndRestOfFile() throws {
        var doc = SSHConfigDocument(text: Self.sample)
        var host = try #require(SSHConfigParser.parse(Self.sample).first { $0.alias == "db-main" })
        host.alias = "db-primary"
        host.port = 2222
        try doc.upsert(host, originalAlias: "db-main")

        #expect(doc.text.contains("# мои хосты\nHost *\n    ServerAliveInterval 60\n"))
        #expect(
            doc.text.contains(
                """
                # relaya: group=prod tags=prod
                Host db-primary
                    HostName db.internal
                    User postgres
                    Port 2222
                    LocalForward 5432 localhost:5432

                Host a b
                """))
        #expect(!doc.text.contains("db-main"))
    }

    @Test func roundTripsThroughParser() throws {
        var doc = SSHConfigDocument(text: "")
        let host = SSHHost(
            alias: "h", hostName: "x", user: "u", port: 2200, identityFile: "~/.ssh/k",
            proxyJump: "bastion", forwardAgent: true, serverAliveInterval: 30,
            compression: true, group: "g", tags: ["staging", "web"], color: "orange")
        try doc.upsert(host, originalAlias: nil)
        // Разбор дополнительно отдаёт значения как в конфиге (C1): все IdentityFile и явные yes/no.
        var parsed = host
        parsed.identityFiles = ["~/.ssh/k"]
        parsed.forwardAgentValue = "yes"
        parsed.compressionValue = "yes"
        #expect(SSHConfigParser.parse(doc.text) == [parsed])
    }

    @Test func groupWithSpacesRoundTrips() throws {
        var doc = SSHConfigDocument(text: "")
        let host = SSHHost(alias: "nas", hostName: "192.168.1.10", group: "мои сервера", tags: ["дом", "nas box"])
        try doc.upsert(host, originalAlias: nil)
        #expect(doc.text.hasPrefix("# relaya: group=\"мои сервера\" tags=\"дом,nas box\"\n"))
        #expect(SSHConfigParser.parse(doc.text) == [host])
    }

    @Test func movingToGroupChangesOnlyMeta() throws {
        var doc = SSHConfigDocument(text: Self.sample)
        var host = try #require(SSHConfigParser.parse(Self.sample).first { $0.alias == "db-main" })
        host.group = "работа"
        try doc.upsert(host, originalAlias: "db-main")
        let diff = LineDiff.diff(SSHConfigDocument(text: Self.sample).lines, doc.lines)
        #expect(diff.filter { $0.kind == .added }.map(\.text) == ["# relaya: group=работа tags=prod"])
        #expect(diff.filter { $0.kind == .removed }.map(\.text) == ["# relaya: group=prod env=prod"])
    }

    @Test func rejectsDuplicateAlias() {
        var doc = SSHConfigDocument(text: Self.sample)
        #expect(throws: SSHConfigDocument.EditError.aliasTaken("db-main")) {
            try doc.upsert(SSHHost(alias: "db-main"), originalAlias: nil)
        }
    }

    @Test func refusesSharedBlock() {
        var doc = SSHConfigDocument(text: Self.sample)
        #expect(throws: SSHConfigDocument.EditError.sharedBlock("a")) {
            try doc.upsert(SSHHost(alias: "a"), originalAlias: "a")
        }
    }

    @Test func removesBlockWithMeta() throws {
        var doc = SSHConfigDocument(text: Self.sample)
        try doc.remove(alias: "db-main")
        #expect(!doc.text.contains("db-main"))
        #expect(!doc.text.contains("relaya:"))
        #expect(doc.text.contains("ServerAliveInterval 60\n\nHost a b"))
    }

    @Test func diffMarksChanges() {
        let d = LineDiff.diff(["a", "b", "c"], ["a", "x", "c", "d"])
        #expect(
            d.map(\.kind) == [.same, .added, .removed, .same, .added]
                || d.map(\.kind) == [.same, .removed, .added, .same, .added])
    }
}
