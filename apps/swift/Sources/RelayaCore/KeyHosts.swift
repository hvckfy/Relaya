import Foundation
import RelayaRust

/// Какие хосты ходят с ключом (IdentityFile + IdentitiesOnly yes) — логика в ядре, общая с Windows.
public enum KeyHosts {
    public struct Assignment {
        public let snapshot: SSHConfigDocument
        private let key: String

        public init(store: SSHConfigStore, key: String) throws {
            snapshot = try store.loadDocument()
            self.key = key
        }

        public var aliases: [String] { KeyHosts.allAliases(snapshot.text) }
        public var selected: Set<String> { Set(KeyHosts.hosts(snapshot.text, key: key)) }

        public func save(_ selection: [String], to store: SSHConfigStore) throws {
            let text: String
            do {
                text = try configBindKeyChecked(text: snapshot.text, key: KeyHosts.identityPath(key), hosts: selection)
            } catch CoreError.Io(let reason) {
                throw SSHConfigDocument.EditError.manualEdit(reason)
            } catch CoreError.AliasTaken(let reason) {
                throw SSHConfigDocument.EditError.manualEdit(reason)
            }
            if text.utf8.elementsEqual(snapshot.text.utf8) {
                guard try store.loadDocument().fileSnapshot == snapshot.fileSnapshot else { throw SSHConfigDocument.EditError.stalePreview }
                return
            }
            try store.save(SSHConfigDocument(text: text), replacing: snapshot)
        }
    }

    /// Путь для IdentityFile: внутри ~/.ssh — `~/.ssh/имя`, иначе как есть.
    public static func identityPath(_ absolute: String) -> String {
        let ssh = FileManager.default.homeDirectoryForCurrentUser.appending(path: ".ssh").path + "/"
        return absolute.hasPrefix(ssh) ? "~/.ssh/" + absolute.dropFirst(ssh.count) : absolute
    }

    /// Все хосты конфига, включая git-серверы и общие блоки.
    public static func allAliases(_ text: String) -> [String] { configAllAliases(text: text) }

    public static func hosts(_ text: String, key: String) -> [String] { configKeyHosts(text: text, key: key) }
}
