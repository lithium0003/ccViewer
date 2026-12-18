# Issue #2 disconnect plan

Plan for [issue #2](https://github.com/caikn/CryptCloudViewer/issues/2). Source baseline is `master` at `f8c22efd39993e05f87d20b8422cc6758ce5ae2a`. [Issue #1](https://github.com/caikn/CryptCloudViewer/issues/1) is closed and merged.

This document proposes implementation. No Disconnect changes or new acceptance tests have run yet.

## User outcome

Users hide locations without disconnecting them. A separate Disconnect action names the selected connection and every encrypted connection that removal affects. Cancel preserves registrations, authentication, visibility, and order. Local remains always visible, reorderable, and protected from Disconnect.

Maintainers get one dependency rule for both confirmation and removal. They do not maintain a UI graph beside a different recursive deletion algorithm.

## Current behavior and constraints

- `CryptCloudViewer/CryptCloudViewer/ManageLocationsUIView.swift` already provides visibility switches. Its Manage button still opens the mixed Delete alert.
- `CryptCloudViewer/CryptCloudViewer/MainUIView.swift` exposes Delete through a Browse swipe action.
- `CryptCloudViewer/CryptCloudViewer/LocationListModel.swift` owns the shared alert, selected name, and mutation queue. Hide only changes preferences. Logout immediately calls factory removal.
- `RemoteCloud/RemoteCloud/RemoteStorage.swift`, `delStorage(tagname:)`, logs out before scanning reverse dependency keys through an unescaped regex. Prefix collisions, metacharacters, stale records, cycles, and suspended mutations can make removal differ from a warning.
- `RemoteCloud/RemoteCloud/ChildStorage.swift` stores each encrypted connection's backing registration. Hidden connections remain in the registry and must participate in discovery.
- Failed or abandoned setup also calls `delStorage` from `NewStorageUIView.swift`. Those callers need noninteractive cleanup, not user confirmation.
- Provider logout source contains no remote file-deletion calls. Some paths revoke authentication or close sessions. Google uses shared SDK sign-out. Dropbox and pCloud have token-revocation hooks.
- Cleanup and persistence currently swallow some failures. Disconnect cannot promise rollback, complete local erasure, or guaranteed revocation.

## Design choice

Two independent design candidates and a separate judge reviewed this subsystem.

| Alternative | Decision | Reason |
| --- | --- | --- |
| Factory-owned immutable plan, existing UI model | Choose | Keeps dependency identity and removal policy inside RemoteCloud. Preserves one UI mutation owner. |
| Public Foundation coordinator and registry protocol | Reject | Adds a second lifecycle owner and exposes more types across modules. Retain its testability and cancellation safeguards without its public coordinator. |
| Accurate warning over existing regex deletion | Reject | Warning and actual removal could disagree. |

The independent judge preferred the factory design. Adopt peer-aware provider guards from the coordinator candidate. Reject the factory candidate's proposal to remove token revocation unconditionally.

Model the Domain changed the data shape to an immutable approved plan over a literal registration graph. Laziness Protocol kept the existing UI owner instead of adding another public coordinator.

## Data shape and ownership

Proposed API sketch, not implemented:

```swift
public struct DisconnectPlan: Identifiable {
	public let id: UUID
	public let selectedName: String
	public let affectedNames: [String]
	internal let snapshot: RegistrySnapshot
}

extension CloudFactory {
	public func planDisconnect(name: String) async throws -> DisconnectPlan
	public func executeDisconnect(_ plan: DisconnectPlan) async -> DisconnectOutcome
}
```

Keep construction and execution identities internal to RemoteCloud. The app reads display names and holds one pending plan. It cannot construct arbitrary removal sets.

Put the graph and testable operation mechanics in proposed `RemoteCloud/RemoteCloud/DisconnectPlan.swift`, importing Foundation only. Use a small closure-injected store where needed to test the actual suspended mutation gate and cancellation token behavior. Do not add a public coordinator, generic account framework, or credential schema.

A registry snapshot records literal names, instance identities, and backing state. Distinguish ordinary providers, known backing registrations, explicitly unfinished setup, and unreadable or invalid restored metadata. Do not infer an unfinished connection from a failed keychain read.

## Safety contract

1. Snapshot all registered connections, including hidden ones. Read backing identity directly without fetching folder metadata or normalizing preferences.
2. Build parent-to-child adjacency from registered encrypted connections' forward backing relationships. Use exact names, not regex, prefixes, folder paths, or reverse-key values.
3. Discover the selected registration plus transitive dependents with a visited set. Display the selected name first and dependents in deterministic order. Exclude ancestors, siblings, and unrelated registrations.
4. Reject Local, absent targets, and ambiguous restored dependency metadata before any mutation. A known missing parent does not invent a registration to remove.
5. Preview performs no logout, registry save, visibility write, provider request, or `syncLocationPreferences()` call.
6. Cancel and sheet dismissal discard the pending plan and invalidate outstanding preview requests. Late replies cannot reopen confirmation. Consume confirmation once.
7. Revalidate identities and dependency relationships under a mutation gate before cleanup starts. Reject changed plans without effects and require a fresh confirmation. Visibility alone does not change the dependency graph.
8. Keep relevant registration and backing writers inside that gate. Actor isolation alone does not prevent interleaving across awaited logout calls. Keep interactive setup outside the gate and validate its final commit.
9. Remove exactly the approved instances once each, children before parents where the graph permits. Persist the batch and normalize preferences once. Do not run the old regex cascade afterward.
10. Keep abandoned-setup cleanup noninteractive. Grant cleanup ownership only for a newly inserted unfinished registration. Duplicate names and same-name replacements must not authorize deletion of an existing connection.
11. Retire regex dependency discovery and migrate all removal callers together. Reverse records must no longer authorize removal. Avoid unrelated credential or account-management changes.
12. Report preflight rejection separately from failures after cleanup starts. Do not claim rollback or use the visibility alert's last-saved-state assurance for partial Disconnect.

## Provider policy and copy

Preserve existing single-provider logout semantics where safe. Suppress shared Google sign-out when another Google registration survives. Conservatively suppress Dropbox or pCloud revocation when another same-provider registration survives, unless stronger isolation is proven. Capture pCloud's hostname before its cleanup removes that setting.

Test these guards against the actual production policy. Audit other session cleanup for effects on surviving registrations. Do not treat source inspection or callback spies as live-account proof.

Proposed confirmation copy:

> Disconnect the following connections?
>
> Files stored at these locations will not be deleted. These connections and their saved sign-in or unlock details will be removed. Add them again to reconnect. Provider sessions may also end.

Show every affected name in a scrollable list. Use a destructive Disconnect button and an explicit Cancel button. Do not claim that remote authorization is always retained or always revoked. Final copy must match implemented provider policy and verified effects.

## Ordered implementation units

1. Add the production dependency model and standalone checks in proposed `tests/DisconnectPlanTests.swift` and `tests/run-disconnect-plan.sh`. Assert exact affected and surviving names for direct, hidden, nested, cyclic, orphaned, Unicode, delimiter, and regex-like names. Include invalid metadata and stale reverse records.
2. Integrate factory planning, revalidation, gated execution, and observable persistence outcomes. Cover suspended concurrent writes, changed graphs, replacement instances, Local protection, and repeated execution. Migrate setup cleanup callers in the same verified unit.
3. Add narrow provider isolation guards. Preserve safe single-connection revocation. Verify surviving peers and pCloud cleanup ordering. Keep credential redesign out of scope.
4. Replace mixed alert state and controls in `LocationListModel.swift`, `ManageLocationsUIView.swift`, and `MainUIView.swift`. Add an accessible shared confirmation view and update `CryptCloudViewer/CryptCloudViewer/Localizable.xcstrings`. Keep existing visibility behavior.
5. Run production cancellation checks and a successful confirmation control. Then build and drive the app, capture walkthrough evidence, and inspect the final diff before committing implementation.

Sequence Work into Verifiable Units orders these changes so each ends with a check before the next begins. Test Behavior, Not Implementation requires concrete surviving state, not only logout call counts.

## Throughput checkpoint

- Blocking first steps. Confirm dependency identity and all mutation callers before editing UI. Run graph tests before integrating removal.
- Independent workstreams. Provider audit and test-fixture preparation can run separately. UI integration follows the factory contract.
- Shared mutable state. One implementation owner writes the branch and registry-related files. Design reviewers write separate artifacts. Serialize the shared registry only where the removal invariant requires it.
- Smallest safe decomposition. One feature owner implements this code-coupled change. Independent reviewers verify source and behavior. Avoid parallel writers across the shared factory, model, and setup callers.

## Acceptance evidence to collect

- Production standalone tests must cover preview then Cancel, late preview replies, target switching, stale plans, replay, failed persistence, and duplicate-name setup cleanup. Compare exact registry, authentication fixture, visibility, and order before and after Cancel. Pair rejection checks with successful confirmation.
- Keep `tests/run-location-preferences.sh` as Hide and persistence regression coverage.
- Build with `make build-simulator` using the existing isolated prepared workspace. Run `make deploy-simulator` on a disposable simulator. Do not overwrite device-only native libraries in the repository.
- Use disposable WebDAV base and unrelated connections with an encrypted dependent. Add a hidden nested dependent where supported. Hide the base and open its dependent. Cancel from both management and Browse. Confirm, relaunch, and verify that only the displayed closure disappeared. Open the unrelated connection and observe an authenticated listing.
- Exercise long names and many dependents at the largest Dynamic Type setting. Verify scrollability, labels, destructive semantics, and VoiceOver focus and reading order. A screenshot alone does not prove VoiceOver behavior.
- Exercise shared-provider aliases with disposable live accounts before claiming those providers remain usable. If accounts are unavailable, record that gate as unresolved. No waiver from issue #1 carries over.

## Verified now and remaining gates

Existing `tests/run-location-preferences.sh` passed during planning. Current local HEAD and remote master both resolve to `f8c22ef`. The isolated simulator workspace exists and the dedicated issue #1 simulator is booted. No new build, UI walkthrough, Disconnect test, or live-provider operation ran.

Prove It Works changed the evidence boundary. Existing preference checks support the baseline only. Issue #2 remains unimplemented until dependency, cancellation, simulator, accessibility, and applicable provider-isolation checks pass.

Open implementation risks are ambiguous dependency metadata, partially persisted removal, and shared external-provider sessions. These are explicit acceptance gates, not promises of transactional cleanup or uniform provider behavior.
