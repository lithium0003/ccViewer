import Foundation

public enum CloudStorages: Hashable, Identifiable, CaseIterable, Sendable {
    public var id: Self {
        return self
    }

    case Local
    case Files
    case DropBox
    case GoogleDrive
    case OneDrive
    case pCloud
    case Drime
    case WebDAV
    case Samba
    case CryptCarotDAV
    case CryptRclone
    case Cryptomator
    case Filen
    case CryptGocryptfs
    case S3
    case sftp
}

public enum DisconnectBackingState: Equatable, Sendable {
    case none
    case registered(parent: String)
    case unfinishedSetup
    case unreadableMetadata
}

public struct DisconnectRegistryEntry: Equatable, Sendable {
    public let name: String
    public let instanceID: ObjectIdentifier
    public let service: CloudStorages
    public let backing: DisconnectBackingState

    public init(name: String, instanceID: ObjectIdentifier, service: CloudStorages, backing: DisconnectBackingState) {
        self.name = name
        self.instanceID = instanceID
        self.service = service
        self.backing = backing
    }
}

public struct DisconnectRegistrySnapshot: Equatable, Sendable {
    public let entries: [String: DisconnectRegistryEntry]

    public init(entries: [String: DisconnectRegistryEntry]) {
        self.entries = entries
    }
}

public struct DisconnectPlan: Identifiable, Equatable, Sendable {
    public let id: UUID
    public let selectedName: String
    /// The selected connection first, then every connection made on it, parents before children.
    public let affectedNames: [String]
    let snapshot: DisconnectRegistrySnapshot

    public var dependentNames: ArraySlice<String> { affectedNames.dropFirst() }

    /// Children before parents: a storage made on another one logs out while its base is still there.
    var removalOrder: [String] {
        let children = childrenByParent(snapshot)
        var visited: Set<String> = []
        var order: [String] = []
        func visit(_ name: String) {
            guard visited.insert(name).inserted else { return }
            for child in children[name, default: []] { visit(child) }
            order.append(name)
        }
        visit(selectedName)
        return order
    }
}

public enum DisconnectPreflightError: Error, Equatable, Sendable {
    case protectedLocal
    case notFound(String)
    /// The base of these encrypted connections could not be read: what depends on the selection is unknown.
    case unreadableMetadata([String])
    case registryChanged
}

public enum DisconnectOutcome: Equatable, Sendable {
    case completed(removed: [String])
    case rejected(DisconnectPreflightError)
    case partialFailure(removed: [String], failed: [String])
}

private func childrenByParent(_ snapshot: DisconnectRegistrySnapshot) -> [String: [String]] {
    var children: [String: [String]] = [:]
    for entry in snapshot.entries.values {
        if case .registered(let parent) = entry.backing, parent != entry.name {
            children[parent, default: []].append(entry.name)
        }
    }
    return children.mapValues { $0.sorted() }
}

public func buildDisconnectPlan(selecting name: String, snapshot: DisconnectRegistrySnapshot) throws -> DisconnectPlan {
    guard !LocationPreferences.isLocal(name) else { throw DisconnectPreflightError.protectedLocal }
    guard snapshot.entries[name] != nil else { throw DisconnectPreflightError.notFound(name) }
    // The selection's own base does not matter, only whether an unreadable one could be made on it.
    let unreadable = snapshot.entries.values
        .filter { $0.backing == .unreadableMetadata && $0.name != name }
        .map(\.name)
        .sorted()
    guard unreadable.isEmpty else { throw DisconnectPreflightError.unreadableMetadata(unreadable) }

    let children = childrenByParent(snapshot)
    var visited: Set<String> = [name]
    var affected = [name]
    var index = 0
    while index < affected.count {
        for child in children[affected[index], default: []] where visited.insert(child).inserted {
            affected.append(child)
        }
        index += 1
    }
    return DisconnectPlan(id: UUID(), selectedName: name, affectedNames: affected, snapshot: snapshot)
}

/// true when executing the plan would remove exactly the instances the user confirmed.
public func revalidateDisconnectPlan(_ plan: DisconnectPlan, current: DisconnectRegistrySnapshot) -> Bool {
    guard let fresh = try? buildDisconnectPlan(selecting: plan.selectedName, snapshot: current),
          fresh.affectedNames == plan.affectedNames else { return false }
    return plan.affectedNames.allSatisfy { current.entries[$0] == plan.snapshot.entries[$0] }
}

/// A grant may be shared by every connection of the same account: revoking it would sign them out too.
/// An unknown account on either side is treated as the same account.
public func shouldRevokeRemoteToken(provider: CloudStorages, accountId: String?, survivingPeers: [(service: CloudStorages, accountId: String?)]) -> Bool {
    let peers = survivingPeers.filter { $0.service == provider }
    guard let accountId, !accountId.isEmpty else { return peers.isEmpty }
    return !peers.contains { ($0.accountId ?? "").isEmpty || $0.accountId == accountId }
}

/// Serializes registry mutations across suspension points, in arrival order.
public actor DisconnectMutationGate {
    private var busy = false
    private var waiters: [CheckedContinuation<Void, Never>] = []

    public init() {}

    public func run<T>(_ operation: () async throws -> T) async rethrows -> T {
        if busy {
            await withCheckedContinuation { waiters.append($0) }
        }
        busy = true
        defer {
            if waiters.isEmpty {
                busy = false
            } else {
                waiters.removeFirst().resume()
            }
        }
        return try await operation()
    }
}
