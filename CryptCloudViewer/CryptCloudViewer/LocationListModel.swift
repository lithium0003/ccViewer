import SwiftUI
import Combine
import RemoteCloud

struct LocationDetails: Identifiable {
    let name: String
    let provider: CloudStorages
    let backing: BackingLocation?
    let connection: LocationConnectionSummary
    var id: String { name }
}

@MainActor final class LocationListModel: ObservableObject {
    @Published private(set) var preferences = LocationPreferences(order: [], visible: [])
    @Published private(set) var details: [String: LocationDetails] = [:]
    @Published private(set) var isLoading = true
    @Published private(set) var isSaving = false
    @Published var showingSaveError = false
    @Published private(set) var pendingDisconnectPlan: DisconnectPlan?
    @Published private(set) var disconnectErrorMessage: String?
    @Published var showingDisconnectError = false

    private var subscription: AnyCancellable?
    private var mutation: Task<Void, Never>?
    private var pendingMutations = 0
    private var refreshVersion = 0
    private var disconnectRequest = 0

    init() {
        subscription = CloudFactory.shared.subject
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in
                Task { await self?.refresh() }
            }
    }

    func refresh() async {
        refreshVersion += 1
        let version = refreshVersion
        do {
            let saved = try await CloudFactory.shared.syncLocationPreferences()
            let storages = await CloudFactory.shared.storageList.get()
            var rows: [String: LocationDetails] = [:]
            for name in saved.order {
                guard let service = storages[name] else { continue }
                let backing = await (service as? ChildStorage)?.backingLocation()
                let connection = await service.connectionSummary()
                rows[name] = LocationDetails(name: name, provider: service.getStorageType(), backing: backing, connection: connection)
            }
            guard version == refreshVersion else { return }
            preferences = saved
            details = rows
            isLoading = false
        } catch {
            guard version == refreshVersion else { return }
            isLoading = false
            showingSaveError = true
        }
    }

    private func perform(_ operation: @escaping () async throws -> Void) {
        let previous = mutation
        pendingMutations += 1
        isSaving = true
        mutation = Task {
            await previous?.value
            do {
                try await operation()
            } catch {
                showingSaveError = true
            }
            // No optimistic state: failed writes leave the last durable state displayed.
            await refresh()
            pendingMutations -= 1
            isSaving = pendingMutations > 0
        }
    }

    func setVisible(_ name: String, _ visible: Bool) {
        guard !LocationPreferences.isLocal(name) else { return }
        perform { try await CloudFactory.shared.setLocationVisible(name, visible: visible) }
    }

    func move(from offsets: IndexSet, to destination: Int) {
        var order = preferences.order
        order.move(fromOffsets: offsets, toOffset: destination)
        perform { try await CloudFactory.shared.setLocationOrder(order) }
    }

    func rename(_ oldName: String, to newName: String) async throws -> String {
        let name = try await CloudFactory.shared.renameLocation(from: oldName, to: newName)
        await refresh()
        return name
    }

    func requestDisconnect(for name: String) {
        guard !LocationPreferences.isLocal(name) else { return }
        disconnectRequest += 1
        let request = disconnectRequest
        Task {
            do {
                let plan = try await CloudFactory.shared.planDisconnect(name: name)
                guard request == disconnectRequest else { return }
                pendingDisconnectPlan = plan
            } catch {
                guard request == disconnectRequest else { return }
                showDisconnectError(error as? DisconnectPreflightError ?? .registryChanged)
            }
        }
    }

    /// Also drops a preview still being prepared, so it never shows up after Cancel.
    func cancelDisconnect() {
        disconnectRequest += 1
        pendingDisconnectPlan = nil
    }

    func confirmDisconnect() {
        guard let plan = pendingDisconnectPlan else { return }
        cancelDisconnect()
        perform {
            let outcome = await CloudFactory.shared.executeDisconnect(plan)
            switch outcome {
            case .completed:
                break
            case .rejected(let error):
                self.showDisconnectError(error)
            case .partialFailure(_, let failed):
                self.showDisconnectMessage(String(localized: "The saved list of connections could not be updated for \(ListFormatter.localizedString(byJoining: failed)). They may appear again after the app restarts; disconnect them again then."))
            }
        }
    }

    private func showDisconnectError(_ error: DisconnectPreflightError) {
        switch error {
        case .protectedLocal:
            showDisconnectMessage(String(localized: "Local can't be disconnected."))
        case .notFound(let name):
            showDisconnectMessage(String(localized: "\(name) is no longer connected."))
        case .unreadableMetadata(let names):
            showDisconnectMessage(String(localized: "The encrypted connections \(ListFormatter.localizedString(byJoining: names)) could not be read, so it is unknown which connections depend on this one. Nothing was disconnected. Try again when the device is unlocked."))
        case .registryChanged:
            showDisconnectMessage(String(localized: "Connections changed before disconnecting. Nothing was disconnected. Try again."))
        }
    }

    private func showDisconnectMessage(_ message: String) {
        disconnectErrorMessage = message
        showingDisconnectError = true
    }
}

struct LocationTableHeader: View {
    @Environment(\.horizontalSizeClass) private var horizontalSizeClass

    var body: some View {
        if horizontalSizeClass != .compact {
            HStack(spacing: 12) {
                Text("Location")
                    .frame(minWidth: 150, maxWidth: .infinity, alignment: .leading)
                Text("Type")
                    .frame(width: 110, alignment: .leading)
                Text("Details")
                    .frame(minWidth: 200, maxWidth: .infinity, alignment: .leading)
            }
            .font(.caption.weight(.semibold))
            .foregroundStyle(.secondary)
            .textCase(.uppercase)
            .padding(.trailing, 20)
            .accessibilityHidden(true)
        }
    }
}

