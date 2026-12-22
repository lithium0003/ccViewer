import SwiftUI
import RemoteCloud
internal import AuthenticationServices

struct ManageLocationsUIView: View {
    @Environment(\.webAuthenticationSession) private var webAuthenticationSession
    @ObservedObject var locations: LocationListModel
    @Binding var env: UserEnvObject
    @State private var editingLocation: LocationDetails?
    @State private var reauthResult: ReauthResult?

    var body: some View {
        List {
            Section {
                ForEach(locations.preferences.order, id: \.self) { name in
                    if let location = locations.details[name] {
                        row(location)
                            .padding(.vertical, 4)
                    }
                }
                .onMove(perform: locations.move)
                .moveDisabled(locations.isSaving || locations.isLoading)
            } header: {
                Text("Locations")
            } footer: {
                Text("Hide keeps a location connected, so encrypted folders inside it keep working. Disconnect removes the location and its encrypted folders from this device without deleting remote files. Drag rows to reorder, including hidden locations. Local is always visible.")
            }
        }
        // always-on drag handles, without delete controls: there is no onDelete
        .environment(\.editMode, .constant(.active))
        .overlay {
            if locations.isLoading { ProgressView() }
        }
        .sheet(item: $editingLocation) { location in
            EditLocationSheet(location: location, locations: locations) { name in
                // the sign-in page is pushed on the navigation stack, which the sheet covers
                editingLocation = nil
                Task {
                    reauthResult = await signInAgain(storage: name, env: env, webAuthenticationSession: webAuthenticationSession)
                    await locations.refresh()
                }
            }
        }
        .reauthAlert($reauthResult)
        .task { await locations.refresh() }
    }

    @ViewBuilder
    private func row(_ location: LocationDetails) -> some View {
        let name = location.name
        if LocationPreferences.isLocal(name) {
            VStack(alignment: .leading, spacing: 8) {
                LocationRowLabel(location: location)
                Text("Always visible")
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
            }
        } else {
            let isVisible = locations.preferences.visible.contains(name)
            HStack(spacing: 8) {
                LocationRowLabel(location: location)
                    .opacity(isVisible ? 1 : 0.6)
                Button {
                    editingLocation = location
                } label: {
                    Image(systemName: "square.and.pencil")
                        .frame(minWidth: 44, minHeight: 44)
                }
                .accessibilityLabel(Text("Edit \(name)"))
                Button {
                    locations.setVisible(name, !isVisible)
                } label: {
                    Image(systemName: isVisible ? "eye" : "eye.slash")
                        .foregroundStyle(isVisible ? AnyShapeStyle(.tint) : AnyShapeStyle(.secondary))
                        .frame(minWidth: 44, minHeight: 44)
                }
                .accessibilityLabel(isVisible ? Text("Hide \(name)") : Text("Show \(name)"))
                .accessibilityValue(isVisible ? Text("Visible in Browse") : Text("Hidden from Browse"))
                .disabled(locations.isSaving || locations.isLoading)
                Button(role: .destructive) {
                    locations.requestDisconnect(for: name)
                } label: {
                    Image(systemName: "xmark.circle")
                        .frame(minWidth: 44, minHeight: 44)
                }
                .accessibilityLabel(Text("Disconnect \(name)"))
                .disabled(locations.isSaving)
            }
            .buttonStyle(.borderless)
        }
    }
}

/// Renames a location and changes how it connects.
struct EditLocationSheet: View {
    @Environment(\.dismiss) private var dismiss
    let location: LocationDetails
    @ObservedObject var locations: LocationListModel
    /// Closes the sheet and signs in again to the named location on the navigation stack.
    let signInAgain: (String) -> Void

    @State private var currentName: String
    @State private var newName: String
    @State private var nameError: String?
    @State private var renaming = false

    @State private var pass = ""
    @State private var salt = ""
    @State private var carotFilenameEncryption = false
    @State private var carotHeader = carotHeaders[0]
    @State private var rcloneFilenameEncryption = rcloneFilenameModes[0]
    @State private var rcloneSuffix = ".bin"
    @State private var rcloneEncoding = rcloneEncodings[0]
    @State private var gocryptfsFilenameEncryption = true
    @State private var credentialsError: String?
    @State private var credentialsSaved = false
    @State private var updatingCredentials = false

    @State private var smbHost = ""
    @State private var smbUser = ""
    @State private var smbPass = ""
    @State private var smbShowPass = false
    @State private var smbRootPath = ""
    @State private var smbOriginal: (host: String, user: String, pass: String, rootPath: String)?
    @State private var smbError: String?
    @State private var savingSMB = false

    init(location: LocationDetails, locations: LocationListModel, signInAgain: @escaping (String) -> Void) {
        self.location = location
        self.locations = locations
        self.signInAgain = signInAgain
        _currentName = State(initialValue: location.name)
        _newName = State(initialValue: location.name)
    }

