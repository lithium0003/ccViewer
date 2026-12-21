import Foundation

private enum TestFailure: Error { case read, write }

private func check(_ condition: Bool) { precondition(condition) }

private actor Disk {
    var data: Data?
    var legacy: [String]?
    var names: [String]
    var failRead = false
    var failWrite = false
    var writes = 0

    init(names: [String], legacy: [String]? = nil, saved: LocationPreferences? = nil) throws {
        self.names = names
        self.legacy = legacy
        data = try saved.map { try JSONEncoder().encode($0) }
    }

    func read() throws -> LocationPreferences? {
        if failRead { throw TestFailure.read }
        return try data.map { try JSONDecoder().decode(LocationPreferences.self, from: $0) }
    }

    func save(_ value: LocationPreferences) async throws {
        // Force suspension so the test catches reentrant read-modify-write races.
        try await Task.sleep(for: .milliseconds(5))
        if failWrite { throw TestFailure.write }
        data = try JSONEncoder().encode(value)
        writes += 1
    }

    func setNames(_ value: [String]) { names = value }
    func setFailRead(_ value: Bool) { failRead = value }
    func setFailWrite(_ value: Bool) { failWrite = value }
}

private func store(_ disk: Disk) -> LocationPreferencesStore {
    LocationPreferencesStore(read: { try await disk.read() },
                             legacyVisible: { await disk.legacy },
                             names: { await disk.names },
                             write: { try await disk.save($0) })
}

