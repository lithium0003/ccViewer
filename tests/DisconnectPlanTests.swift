import Foundation

private func check(_ condition: Bool, _ message: String = "", line: Int = #line) {
    if !condition {
        print("FAIL line \(line): \(message)")
        exit(1)
    }
}

private final class Instance {}

private func entry(_ name: String, _ backing: DisconnectBackingState = .none, service: CloudStorages = .WebDAV, instance: Instance = Instance()) -> DisconnectRegistryEntry {
    DisconnectRegistryEntry(name: name, instanceID: ObjectIdentifier(instance), service: service, backing: backing)
}

private func snapshot(_ entries: [DisconnectRegistryEntry]) -> DisconnectRegistrySnapshot {
    DisconnectRegistrySnapshot(entries: Dictionary(uniqueKeysWithValues: entries.map { ($0.name, $0) }))
}

private func rejection(_ name: String, _ snap: DisconnectRegistrySnapshot) -> DisconnectPreflightError? {
    do {
        _ = try buildDisconnectPlan(selecting: name, snapshot: snap)
        return nil
    } catch {
        return error as? DisconnectPreflightError
    }
}

private actor Log {
    var events: [String] = []
    func add(_ event: String) { events.append(event) }
}

// Instances must outlive the snapshots holding their identifiers.
private let keep = (0..<16).map { _ in Instance() }