    private var nameValidation: Result<String, LocationNameError> {
        if normalizeLocationName(newName) == currentName { return .success(currentName) }
        return validateLocationName(newName, existingNames: locations.preferences.order.filter { $0 != currentName })
    }

    private var nameChanged: Bool {
        normalizeLocationName(newName) != currentName
    }

    private var encryptedFormat: EncryptedFolderFormat? {
        EncryptedFolderFormat.allCases.first { $0.cloudStorage == location.provider }
    }

    private var smbChanged: Bool {
        guard location.provider == .Samba, let orig = smbOriginal else { return false }
        return smbHost != orig.host || smbUser != orig.user || smbPass != orig.pass || smbRootPath != orig.rootPath
    }

    var body: some View {
        NavigationStack {
            Form {
                nameSection
                if location.provider == .Samba {
                    smbSections
                } else if let format = encryptedFormat {
                    credentialsSections(format)
                } else if let title = connectionActionTitle {
                    Section("Connection") {
                        Button(title) { signInAgain(currentName) }
                            .frame(minHeight: 44)
                    }
                }
            }
            .navigationTitle(currentName)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button(location.provider == .Samba ? "Save" : "Done") {
                        Task {
                            if await saveAll() { dismiss() }
                        }
                    }
                    .disabled(renaming || savingSMB || (nameChanged && (try? nameValidation.get()) == nil) || (location.provider == .Samba && smbHost.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty))
                }
            }
            .task {
                guard smbOriginal == nil else { return }
                if location.provider == .Samba, let smb = await CloudFactory.shared.storageList.get(currentName) as? SambaStorage {
                    let s = await smb.currentSettings()
                    smbHost = s.host
                    smbUser = s.user
                    smbPass = s.pass
                    smbRootPath = s.rootPath
                    smbOriginal = s
                }
            }
        }
    }

    private func saveAll() async -> Bool {
        if location.provider == .Samba, smbChanged {
            guard await saveSMB() else { return false }
        }
        return await saveName()
    }

    private func saveSMB() async -> Bool {
        guard !savingSMB else { return false }
        savingSMB = true
        smbError = nil
        defer { savingSMB = false }
        guard let smb = await CloudFactory.shared.storageList.get(currentName) as? SambaStorage else {
            smbError = "Location is no longer connected."
            return false
        }
        if let err = await smb.updateSettings(host: smbHost, user: smbUser, pass: smbPass, rootPath: smbRootPath) {
            smbError = err
            return false
        }
        smbOriginal = (smbHost, smbUser, smbPass, smbRootPath)
        await locations.refresh()
        return true
    }

    @ViewBuilder
    private var smbSections: some View {
        Section("Authentication") {
            TextField("Host", text: $smbHost)
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
                .onChange(of: smbHost) { smbError = nil }
                .frame(minHeight: 44)
            TextField("Username (Optional)", text: $smbUser)
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
                .onChange(of: smbUser) { smbError = nil }
                .frame(minHeight: 44)
            HStack {
                if smbShowPass {
                    TextField("Password (Optional)", text: $smbPass)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                } else {
                    SecureField("Password (Optional)", text: $smbPass)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                }
                Button {
                    smbShowPass.toggle()
                } label: {
                    Image(systemName: smbShowPass ? "eye.slash" : "eye")
                        .frame(minWidth: 44, minHeight: 44)
                }
                .buttonStyle(.borderless)
            }
            .onChange(of: smbPass) { smbError = nil }
            .frame(minHeight: 44)
        }
        if let smbError {
            Section {
                Text(verbatim: smbError)
                    .foregroundStyle(.red)
            }
        }
        Section("Folder") {
            HStack {
                Text("Selected")
                    .foregroundStyle(.secondary)
                Spacer()
                Text(verbatim: smbRootPath.isEmpty ? "/" : "/\(smbRootPath)")
                    .font(.body.monospaced())
                    .lineLimit(1)
                    .truncationMode(.middle)
            }
            .frame(minHeight: 44)
            NavigationLink("Select folder") {
                SambaFolderBrowserView(
                    host: smbHost,
                    user: smbUser,
                    pass: smbPass,
                    initialPath: smbRootPath
                ) { chosen in
                    smbRootPath = chosen
                    smbError = nil
                }
            }
            .disabled(smbHost.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || savingSMB)
            .frame(minHeight: 44)
        }
    }

    private var connectionActionTitle: LocalizedStringKey? {
        switch location.provider {
        case .Files:
            "Change folder"
        case .WebDAV, .Samba, .S3, .sftp:
            "Update server settings"
        case .GoogleDrive, .DropBox, .OneDrive, .pCloud, .Drime, .Filen:
            "Sign in again"
        default:
            nil
        }
    }

    private var nameSection: some View {
        Section {
            TextField("Location name", text: $newName)
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
                .submitLabel(.done)
                .onSubmit {
                    if location.provider != .Samba {
                        Task { await saveName() }
                    }
                }
                .onChange(of: newName) { nameError = nil }
                .frame(minHeight: 44)
            if location.provider != .Samba {
                Button("Save name") { Task { await saveName() } }
                    .frame(minHeight: 44)
                    .disabled(renaming || !nameChanged || (try? nameValidation.get()) == nil)
            }
        } header: {
            Text("Name")
        } footer: {
            if let nameError {
                Text(verbatim: nameError).foregroundStyle(.red)
            } else if case let .failure(error) = nameValidation {
                Text(validationMessage(error)).foregroundStyle(.red)
            }
        }
    }

    @discardableResult
    private func saveName() async -> Bool {
        guard nameChanged, !renaming else { return !nameChanged }
        renaming = true
        defer { renaming = false }
        do {
            currentName = try await locations.rename(currentName, to: newName)
            newName = currentName
            return true
        } catch {
            nameError = error.localizedDescription
            return false
        }
    }

    @ViewBuilder
    private func credentialsSections(_ format: EncryptedFolderFormat) -> some View {
        Section {
            SecureField("Password", text: $pass)
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
                .onChange(of: pass) { credentialsSaved = false }
                .frame(minHeight: 44)
        } header: {
            Text("Credentials")
        }
        switch format {
        case .carotDAV:
            Section("Filename options") {
                Toggle("Encrypt filename", isOn: $carotFilenameEncryption)
                    .frame(minHeight: 44)
                Picker("Prefix for filename", selection: $carotHeader) {
                    ForEach(carotHeaders, id: \.self) { Text(verbatim: $0) }
                }
                .frame(minHeight: 44)
                .disabled(!carotFilenameEncryption)
            }
        case .rclone:
            Section {
                SecureField("salt", text: $salt)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                    .frame(minHeight: 44)
            } header: {
                Text("Password2")
            } footer: {
                Text("Leave empty if the remote has no password2.")
            }
            Section("Filename options") {
                Picker("Filename encrypt mode", selection: $rcloneFilenameEncryption) {
                    ForEach(rcloneFilenameModes, id: \.self) { Text(verbatim: $0) }
                }
                .frame(minHeight: 44)
                if rcloneFilenameEncryption == "off" {
                    TextField("Filename suffix", text: $rcloneSuffix)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                        .frame(minHeight: 44)
                }
                if rcloneFilenameEncryption == "standard" {
                    Picker("Filename encoding", selection: $rcloneEncoding) {
                        ForEach(rcloneEncodings, id: \.self) { Text(verbatim: $0) }
                    }
                    .frame(minHeight: 44)
                }
            }
        case .cryptomator:
            EmptyView()
        case .gocryptfs:
            Section {
                Toggle("Filename encryption", isOn: $gocryptfsFilenameEncryption)
                    .frame(minHeight: 44)
            } header: {
                Text("Filename options")
            } footer: {
                Text("Must match how the folder was created.")
            }
        }
        Section {
            Button {
                updateCredentials(format)
            } label: {
                if updatingCredentials {
                    ProgressView()
                } else {
                    Text("Update credentials")
                }
            }
            .frame(minHeight: 44)
            .disabled(pass.isEmpty || updatingCredentials)
        } footer: {
            if let credentialsError {
                Text(verbatim: credentialsError).foregroundStyle(.red)
            } else if credentialsSaved {
                Text("Credentials updated.")
            }
        }
    }

    private func config(_ format: EncryptedFolderFormat) -> EncryptedFolderConfig {
        switch format {
        case .carotDAV:
            .carotDAV(password: pass, filenameEncryption: carotFilenameEncryption, header: carotHeader)
        case .rclone:
            .rclone(password: pass, salt: salt, filenameEncryption: rcloneFilenameEncryption, suffix: rcloneSuffix, filenameEncoding: rcloneEncoding)
        case .cryptomator:
            .cryptomator(password: pass)
        case .gocryptfs:
            .gocryptfs(password: pass, filenameEncryption: gocryptfsFilenameEncryption)
        }
    }

    private func updateCredentials(_ format: EncryptedFolderFormat) {
        let config = config(format)
        let name = currentName
        updatingCredentials = true
        credentialsError = nil
        Task {
            defer { updatingCredentials = false }
            do {
                try await CloudFactory.shared.updateEncryptedFolder(name, config: config)
                credentialsSaved = true
            } catch {
                credentialsError = (error as? EncryptedFolderValidationError)?.message ?? error.localizedDescription
            }
        }
    }
}
