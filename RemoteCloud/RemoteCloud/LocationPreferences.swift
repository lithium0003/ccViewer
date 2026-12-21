import Foundation

public struct LocationPreferences: Codable, Equatable, Sendable {
    public private(set) var order: [String]
    public private(set) var visible: [String]

    public init(order: [String], visible: [String]) {
        self.order = order
        self.visible = visible
    }

    public static func isLocal(_ name: String) -> Bool {
        name == "Local"
    }

    public static func migrating(visible: [String]?, names: [String]) -> Self {
        let initial = visible ?? names.sorted()
        return Self(order: initial + names.sorted(), visible: initial)
            .normalized(names: names, showNew: false)
    }

    public func normalized(names: [String], showNew: Bool = true) -> Self {
        let available = Set(names)
        var seen = Set<String>()
        let known = order.filter { available.contains($0) && seen.insert($0).inserted }
        let added = available.subtracting(seen).sorted()
        let newOrder = known + added
        var shown = Set(visible)
        if showNew { shown.formUnion(added) }
        shown.formUnion(available.filter(Self.isLocal))
        return Self(order: newOrder, visible: newOrder.filter { shown.contains($0) })
    }

    public mutating func setVisible(_ name: String, _ isVisible: Bool) {
        guard !Self.isLocal(name), order.contains(name) else { return }
        var shown = Set(visible)
        if isVisible { shown.insert(name) } else { shown.remove(name) }
        visible = order.filter { shown.contains($0) }
    }

    public func renamed(from oldName: String, to newName: String) -> Self {
        guard oldName != newName, order.contains(oldName) else { return self }
        let swap = { (name: String) in name == oldName ? newName : name }
        return Self(order: order.map(swap), visible: visible.map(swap))
    }

    public mutating func reorder(_ names: [String]) {
        order = names + order.filter { !names.contains($0) }
        self = normalized(names: order, showNew: false)
    }
}

// One record keeps visibility and order atomic. The lock spans async I/O:
// actor isolation alone would allow another mutation while a write is suspended.
public actor LocationPreferencesStore {
    private let read: () async throws -> LocationPreferences?
    private let legacyVisible: () async throws -> [String]?
    private let names: () async -> [String]
    private let write: (LocationPreferences) async throws -> Void
    private var locked = false
    private var waiters: [CheckedContinuation<Void, Never>] = []

    public init(read: @escaping () async throws -> LocationPreferences?,
                legacyVisible: @escaping () async throws -> [String]?,
                names: @escaping () async -> [String],
                write: @escaping (LocationPreferences) async throws -> Void) {
        self.read = read
        self.legacyVisible = legacyVisible
        self.names = names
        self.write = write
    }

    private func acquire() async {
        if !locked {
            locked = true
            return
        }
        await withCheckedContinuation { waiters.append($0) }
    }

    private func release() {
        if waiters.isEmpty { locked = false }
        else { waiters.removeFirst().resume() }
    }

    public func update(_ change: (inout LocationPreferences) -> Void) async throws -> LocationPreferences {
        await acquire()
        defer { release() }
        let currentNames = await names()
        let saved = try await read()
        var value: LocationPreferences
        if let saved {
            value = saved.normalized(names: currentNames)
        } else {
            value = try await .migrating(visible: legacyVisible(), names: currentNames)
        }
        change(&value)
        value = value.normalized(names: currentNames, showNew: false)
        if value != saved { try await write(value) }
        return value
    }

    // Renames before normalizing: the registry already holds the new name, so normalizing
    // first would drop the old entry and lose its position and visibility.
    public func rename(from oldName: String, to newName: String) async throws -> LocationPreferences {
        await acquire()
        defer { release() }
        let currentNames = await names()
        let saved = try await read()
        let base: LocationPreferences
        if let saved {
            base = saved
        } else {
            let legacy = try await legacyVisible()?.map { $0 == oldName ? newName : $0 }
            base = .migrating(visible: legacy, names: currentNames)
        }
        let value = base.renamed(from: oldName, to: newName).normalized(names: currentNames)
        if value != saved { try await write(value) }
        return value
    }

    // Reads the current record, applying and persisting migration or normalization
    // when they change the stored value. May write even without a caller mutation.
    public func sync() async throws -> LocationPreferences {
        try await update { _ in }
    }
}
