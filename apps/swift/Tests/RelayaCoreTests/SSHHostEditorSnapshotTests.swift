import Testing

@testable import RelayaCore

@Suite struct SSHHostEditorSnapshotTests {
    @Test func staleCardContributesOnlyTheAlias() throws {
        let cached = """
            # relaya: group=old tags=retired color=orange os=ubuntu
            Host unit
                HostName old.example
                User old-user
                Port 2200
                IdentityFile old-key
                ProxyJump old-relay
                ForwardAgent yes
                Compression no
                ServerAliveInterval 90
            """
        let stale = try #require(SSHConfigParser.parse(cached).first)
        let document = SSHConfigDocument(
            text: """
                # relaya: group=active tags=prod,db color=blue os=debian tmux=on
                Host Unit
                    HostName fresh.example
                    User fresh-user
                    Port 22
                    IdentityFile fresh-key
                    IdentityFile backup-key
                    ProxyJump fresh-relay
                    ForwardAgent no
                    Compression yes
                    ServerAliveInterval 30
                    IdentitiesOnly yes
                Host peer
                    HostName fresh.example
                    User fresh-user
                """)

        let snapshot = try SSHHostEditorSnapshot(document: document, alias: stale.alias)
        #expect(snapshot.host.alias == "Unit")
        #expect(snapshot.host.hostName == "fresh.example")
        #expect(snapshot.host.user == "fresh-user")
        #expect(snapshot.host.port == 22)
        #expect(snapshot.portText == "22")
        #expect(snapshot.host.identityFile == "fresh-key")
        #expect(snapshot.host.identityFiles == ["fresh-key", "backup-key"])
        #expect(snapshot.host.proxyJump == "fresh-relay")
        #expect(snapshot.route == .jump("fresh-relay"))
        #expect(snapshot.host.forwardAgent == false)
        #expect(snapshot.host.forwardAgentValue == "no")
        #expect(snapshot.host.compression == true)
        #expect(snapshot.host.compressionValue == "yes")
        #expect(snapshot.keepAliveText == "30")
        #expect(snapshot.host.group == "active")
        #expect(snapshot.host.tags == ["prod", "db"])
        #expect(snapshot.host.color == "blue")
        #expect(snapshot.host.os == .debian)
        #expect(snapshot.host.tmux)
        #expect(snapshot.credentialAccount == "fresh-user@fresh.example:22")
        #expect(snapshot.credentialAccount != stale.keychainAccount)
        #expect(snapshot.sharesCredentialAccount)

        let noChanges = try document.updated(host: snapshot.host, originalAlias: snapshot.host.alias, route: nil)
        #expect(noChanges.text == document.text)

        let route = SSHBlockRoute.command("ssh -W %h:%p fresh-relay")
        let preview = try document.updated(host: snapshot.host, originalAlias: snapshot.host.alias, route: route)
        let diff = LineDiff.diff(document.currentLines(for: snapshot.host.alias), preview.currentLines(for: snapshot.host.alias))
        #expect(diff.filter { $0.kind == .removed }.map(\.text) == ["    ProxyJump fresh-relay"])
        #expect(diff.filter { $0.kind == .added }.map(\.text) == ["    ProxyCommand ssh -W %h:%p fresh-relay"])
        #expect(preview.currentLines(for: "peer") == document.currentLines(for: "peer"))
    }

    @Test func missingOrAmbiguousAliasDoesNotProduceABaseline() {
        let missing = SSHConfigDocument(text: "Host other\n    User someone\n")
        #expect(throws: SSHConfigDocument.EditError.notFound("unit")) {
            try SSHHostEditorSnapshot(document: missing, alias: "unit")
        }

        for alias in ["unit", "Unit"] {
            let duplicate = SSHConfigDocument(text: "Host unit\n    User first\nHost \(alias)\n    User second\n")
            #expect(throws: SSHConfigDocument.EditError.stalePreview) {
                try SSHHostEditorSnapshot(document: duplicate, alias: "unit")
            }
        }
    }
}
