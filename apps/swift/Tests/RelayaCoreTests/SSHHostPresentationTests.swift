import Foundation
import Testing

@testable import RelayaCore

struct SSHHostPresentationTests {
    let layered = """
        # relaya: group=homelab-local
        Host lab-box
            HostName 192.0.2.10
            User admin

        Host lab-box 192.0.2.10
            KexAlgorithms ^mlkem768x25519-sha256

        Host 192.0.2.20
            User direct

        """

    @Test func hideAndRestoreOneCardWithoutChangingConfigOrOtherAddresses() throws {
        let suite = UUID().uuidString
        let prefs = try #require(UserDefaults(suiteName: suite))
        defer { prefs.removePersistentDomain(forName: suite) }
        let parsed = SSHConfigParser.parse(layered)
        #expect(parsed.map(\.alias) == ["lab-box", "lab-box", "192.0.2.10", "192.0.2.20"])
        func cards() throws -> [SSHHost] {
            let reopened = try #require(UserDefaults(suiteName: suite))
            return SSHHostPresentation.cards(parsed, hiding: SSHHostPresentation.hidden(in: reopened))
        }
        let initial = try cards()
        #expect(initial.map(\.alias) == ["lab-box", "192.0.2.10", "192.0.2.20"])
        #expect(initial[0].hostName == "192.0.2.10" && initial[0].user == "admin" && initial[0].group == "homelab-local")
        #expect(SSHHostPresentation.cards([parsed[1], parsed[0]], hiding: []).first == initial[0])
        SSHHostPresentation.saveHidden(["192.0.2.10"], in: prefs)
        #expect(try cards().map(\.alias) == ["lab-box", "192.0.2.20"])
        SSHHostPresentation.saveHidden([], in: prefs)
        #expect(try cards() == initial)
        #expect(SSHConfigParser.parse(layered) == parsed)
    }

    @Test func ambiguousHostActionsDoNotChooseABlock() throws {
        var doc = SSHConfigDocument(text: layered)
        let first = try #require(SSHConfigParser.parse(layered).first)
        #expect(throws: SSHConfigDocument.EditError.ambiguousAlias) { try doc.remove(alias: first.alias) }
        #expect(throws: SSHConfigDocument.EditError.ambiguousAlias) { try doc.setMeta(of: first) }
        let ip = try #require(SSHConfigParser.parse(layered).first { $0.alias == "192.0.2.10" })
        #expect(throws: SSHConfigDocument.EditError.ambiguousAlias) { try doc.setMeta(of: ip) }
        #expect(doc.text == layered)
    }

    @Test func actionsNeverUseTheDisplayRowsCredentialAccountOrKeyOptions() throws {
        let text = "Host box\n    User first\nHost \"box\" 'peer'\n    HostName 192.0.2.10\n    User second\n    IdentityFile fixture-key\n"
        let raw = SSHConfigParser.parse(text)
        let card = try #require(SSHHostPresentation.cards(raw, hiding: []).first)
        let action = try #require(SSHHostPresentation.actionHost(card.alias, in: raw))
        #expect(action == raw[0] && card == raw[1])
        #expect(action.keychainAccount == "first@box:22" && action.keychainAccount != card.keychainAccount)
        #expect(KeyInstaller.keyOptions(for: action).isEmpty)
        #expect(KeyInstaller.keyOptions(for: card) == ["-o", "IdentitiesOnly=yes"])
        let config = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: config) }
        try Data(text.utf8).write(to: config)
        let output = try effective("box", in: config)
        #expect(output.contains("user first\n") && output.contains("hostname 192.0.2.10\n"))
        try Data(text.replacingOccurrences(of: "\"box\" 'peer'", with: "box peer").utf8).write(to: config)
        #expect(try effective("box", in: config) == output)
    }

    private func effective(_ alias: String, in config: URL) throws -> String {
        let ssh = Process()
        ssh.executableURL = URL(fileURLWithPath: "/usr/bin/ssh")
        ssh.arguments = ["-G", "-F", config.path, alias]
        let out = Pipe()
        ssh.standardOutput = out
        try ssh.run()
        let data = out.fileHandleForReading.readDataToEndOfFile()
        ssh.waitUntilExit()
        try #require(ssh.terminationStatus == 0)
        return String(decoding: data, as: UTF8.self)
    }

    @Test func presentationLeavesSystemSSHConfigurationUntouched() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: dir) }
        let config = dir.appendingPathComponent("config")
        try Data(layered.utf8).write(to: config)
        let before = try effective("lab-box", in: config)
        let direct = try effective("192.0.2.10", in: config)
        let doc = try SSHConfigStore(url: config).loadDocument()
        _ = SSHHostPresentation.cards(SSHConfigParser.parse(doc.text), hiding: ["192.0.2.10"])
        #expect(try effective("lab-box", in: config) == before && before.contains("hostname 192.0.2.10\n") && before.contains("user admin\n"))
        #expect(try effective("192.0.2.10", in: config) == direct)
        #expect(try Data(contentsOf: config) == Data(layered.utf8))
    }
}
