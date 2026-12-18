import SwiftUI
import RemoteCloud

struct ManageLocationsUIView: View {
    @ObservedObject var locations: LocationListModel

    var body: some View {
        List {
            Section {
                ForEach(locations.preferences.order, id: \.self) { name in
                    if let location = locations.details[name] {
                        VStack(alignment: .leading, spacing: 8) {
                            if LocationPreferences.isLocal(name) {
                                LocationRowLabel(location: location)
                                Text("Always visible")
                                    .font(.subheadline)
                                    .foregroundStyle(.secondary)
                            } else {
                                Toggle(isOn: Binding(
                                    get: { locations.preferences.visible.contains(name) },
                                    set: { locations.setVisible(name, $0) }
                                )) {
                                    LocationRowLabel(location: location)
                                }
                                .accessibilityHint(Text("Show or hide this location in Browse."))
                                .disabled(locations.isSaving || locations.isLoading)
                                Button(role: .destructive) {
                                    locations.requestDisconnect(for: name)
                                } label: {
                                    Label("Disconnect", systemImage: "xmark.circle")
                                        .frame(minWidth: 44, minHeight: 44)
                                }
                                .buttonStyle(.borderless)
                                .accessibilityLabel(Text("Disconnect \(name)"))
                                .disabled(locations.isSaving)
                            }
                        }
                        .padding(.vertical, 4)
                    }
                }
                .onMove(perform: locations.move)
                .moveDisabled(locations.isSaving || locations.isLoading)
            } header: {
                Text("Locations")
            } footer: {
                Text("Hide keeps a location connected, so encrypted folders inside it keep working. Disconnect removes the location and its encrypted folders from this device without deleting remote files. Use Edit to reorder, including hidden locations. Local is always visible.")
            }
        }
        .toolbar {
            ToolbarItem(placement: .primaryAction) {
                EditButton()
                    .frame(minWidth: 44, minHeight: 44)
                    .disabled(locations.isSaving || locations.isLoading)
            }
        }
        .overlay {
            if locations.isLoading { ProgressView() }
        }
        .task { await locations.refresh() }
    }
}
