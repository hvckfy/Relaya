import Foundation
import RelayaRust

public enum SSHBlockRoute: Equatable, Sendable {
    case inherit, direct, jump(String), command(String), unavailable

    fileprivate var rust: BlockRoute {
        switch self {
        case .inherit: .inherit
        case .direct: .direct
        case .jump(let value): .jump(destination: value)
        case .command(let value): .command(command: value)
        case .unavailable: .unavailable
        }
    }
}

/// Построчная модель `~/.ssh/config` для правок. Логика — в Rust-ядре (`core/src/ssh_config.rs`).
///
/// Меняет только блок нужного хоста: остальной файл, комментарии и незнакомые
/// директивы внутри блока сохраняются как есть.
public struct SSHConfigDocument: Sendable {
    public private(set) var text: String
    var fileSnapshot: SSHConfigStore.Snapshot?

    public init(text: String) {
        self.text = text
    }

    public var lines: [String] { configLines(text: text) }

    public func route(for alias: String) -> SSHBlockRoute {
        switch configBlockRoute(text: text, alias: alias) {
        case .inherit: .inherit
        case .direct: .direct
        case .command(let value): .command(value)
        case .jump(let value): .jump(value)
        case .unavailable: .unavailable
        }
    }

    public func updated(host: SSHHost, originalAlias: String?, route: SSHBlockRoute?) throws -> Self {
        var result = self
        let parsed = SSHConfigParser.parse(text)
        let old: SSHHost?
        if let originalAlias {
            let matches = parsed.filter { $0.alias.caseInsensitiveCompare(originalAlias) == .orderedSame }
            guard matches.count == 1, let match = matches.first else { throw EditError.manualRoute }
            guard block(for: originalAlias)?.isShared == false else { throw EditError.sharedBlock(originalAlias) }
            old = match
        } else {
            old = nil
        }
        var candidate = host
        candidate.proxyJump = old?.proxyJump
        if candidate != old {
            try result.upsert(candidate, originalAlias: originalAlias)
            if originalAlias != nil, text.utf8.last != 10, result.text.utf8.last == 10 {
                result.text = String(decoding: result.text.utf8.dropLast(), as: UTF8.self)
            }
        }
        if let route {
            if let originalAlias, self.route(for: originalAlias) == .unavailable { throw EditError.manualRoute }
            guard result.route(for: candidate.alias) != .unavailable, route != .unavailable else { throw EditError.manualRoute }
            switch route {
            case .jump(let s), .command(let s):
                guard !s.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
                    !s.utf8.contains(where: { $0 == 0 || $0 == 10 || $0 == 13 })
                else { throw EditError.invalidRoute }
            default: break
            }
            do {
                result.text = try configSetBlockRoute(text: result.text, alias: candidate.alias, route: route.rust)
            } catch CoreError.Io(let reason) {
                throw EditError.manualEdit(reason)
            }
        }
        return result
    }

    /// Где лежит блок хоста.
    public struct Block: Sendable, Equatable {
        /// Строки блока, включая комментарий `# relaya:` над ним.
        public var range: Range<Int>
        /// Индекс строки `Host`.
        public var hostLine: Int
        /// Блок объявлен вместе с другими алиасами (`Host a b`) — правка разорвала бы его.
        public var isShared: Bool
    }

    public func block(for alias: String) -> Block? {
        configBlock(text: text, alias: alias).map {
            Block(range: Int($0.start)..<Int($0.end), hostLine: Int($0.hostLine), isShared: $0.isShared)
        }
    }

    private func requireUniqueBlock(_ alias: String) throws {
        guard let block = block(for: alias) else { throw EditError.notFound(alias) }
        let names = Set(SSHConfigParser.parse(lines[block.range].joined(separator: "\n")).map { $0.alias.lowercased() })
        let matches = SSHConfigParser.parse(text).filter { names.contains($0.alias.lowercased()) }
        guard matches.count == names.count else { throw EditError.ambiguousAlias }
    }

    /// Сменить только метаданные Relaya (`# relaya:` — группа, метки, цвет, ОС, tmux), не перерисовывая директивы блока.
    /// Подходит и для общих блоков `Host a b`.
    public mutating func setMeta(of host: SSHHost) throws {
        try requireUniqueBlock(host.alias)
        text = try configSetMeta(
            text: text, alias: host.alias, group: host.group, tags: host.tags, color: host.color,
            os: host.os?.rust, tmux: host.tmux)
    }

    /// Строки, которые сейчас занимает хост (для превью).
    public func currentLines(for alias: String) -> [String] { configCurrentLines(text: text, alias: alias) }

    /// Строки блока после сохранения `host`. Незнакомые директивы из старого блока сохраняются.
    public func renderedLines(for host: SSHHost, replacing originalAlias: String?) -> [String] {
        configRenderedLines(text: text, host: host.rust, originalAlias: originalAlias)
    }

    public enum EditError: Error, Equatable, LocalizedError {
        case aliasTaken(String)
        case sharedBlock(String)
        case notFound(String)
        case manualRoute
        case manualEdit(String)
        case invalidRoute
        case stalePreview
        case ambiguousAlias

        public var errorDescription: String? {
            switch self {
            case .aliasTaken(let a): L("Хост «%@» уже есть в ~/.ssh/config", "\(a)")
            case .sharedBlock(let a): L("«%@» объявлен вместе с другими алиасами — отредактируйте ~/.ssh/config вручную", "\(a)")
            case .notFound(let a): L("Хост «%@» не найден в ~/.ssh/config", "\(a)")
            case .manualRoute: L("Измените маршрут вручную в ~/.ssh/config.")
            case .manualEdit(let reason): L(reason)
            case .invalidRoute: L("Укажите маршрут одной непустой строкой.")
            case .stalePreview: L("Конфигурация изменилась. Откройте редактор заново и проверьте изменения.")
            case .ambiguousAlias: L("Алиас объявлен несколько раз. Измените ~/.ssh/config вручную.")
            }
        }
    }

    /// Добавляет хост (`originalAlias == nil`) или заменяет блок существующего.
    public mutating func upsert(_ host: SSHHost, originalAlias: String?) throws {
        // Те же проверки, что в ядре, — чтобы ошибки были типизированными, а не текстом.
        if host.alias != originalAlias, block(for: host.alias) != nil { throw EditError.aliasTaken(host.alias) }
        if let originalAlias {
            try requireUniqueBlock(originalAlias)
            guard let b = block(for: originalAlias) else { throw EditError.notFound(originalAlias) }
            guard !b.isShared else { throw EditError.sharedBlock(originalAlias) }
        }
        do {
            text = try configUpsert(text: text, host: host.rust, originalAlias: originalAlias)
        } catch CoreError.Io(let reason) {
            throw EditError.manualEdit(reason)
        }
    }

    public mutating func remove(alias: String) throws {
        try requireUniqueBlock(alias)
        guard let b = block(for: alias) else { throw EditError.notFound(alias) }
        guard !b.isShared else { throw EditError.sharedBlock(alias) }
        text = try configRemove(text: text, alias: alias)
    }

    /// Заменить блок хоста готовыми строками или добавить их в конец (для синхронизации).
    public mutating func replaceOrAppend(alias: String, with block: [String]) {
        text = configMerge(local: text, incoming: block.joined(separator: "\n") + "\n")
    }
}
