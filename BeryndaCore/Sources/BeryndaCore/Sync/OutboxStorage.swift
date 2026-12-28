import Foundation

/// Confined to MutationOutbox. No state is published before its disk write succeeds.
struct OutboxStorage {
    private let fileURL: URL?
    private(set) var queue: [OutboxEntry] = []
    private var didLoad = false
    enum Erasure: Codable {
        case all
        case positions(UUID?)

        func keeps(_ entry: OutboxEntry) -> Bool {
            switch self {
            case .all: return false
            case let .positions(owner):
                return entry.mutation.positionFileID == nil || (owner != nil && entry.ownerID != owner)
            }
        }
    }
    private var pendingErasure: Erasure?

    init(fileURL: URL?) {
        self.fileURL = fileURL
    }

    // Only absence means an empty queue. A locked or damaged file must survive a retry.
    private func read<T: Decodable>(_ type: T.Type, at url: URL) throws -> T? {
        do {
            return try JSONDecoder().decode(type, from: Data(contentsOf: url))
        } catch CocoaError.fileReadNoSuchFile {
            return nil
        } catch let error as NSError where error.domain == NSPOSIXErrorDomain && error.code == Int(ENOENT) {
            return nil
        }
    }

    @discardableResult
    mutating func loadIfNeeded() -> Bool {
        if let pendingErasure { return erase(pendingErasure) }
        guard !didLoad, let fileURL else { return true }
        do {
            let marker = fileURL.appendingPathExtension("clear")
            if let intent = try read(Erasure.self, at: marker) {
                try finish(intent, at: fileURL)
            } else {
                queue = try read([OutboxEntry].self, at: fileURL) ?? []
            }
            didLoad = true
            return true
        } catch {
            return false
        }
    }

    // Record a privacy clear before rewriting the queue. An interrupted rewrite is
    // completed before any subsequent read, including the first one after restart.
    mutating func erase(_ intent: Erasure) -> Bool {
        guard let fileURL else {
            queue = queue.filter(intent.keeps)
            return true
        }
        do {
            let marker = fileURL.appendingPathExtension("clear")
            if case .positions = intent, let prior = try read(Erasure.self, at: marker) {
                try finish(prior, at: fileURL)
            }
            try ProtectedStorage.write(JSONEncoder().encode(intent), to: marker)
            try finish(intent, at: fileURL)
            pendingErasure = nil
            didLoad = true
            return true
        } catch {
            pendingErasure = intent
            didLoad = false
            queue = []
            return false
        }
    }

    private mutating func finish(_ intent: Erasure, at url: URL) throws {
        let next: [OutboxEntry]
        switch intent {
        case .all: next = []
        case .positions: next = try (read([OutboxEntry].self, at: url) ?? []).filter(intent.keeps)
        }
        try write(next, to: url)
        try FileManager.default.removeItem(at: url.appendingPathExtension("clear"))
        queue = next
    }

    mutating func commit(_ next: [OutboxEntry]) -> Bool {
        do {
            if let fileURL { try write(next, to: fileURL) }
            queue = next
            return true
        } catch {
            return false
        }
    }

    private func write(_ entries: [OutboxEntry], to url: URL) throws {
        if entries.isEmpty {
            do {
                try FileManager.default.removeItem(at: url)
            } catch CocoaError.fileNoSuchFile {
                return
            }
        } else {
            try ProtectedStorage.write(JSONEncoder().encode(entries), to: url)
        }
    }
}
