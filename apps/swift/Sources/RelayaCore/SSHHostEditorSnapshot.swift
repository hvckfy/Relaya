import Foundation

public struct SSHHostEditorSnapshot: Sendable {
    public let host: SSHHost
    public let block: SSHConfigDocument.Block
    public let route: SSHBlockRoute
    public let credentialAccount: String
    public let sharesCredentialAccount: Bool

    public init(document: SSHConfigDocument, alias: String) throws {
        let hosts = SSHConfigParser.parse(document.text)
        let matches = hosts.filter { $0.alias.caseInsensitiveCompare(alias) == .orderedSame }
        guard !matches.isEmpty else { throw SSHConfigDocument.EditError.notFound(alias) }
        guard matches.count == 1, let host = matches.first, let block = document.block(for: host.alias) else {
            throw SSHConfigDocument.EditError.stalePreview
        }
        let account = host.keychainAccount
        self.host = host
        self.block = block
        route = document.route(for: host.alias)
        credentialAccount = account
        sharesCredentialAccount = hosts.contains { $0.alias != host.alias && $0.keychainAccount == account }
    }

    public var portText: String { host.port.map(String.init) ?? "22" }
    public var keepAliveText: String { host.serverAliveInterval.map(String.init) ?? "" }
}
