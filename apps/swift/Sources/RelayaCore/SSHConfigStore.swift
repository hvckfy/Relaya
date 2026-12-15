import Darwin
import Foundation

/// Чтение и безопасная запись `~/.ssh/config`: бэкап, атомарная запись, права 600.
public struct SSHConfigStore: Sendable {
    public var url: URL

    public init(url: URL = SSHConfigParser.defaultConfigURL) {
        self.url = url
    }

    public var backupURL: URL { url.appendingPathExtension("bak") }

    public struct CommittedButBackupPublicationFailed: LocalizedError {
        public let recoveryURL: URL
        public let underlyingError: NSError

        public var errorDescription: String? {
            L("Конфигурация сохранена, но не удалось обновить резервную копию. Предыдущая конфигурация сохранена в закрытом файле: %@", recoveryURL.path)
        }
    }

    enum Snapshot: Sendable, Equatable {
        case missing, file(Data)
    }

    private func snapshot() throws -> Snapshot {
        do {
            return .file(try Data(contentsOf: url))
        } catch let error as CocoaError where error.code == .fileReadNoSuchFile {
            var info = stat()
            if lstat(url.path, &info) == 0 { throw error }
            guard errno == ENOENT else { throw Self.posixError() }
            return .missing
        }
    }

    public func loadDocument() throws -> SSHConfigDocument {
        let current = try snapshot()
        var text = ""
        if case .file(let data) = current {
            guard let decoded = String(data: data, encoding: .utf8) else { throw CocoaError(.fileReadInapplicableStringEncoding) }
            text = decoded
        }
        var document = SSHConfigDocument(text: text)
        document.fileSnapshot = current
        return document
    }

    /// `CommittedButBackupPublicationFailed` означает, что конфигурация уже записана.
    public func save(_ preview: SSHConfigDocument, replacing snapshot: SSHConfigDocument) throws {
        try commit(preview, expected: snapshot.fileSnapshot ?? .file(Data(snapshot.text.utf8)), backup: true)
    }

    /// Подготовить файлы с правами 600, атомарно заменить конфиг и только затем обновить config.bak.
    /// Если публикация бэкапа не удалась, `CommittedButBackupPublicationFailed` указывает на сохранённую закрытую копию.
    /// Фоновые правки одних метаданных (`backup: false`) не затирают копию, сделанную перед правкой пользователя.
    public func save(_ document: SSHConfigDocument, backup: Bool = true) throws {
        try commit(document, expected: document.fileSnapshot, backup: backup)
    }

    func commit(_ document: SSHConfigDocument, expected: Snapshot?, backup: Bool, beforeFinalCheck: () throws -> Void = {}) throws {
        let dir = url.deletingLastPathComponent()
        if !FileManager.default.fileExists(atPath: dir.path) {
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        }
        let candidate = try stage(Data(document.text.utf8), in: dir)
        defer { try? FileManager.default.removeItem(at: candidate) }
        // macOS sync commits lock the same directory. External editors can still race the final rename.
        let lock = open(dir.path, O_RDONLY | O_DIRECTORY | O_EXLOCK | O_CLOEXEC)
        guard lock >= 0 else { throw Self.posixError() }
        defer { close(lock) }
        let current = try snapshot()
        if let expected, current != expected { throw SSHConfigDocument.EditError.stalePreview }
        let stagedBackup: URL?
        if backup, case .file(let bytes) = current {
            stagedBackup = try stage(bytes, in: dir)
        } else {
            stagedBackup = nil
        }
        do {
            try beforeFinalCheck()
            guard try snapshot() == current else { throw SSHConfigDocument.EditError.stalePreview }
            guard rename(candidate.path, url.path) == 0 else { throw Self.posixError() }
        } catch {
            if let stagedBackup { try? FileManager.default.removeItem(at: stagedBackup) }
            throw error
        }
        if let stagedBackup, rename(stagedBackup.path, backupURL.path) != 0 {
            throw CommittedButBackupPublicationFailed(recoveryURL: stagedBackup, underlyingError: Self.posixError())
        }
    }

    private func stage(_ bytes: Data, in dir: URL) throws -> URL {
        let tmp = dir.appending(path: ".config.relaya-\(UUID().uuidString)")
        let fd = open(tmp.path, O_WRONLY | O_CREAT | O_EXCL | O_CLOEXEC, 0o600)
        guard fd >= 0 else { throw Self.posixError() }
        let file = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        do {
            try file.write(contentsOf: bytes)
            try file.close()
            return tmp
        } catch {
            try? FileManager.default.removeItem(at: tmp)
            throw error
        }
    }

    private static func posixError() -> NSError {
        NSError(domain: NSPOSIXErrorDomain, code: Int(errno))
    }
}