@main struct LocationPreferencesTests {
    static func main() async throws {
        let names = ["Local", "Parent", "Encrypted", "Other"]
        let freshDisk = try Disk(names: names)
        let fresh = try await store(freshDisk).sync()
        assert(fresh.order == names.sorted() && fresh.visible == names.sorted())

        let disk = try Disk(names: names, legacy: ["Other", "Parent", "Other", "Gone"])
        let preferences = store(disk)
        let migrated = try await preferences.sync()
        assert(migrated.order == ["Other", "Parent", "Encrypted", "Local"])
        assert(migrated.visible == ["Other", "Parent", "Local"])
        check(try await store(disk).sync() == migrated)

        let emptyDisk = try Disk(names: names, legacy: [])
        check(try await store(emptyDisk).sync().visible == ["Local"])
        let noLocalDisk = try Disk(names: ["Parent"], legacy: [])
        check(try await store(noLocalDisk).sync().visible.isEmpty)

        let order = ["Encrypted", "Local", "Parent", "Other"]
        _ = try await preferences.update { $0.reorder(order) }
        _ = try await preferences.update { $0.setVisible("Encrypted", true) }
        let hidden = try await preferences.update { $0.setVisible("Parent", false) }
        assert(hidden.order == order && hidden.visible.contains("Encrypted"))
        assert(!hidden.visible.contains("Parent"))
        let restored = try await preferences.update { $0.setVisible("Parent", true) }
        assert(restored.order == order && restored.visible == order)

        _ = try await preferences.update { value in
            for name in names { value.setVisible(name, false) }
        }
        check(try await store(disk).sync().visible == ["Local"])
        await disk.setNames(names + ["New"])
        let added = try await preferences.sync()
        assert(added.order == order + ["New"] && added.visible == ["Local", "New"])
        await disk.setNames(["Local", "Encrypted", "Other", "New"])
        let deleted = try await store(disk).sync()
        assert(!deleted.order.contains("Parent") && deleted.visible == ["Local", "New"])

        // Concurrent updates must preserve each other's membership changes.
        let concurrentDisk = try Disk(names: names)
        let concurrent = store(concurrentDisk)
        _ = try await concurrent.sync()
        try await withThrowingTaskGroup(of: Void.self) { group in
            for name in names.filter({ $0 != "Local" }) {
                group.addTask { _ = try await concurrent.update { $0.setVisible(name, false) } }
            }
            try await group.waitForAll()
        }
        check(try await store(concurrentDisk).sync().visible == ["Local"])
        _ = try await concurrent.update { $0.setVisible("Parent", true) }
        check(try await store(concurrentDisk).sync().visible == ["Local", "Parent"])

        let beforeFailure = try await preferences.sync()
        await disk.setFailWrite(true)
        do {
            _ = try await preferences.update { $0.setVisible("Other", true) }
            assertionFailure("Write failure was swallowed")
        } catch TestFailure.write { }
        await disk.setFailWrite(false)
        check(try await store(disk).sync() == beforeFailure)
        let writes = await disk.writes
        await disk.setFailRead(true)
        do {
            _ = try await preferences.sync()
            assertionFailure("Read failure was treated as missing preferences")
        } catch TestFailure.read { }
        check(await disk.writes == writes)
        await disk.setFailRead(false)
        check(try await preferences.sync() == beforeFailure)

        let malformed = LocationPreferences(order: ["Parent", "Parent", "Gone"], visible: ["Parent", "Gone"])
            .normalized(names: ["Local", "Parent", "Other"])
        assert(malformed.order == ["Parent", "Local", "Other"])
        assert(malformed.visible == malformed.order)

        let pinDisk = try Disk(names: names, legacy: ["Other", "Parent"])
        let pinStore = store(pinDisk)
        _ = try await pinStore.sync()
        check(await pinDisk.writes == 1)
        _ = try await pinStore.sync()
        check(await pinDisk.writes == 1)
        await pinDisk.setNames(names + ["Fresh"])
        _ = try await pinStore.sync()
        check(await pinDisk.writes == 2)
        await pinDisk.setNames(names)
        _ = try await pinStore.sync()
        check(await pinDisk.writes == 3)

        check(LocationPreferences.isLocal("Local"))
        check(!LocationPreferences.isLocal("local"))
        check(!LocationPreferences.isLocal("Parent"))

        let localDisk = try Disk(names: ["Local", "Parent"])
        let localStore = store(localDisk)
        check(try await localStore.sync().visible.contains("Local"))
        let afterHideLocal = try await localStore.update { $0.setVisible("Local", false) }
        check(afterHideLocal.visible.contains("Local"))
        let afterHideParent = try await localStore.update { $0.setVisible("Parent", false) }
        check(!afterHideParent.visible.contains("Parent") && afterHideParent.visible.contains("Local"))

        let named = LocationPreferences(order: ["Local", "Shown", "Hidden", "Last"], visible: ["Local", "Shown", "Last"])
        let shownRenamed = named.renamed(from: "Shown", to: "Seen")
        check(shownRenamed.order == ["Local", "Seen", "Hidden", "Last"])
        check(shownRenamed.visible == ["Local", "Seen", "Last"])
        let hiddenRenamed = named.renamed(from: "Hidden", to: "Secret")
        check(hiddenRenamed.order == ["Local", "Shown", "Secret", "Last"])
        check(hiddenRenamed.visible == ["Local", "Shown", "Last"])
        check(named.renamed(from: "Shown", to: "Shown") == named)
        check(named.renamed(from: "Missing", to: "Other") == named)

        // The registry already holds the new name when the stored record is renamed.
        let renameDisk = try Disk(names: ["Local", "Seen", "Hidden", "Last"], saved: named)
        check(try await store(renameDisk).rename(from: "Shown", to: "Seen") == shownRenamed)
        let hiddenDisk = try Disk(names: ["Local", "Shown", "Secret", "Last"], saved: named)
        check(try await store(hiddenDisk).rename(from: "Hidden", to: "Secret") == hiddenRenamed)
        let legacyDisk = try Disk(names: ["Local", "Seen", "Hidden"], legacy: ["Shown"])
        check(try await store(legacyDisk).rename(from: "Shown", to: "Seen").visible == ["Seen", "Local"])

        print("PASS: default/migration, empty visibility, Local policy, reorder/restore, relaunch, add/delete, concurrent mutations, read/write failures, normalization, rename")
    }
}