struct LocationRowLabel: View {
    @Environment(\.horizontalSizeClass) private var horizontalSizeClass
    let location: LocationDetails
    var tableStyle = false

    private var useTableColumns: Bool {
        tableStyle && horizontalSizeClass != .compact
    }

    var body: some View {
        Group {
            if useTableColumns {
                HStack(alignment: .center, spacing: 12) {
                    HStack(spacing: 10) {
                        providerIcon(size: 28)
                        Text(verbatim: location.name)
                            .font(.headline)
                            .lineLimit(2)
                    }
                    .frame(minWidth: 150, maxWidth: .infinity, alignment: .leading)

                    Text(verbatim: CloudFactory.getServiceDisplayName(service: location.provider))
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                        .frame(width: 110, alignment: .leading)

                    detailsColumn
                        .frame(minWidth: 200, maxWidth: .infinity, alignment: .leading)
                }
            } else {
                HStack(alignment: .top, spacing: 12) {
                    providerIcon(size: 32)
                    VStack(alignment: .leading, spacing: 4) {
                        Text(verbatim: location.name)
                            .font(.headline)
                        Text(verbatim: CloudFactory.getServiceDisplayName(service: location.provider))
                            .font(.subheadline)
                            .foregroundStyle(.secondary)
                        detailsColumn
                    }
                    .fixedSize(horizontal: false, vertical: true)
                }
            }
        }
        .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
        .contentShape(Rectangle())
    }

    @ViewBuilder
    private func providerIcon(size: CGFloat) -> some View {
        if let image = CloudFactory.shared.getIcon(service: location.provider) {
            Image(uiImage: image)
                .resizable()
                .scaledToFit()
                .frame(width: size, height: size)
                .accessibilityHidden(true)
        }
    }

    @ViewBuilder
    private var detailsColumn: some View {
        VStack(alignment: .leading, spacing: 2) {
            if let account = location.connection.account {
                detailLine(label: "Account", value: account)
            }
            if let host = location.connection.host {
                detailLine(label: "Host", value: host)
            }
            if let user = location.connection.user {
                detailLine(label: "User", value: user)
            }
            if let path = location.connection.path {
                detailLine(label: "Path:", value: path)
            }
            if let backing = location.backing {
                detailLine(label: "Path:", value: formattedBackingPath(backing))
            }
            if location.provider == .Local {
                Text("This app's local folder")
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
            } else if useTableColumns,
               location.connection.account == nil,
               location.connection.host == nil,
               location.connection.user == nil,
               location.connection.path == nil,
               location.backing == nil {
                Text(verbatim: "—")
                    .font(.subheadline)
                    .foregroundStyle(.tertiary)
            }
        }
    }

    private func formattedBackingPath(_ backing: BackingLocation) -> String {
        var rest = backing.path ?? ""
        if rest.hasPrefix("\(backing.storage):") {
            rest.removeFirst(backing.storage.count + 1)
        }
        if !rest.hasPrefix("/") {
            rest = "/" + rest
        }
        return "\(backing.storage) - \(rest)"
    }

    private func detailLine(label: LocalizedStringKey, value: String) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 6) {
            Text(label)
                .font(.caption)
                .foregroundStyle(.secondary)
            Text(verbatim: value)
                .font(.subheadline)
                .foregroundStyle(.primary)
                .lineLimit(1)
                .truncationMode(.middle)
        }
    }
}

struct LocationAlerts: ViewModifier {
    @ObservedObject var locations: LocationListModel

    func body(content: Content) -> some View {
        content
            .sheet(item: Binding(
                get: { locations.pendingDisconnectPlan },
                set: { if $0 == nil { locations.cancelDisconnect() } }
            )) { plan in
                DisconnectConfirmationSheet(plan: plan, onCancel: locations.cancelDisconnect, onConfirm: locations.confirmDisconnect)
            }
            .alert("Unable to disconnect", isPresented: $locations.showingDisconnectError) {
                Button("OK", role: .cancel) { }
            } message: {
                Text(verbatim: locations.disconnectErrorMessage ?? "")
            }
            .alert("Unable to save locations", isPresented: $locations.showingSaveError) {
                Button("Retry") { Task { await locations.refresh() } }
                Button("Cancel", role: .cancel) { }
            } message: {
                Text("Location preferences could not be loaded or saved. Your last saved visibility and order have been kept. Try again when the device is unlocked.")
            }
    }
}

struct DisconnectConfirmationSheet: View {
    let plan: DisconnectPlan
    let onCancel: () -> Void
    let onConfirm: () -> Void

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 16) {
                    Text("Disconnect \(plan.selectedName) from this device?")
                        .font(.headline)
                    if !plan.dependentNames.isEmpty {
                        Text("These encrypted connections are made on it and will also be disconnected:")
                        VStack(alignment: .leading, spacing: 8) {
                            ForEach(plan.dependentNames, id: \.self) { name in
                                Label {
                                    Text(verbatim: name)
                                } icon: {
                                    Image(systemName: "lock.fill")
                                        .accessibilityHidden(true)
                                }
                            }
                        }
                    }
                    Text("Disconnecting removes the connection and its saved sign-in from this device. Files on the remote storage are not deleted.")
                        .foregroundStyle(.secondary)
                    Button(role: .destructive, action: onConfirm) {
                        Text("Disconnect")
                            .frame(maxWidth: .infinity, minHeight: 44)
                    }
                    .buttonStyle(.borderedProminent)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding()
            }
            .navigationTitle("Disconnect")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel", action: onCancel)
                }
            }
        }
        .presentationDetents([.medium, .large])
    }
}