@main struct DisconnectPlanTests {
    static func main() async throws {
        let single = snapshot([entry("Local", service: .Local), entry("Drive", service: .GoogleDrive)])
        let singlePlan = try buildDisconnectPlan(selecting: "Drive", snapshot: single)
        check(singlePlan.selectedName == "Drive")
        check(singlePlan.affectedNames == ["Drive"])
        check(singlePlan.dependentNames.isEmpty)
        check(singlePlan.removalOrder == ["Drive"])

        check(rejection("Local", single) == .protectedLocal)
        check(rejection("Missing", single) == .notFound("Missing"))

        let locked = snapshot([entry("Drive"), entry("Vault", .unreadableMetadata), entry("Other", .unreadableMetadata)])
        check(rejection("Drive", locked) == .unreadableMetadata(["Other", "Vault"]))
        check((try? buildDisconnectPlan(selecting: "Vault", snapshot: snapshot([entry("Drive"), entry("Vault", .unreadableMetadata)])))?.affectedNames == ["Vault"],
              "an unreadable selection can still be disconnected")

        let prefix = snapshot([entry("foo"), entry("foo_depended2_bar", .registered(parent: "foo_depended2")), entry("foo_depended2"), entry("fooX", .registered(parent: "foo2"))])
        check(try buildDisconnectPlan(selecting: "foo", snapshot: prefix).affectedNames == ["foo"], "prefix names do not collide")

        let unfinished = snapshot([entry("Drive"), entry("Draft", .unfinishedSetup)])
        check(try buildDisconnectPlan(selecting: "Drive", snapshot: unfinished).affectedNames == ["Drive"])

        let tree = snapshot([
            entry("Root"),
            entry("base", .registered(parent: "Root")),
            entry("enc1", .registered(parent: "base")),
            entry("enc2", .registered(parent: "enc1")),
            entry("aEnc", .registered(parent: "base")),
            entry("sibling", .registered(parent: "Root")),
            entry("unrelated"),
        ])
        let treePlan = try buildDisconnectPlan(selecting: "base", snapshot: tree)
        check(treePlan.affectedNames == ["base", "aEnc", "enc1", "enc2"], "\(treePlan.affectedNames)")
        check(Array(treePlan.dependentNames) == ["aEnc", "enc1", "enc2"])
        let order = treePlan.removalOrder
        check(Set(order) == Set(treePlan.affectedNames))
        check(order.firstIndex(of: "enc2")! < order.firstIndex(of: "enc1")!)
        check(order.firstIndex(of: "enc1")! < order.firstIndex(of: "base")!)
        check(order.last == "base")
        check(!order.contains("Root") && !order.contains("sibling") && !order.contains("unrelated"))

        let diamond = snapshot([entry("A"), entry("B", .registered(parent: "A")), entry("C", .registered(parent: "B")), entry("D", .registered(parent: "A"))])
        let diamondOrder = try buildDisconnectPlan(selecting: "A", snapshot: diamond).removalOrder
        check(diamondOrder.firstIndex(of: "C")! < diamondOrder.firstIndex(of: "B")!)
        check(diamondOrder.last == "A")

        let cycle = snapshot([entry("X", .registered(parent: "Y")), entry("Y", .registered(parent: "X")), entry("Self", .registered(parent: "Self"))])
        let cyclePlan = try buildDisconnectPlan(selecting: "X", snapshot: cycle)
        check(cyclePlan.affectedNames == ["X", "Y"])
        check(cyclePlan.removalOrder == ["Y", "X"])
        check(try buildDisconnectPlan(selecting: "Self", snapshot: cycle).affectedNames == ["Self"])

        let stable = [entry("Base", instance: keep[0]), entry("Enc", .registered(parent: "Base"), instance: keep[1]), entry("Other", instance: keep[2])]
        let stablePlan = try buildDisconnectPlan(selecting: "Base", snapshot: snapshot(stable))
        check(stablePlan == stablePlan)
        check(revalidateDisconnectPlan(stablePlan, current: snapshot(stable)))
        check(revalidateDisconnectPlan(stablePlan, current: snapshot(stable.filter { $0.name != "Other" } + [entry("New", instance: keep[3])])),
              "unrelated changes are allowed")
        check(!revalidateDisconnectPlan(stablePlan, current: snapshot([entry("Base", instance: keep[4]), stable[1], stable[2]])),
              "a replaced instance is rejected")
        check(!revalidateDisconnectPlan(stablePlan, current: snapshot(stable + [entry("Enc2", .registered(parent: "Enc"), instance: keep[5])])),
              "an added dependent is rejected")
        check(!revalidateDisconnectPlan(stablePlan, current: snapshot([stable[0], stable[2]])), "a removed dependent is rejected")
        check(!revalidateDisconnectPlan(stablePlan, current: snapshot([stable[0], entry("Enc", .registered(parent: "Other"), instance: keep[1]), stable[2]])),
              "a changed backing is rejected")
        check(!revalidateDisconnectPlan(stablePlan, current: snapshot(stable + [entry("Locked", .unreadableMetadata, instance: keep[6])])),
              "new unreadable metadata is rejected")

        let gate = DisconnectMutationGate()
        let log = Log()
        await withTaskGroup(of: Void.self) { group in
            for index in 0..<5 {
                group.addTask {
                    await gate.run {
                        await log.add("start \(index)")
                        try? await Task.sleep(for: .milliseconds(5))
                        await log.add("end \(index)")
                    }
                }
            }
        }
        let events = await log.events
        check(events.count == 10)
        for pair in stride(from: 0, to: events.count, by: 2) {
            check(events[pair].hasPrefix("start") && events[pair + 1] == events[pair].replacingOccurrences(of: "start", with: "end"),
                  "operations interleaved: \(events)")
        }
        let value = await gate.run { 42 }
        check(value == 42, "gate is usable after a burst")

        check(shouldRevokeRemoteToken(provider: .DropBox, accountId: "a", survivingPeers: []))
        check(shouldRevokeRemoteToken(provider: .DropBox, accountId: "a", survivingPeers: [(.DropBox, "b"), (.pCloud, "a")]))
        check(!shouldRevokeRemoteToken(provider: .DropBox, accountId: "a", survivingPeers: [(.DropBox, "a")]))
        check(!shouldRevokeRemoteToken(provider: .DropBox, accountId: "a", survivingPeers: [(.DropBox, nil)]))
        check(!shouldRevokeRemoteToken(provider: .DropBox, accountId: "a", survivingPeers: [(.DropBox, "")]))
        check(!shouldRevokeRemoteToken(provider: .DropBox, accountId: nil, survivingPeers: [(.DropBox, "b")]))
        check(!shouldRevokeRemoteToken(provider: .DropBox, accountId: "", survivingPeers: [(.DropBox, "b")]))
        check(shouldRevokeRemoteToken(provider: .DropBox, accountId: nil, survivingPeers: [(.pCloud, nil)]))

        print("PASS: single, Local, absent, unreadable, exact names, transitive, removal order, cycles, revalidation, mutation gate, peer revocation")
    }
}
