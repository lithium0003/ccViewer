//
//  EncryptedFolderSetupUIView.swift
//  CryptCloudViewer
//

import SwiftUI
import RemoteCloud
internal import UniformTypeIdentifiers

enum EncryptedFolderStep: Equatable {
    case configure
    case review
}

private enum OpenPhase: Equatable {
    case idle
    case opening(UUID)
    case failed(String)
}

private struct BackingFolder: Equatable {
    let storage: String
    let fileId: String
    let displayPath: String
}

private let carotHeaders = ["^_", ":D", ";)", "T-T", "orz", "ノシ", "（´・ω・）"]
private let rcloneFilenameModes = ["standard", "obfuscation", "off"]
private let rcloneEncodings = ["base32", "base64", "base32768"]

struct EncryptedFolderSetupUIView: View {
    @Binding var env: UserEnvObject
    @ScaledMetric private var iconSize: CGFloat = 32

    @State private var step = EncryptedFolderStep.configure
    @State private var locations: [String] = []
    @State private var selectedStorage: String?
    @State private var backing: BackingFolder?

    @State private var format: EncryptedFolderFormat?
    @State private var createVault = false
    @State private var pass = ""
    @State private var showPass = false
    @State private var confirmPass = ""
    @State private var showConfirmPass = false
    @State private var salt = ""
    @State private var showSalt = false
    @State private var carotFilenameEncryption = false
    @State private var carotHeader = carotHeaders[0]
    @State private var rcloneFilenameEncryption = rcloneFilenameModes[0]
    @State private var rcloneSuffix = ".bin"
    @State private var rcloneEncoding = rcloneEncodings[0]
    @State private var gocryptfsFilenameEncryption = true

    @State private var importingConfig = false
    @State private var configBox: Data?
    @State private var configPassword = ""
    @State private var askConfigPassword = false
    @State private var configRemotes: [RcloneCryptRemote] = []
    @State private var chooseRemote = false
    @State private var importMessage: LocalizedStringKey?

    @State private var name = ""
    @State private var suggestedName = ""
    @State private var existingNames: [String] = []
    @State private var phase = OpenPhase.idle

    private var isCreatingVault: Bool {
        createVault && (format?.supportsVaultCreation == true)
    }

    private var config: EncryptedFolderConfig? {
        guard let format, !pass.isEmpty else { return nil }
        if isCreatingVault, pass != confirmPass { return nil }
        return switch format {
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

    private var opening: Bool {
        if case .opening = phase { true } else { false }
    }

    var body: some View {
        Form {
            switch step {
            case .configure:
                configureStep
            case .review:
                reviewStep
            }
        }
        .navigationTitle(isCreatingVault ? "Create encrypted folder" : "Open encrypted folder")
        .toolbar {
            ToolbarItem(placement: .cancellationAction) {
                Button("Cancel", role: .cancel) {
                    cancel()
                }
            }
        }
        .task {
            await loadLocations()
        }
        .onChange(of: env.connectedLocation, initial: true) {
            guard let newName = env.connectedLocation else { return }
            env.connectedLocation = nil
            selectedStorage = newName
            backing = nil
            Task { await loadLocations() }
        }
        .onDisappear {
            // left the setup while opening: the late result must not navigate
            if opening, !env.path.contains(.encryptedFolder) {
                phase = .idle
            }
        }
        .fileImporter(isPresented: $importingConfig, allowedContentTypes: [UTType(filenameExtension: "conf") ?? .data]) { result in
            if case let .success(url) = result {
                importConfig(url: url)
            }
        }
        .alert("Encrypted config file", isPresented: $askConfigPassword) {
            SecureField("Config password", text: $configPassword)
            Button("Cancel", role: .cancel) {
                configPassword = ""
            }
            Button("OK") {
                guard let configBox, let plain = RcloneConfigFile.decrypt(box: configBox, configPassword: configPassword) else {
                    importMessage = "The config file could not be decrypted. Check its password."
                    configPassword = ""
                    return
                }
                configPassword = ""
                showRemotes(RcloneConfigFile.cryptRemotes(plain))
            }
        } message: {
            Text("Enter the password of this rclone config file.")
        }
        .confirmationDialog("Choose a crypt remote", isPresented: $chooseRemote, titleVisibility: .visible) {
            ForEach(configRemotes, id: \.name) { remote in
                Button(remote.name) {
                    apply(remote)
                }
            }
            Button("Cancel", role: .cancel) {}
        }
    }

    // MARK: - Step 1

    @ViewBuilder
    private var configureStep: some View {
        Section {
            ForEach(locations, id: \.self) { location in
                Button {
                    chooseFolder(on: location)
                } label: {
                    HStack(spacing: 12) {
                        Image(systemName: ItemKind.folder.symbolName)
                            .font(.title3)
                            .foregroundStyle(ItemKind.folder.tintColor)
                            .frame(width: iconSize, height: iconSize)
                            .accessibilityHidden(true)
                        Text(verbatim: location)
                        Spacer(minLength: 0)
                        if selectedStorage == location {
                            Image(systemName: "checkmark")
                                .foregroundStyle(.tint)
                                .accessibilityHidden(true)
                        }
                    }
                    .frame(minHeight: 44)
                    .contentShape(Rectangle())
                }
                .foregroundStyle(.primary)
                .accessibilityAddTraits(selectedStorage == location ? .isSelected : [])
                .accessibilityHint(Text("Choose the encrypted folder on this location."))
            }
            Button {
                env.path.append(.connectBacking)
            } label: {
                Label("Connect a new location", systemImage: "plus")
                    .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
            }
        } header: {
            Text("Step 1 of 2: Location")
        } footer: {
            Text("The encrypted folder must be inside a connected location. Choose one above, or connect a new one.")
        }
        if let selectedStorage {
            Section {
                if let backing, backing.storage == selectedStorage {
                    pathRow(title: "Encrypted folder", value: backing.displayPath)
                }
                Button("Choose folder") {
                    chooseFolder(on: selectedStorage)
                }
                .frame(minHeight: 44)
            }
        }
        Section {
            ForEach(EncryptedFolderFormat.allCases) { candidate in
                Button {
                    format = candidate
                } label: {
                    HStack(spacing: 12) {
                        if let image = CloudFactory.shared.getIcon(service: candidate.cloudStorage) {
                            Image(uiImage: image)
                                .resizable()
                                .scaledToFit()
                                .frame(width: iconSize, height: iconSize)
                                .accessibilityHidden(true)
                        }
                        Text(verbatim: candidate.displayName)
                        Spacer(minLength: 0)
                        if format == candidate {
                            Image(systemName: "checkmark")
                                .foregroundStyle(.tint)
                                .accessibilityHidden(true)
                        }
                    }
                    .frame(minHeight: 44)
                    .contentShape(Rectangle())
                }
                .foregroundStyle(.primary)
                .accessibilityAddTraits(format == candidate ? .isSelected : [])
            }
        } header: {
            Text("Encryption format")
        }
        if let format {
            if format.supportsVaultCreation {
                Section {
                    Picker("Mode", selection: $createVault) {
                        Text("Open existing").tag(false)
                        Text("Create new").tag(true)
                    }
                    .pickerStyle(.segmented)
                } footer: {
                    if isCreatingVault {
                        Text("Creates a new \(format.displayName) vault in the chosen empty folder.")
                    } else {
                        Text("Opens an existing \(format.displayName) vault.")
                    }
                }
            }
            if format == .rclone {
                Section {
                    Button("Load config from file") {
                        importingConfig = true
                    }
                    .frame(minHeight: 44)
                } footer: {
                    if let importMessage {
                        Label(importMessage, systemImage: "exclamationmark.circle")
                            .foregroundStyle(.red)
                    } else {
                        Text("Fills in the settings of a crypt remote from rclone.conf.")
                    }
                }
            }
            Section {
                secretField("password", text: $pass, shown: $showPass)
                if isCreatingVault {
                    secretField("Confirm password", text: $confirmPass, shown: $showConfirmPass)
                }
                if format == .rclone || isCreatingVault {
                    Button("Generate random password") {
                        if let secret = randomSecret() {
                            pass = secret
                            if isCreatingVault {
                                confirmPass = secret
                            }
                        }
                    }
                    .frame(minHeight: 44)
                }
            } header: {
                Text("Password")
            } footer: {
                if pass.isEmpty {
                    Label("Enter the password of this folder.", systemImage: "exclamationmark.circle")
                        .foregroundStyle(.red)
                } else if isCreatingVault, pass != confirmPass {
                    Label("Passwords do not match.", systemImage: "exclamationmark.circle")
                        .foregroundStyle(.red)
                }
            }
            options(for: format)
        }
        Section {
            Button {
                if suggestedName.isEmpty || name == suggestedName, let format {
                    suggestedName = suggestedLocationName(base: format.displayName, existingNames: existingNames)
                    name = suggestedName
                }
                step = .review
            } label: {
                Text("Next")
                    .font(.headline)
                    .frame(maxWidth: .infinity, minHeight: 44)
            }
            .buttonStyle(.borderedProminent)
            .controlSize(.large)
            .disabled(backing == nil || config == nil)
            .listRowInsets(EdgeInsets())
            .listRowBackground(Color.clear)
        }
    }

    @ViewBuilder
    private func options(for format: EncryptedFolderFormat) -> some View {
        switch format {
        case .carotDAV:
            Section("Filename options") {
                Toggle("Encrypt filename", isOn: $carotFilenameEncryption)
                    .frame(minHeight: 44)
                Picker("Prefix for filename", selection: $carotHeader) {
                    ForEach(carotHeaders, id: \.self) { header in
                        Text(verbatim: header)
                    }
                }
                .frame(minHeight: 44)
                .disabled(!carotFilenameEncryption)
            }
        case .rclone:
            Section {
                secretField("salt", text: $salt, shown: $showSalt)
                Button("Generate random salt") {
                    salt = randomSecret() ?? salt
                }
                .frame(minHeight: 44)
            } header: {
                Text("Password2")
            } footer: {
                Text("Leave empty if the remote has no password2.")
            }
            Section("Filename options") {
                Picker("Filename encrypt mode", selection: $rcloneFilenameEncryption) {
                    ForEach(rcloneFilenameModes, id: \.self) { mode in
                        Text(verbatim: mode)
                    }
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
                        ForEach(rcloneEncodings, id: \.self) { encoding in
                            Text(verbatim: encoding)
                        }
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
                if isCreatingVault {
                    Text("Encrypts file and folder names in the new vault.")
                } else {
                    Text("Must match how the folder was created.")
                }
            }
        }
    }

    // MARK: - Step 2

    @ViewBuilder
    private var reviewStep: some View {
        let validation = validateLocationName(name, existingNames: existingNames)
        Section {
            if let backing {
                pathRow(title: "Encrypted folder", value: backing.displayPath)
            }
            if let format {
                pathRow(title: "Encryption format", value: format.displayName)
            }
            if isCreatingVault {
                pathRow(title: "Action", value: String(localized: "Create new vault"))
            }
        } header: {
            Text("Step 2 of 2: Review")
        }
        Section {
            TextField("Location name", text: $name)
                .frame(minHeight: 44)
                .submitLabel(.go)
                .onSubmit { open() }
                .disabled(opening)
        } header: {
            Text("Name")
        } footer: {
            if case let .failure(error) = validation {
                Label(validationMessage(error), systemImage: "exclamationmark.circle")
                    .foregroundStyle(.red)
            }
        }
        if case let .failed(message) = phase {
            Section {
                Label(message, systemImage: "exclamationmark.triangle")
                    .foregroundStyle(.red)
            }
        }
        Section {
            if opening {
                HStack(spacing: 12) {
                    ProgressView()
                    Text(isCreatingVault ? "Creating..." : "Opening...")
                }
                .frame(minHeight: 44)
                .accessibilityElement(children: .combine)
            } else {
                VStack(spacing: 12) {
                    Button {
                        open()
                    } label: {
                        Text(isCreatingVault ? "Create encrypted folder" : "Open encrypted folder")
                            .font(.headline)
                            .frame(maxWidth: .infinity, minHeight: 44)
                    }
                    .buttonStyle(.borderedProminent)
                    .controlSize(.large)
                    .disabled((try? validation.get()) == nil || config == nil || backing == nil)
                    Button {
                        phase = .idle
                        step = .configure
                    } label: {
                        Text("Back")
                            .frame(maxWidth: .infinity, minHeight: 44)
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.large)
                }
                .listRowInsets(EdgeInsets())
                .listRowBackground(Color.clear)
            }
        }
    }

    // MARK: - Parts

    private func pathRow(title: LocalizedStringKey, value: String) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(title)
                .font(.caption)
                .foregroundStyle(.secondary)
            Text(verbatim: value)
                .font(.body)
        }
        .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
        .accessibilityElement(children: .combine)
    }

    private func secretField(_ title: LocalizedStringKey, text: Binding<String>, shown: Binding<Bool>) -> some View {
        HStack {
            Group {
                if shown.wrappedValue {
                    TextField(title, text: text)
                } else {
                    SecureField(title, text: text)
                }
            }
            .textInputAutocapitalization(.never)
            .autocorrectionDisabled()
            Button {
                shown.wrappedValue.toggle()
            } label: {
                Image(systemName: shown.wrappedValue ? "eye.slash" : "eye")
                    .frame(minWidth: 44, minHeight: 44)
            }
            .buttonStyle(.borderless)
            .accessibilityLabel(shown.wrappedValue ? Text("Hide") : Text("Show"))
        }
        .frame(minHeight: 44)
    }

    // MARK: - Actions

    private func loadLocations() async {
        let storages = await CloudFactory.shared.selectableStorages().filter { !($0.value is ChildStorage) }
        locations = storages.keys.sorted()
        existingNames = await CloudFactory.shared.storages()
    }

    private func chooseFolder(on storage: String) {
        selectedStorage = storage
        Task {
            env.storage = nil
            env.fileid = nil
            let ok = await withCheckedContinuation { continuation in
                env.continuation = continuation
                env.path.append(HomePath.select(storage: storage, fileid: ""))
            }
            env.continuation = nil
            defer {
                env.storage = nil
                env.fileid = nil
            }
            guard ok, let chosenStorage = env.storage, let fileId = env.fileid else { return }
            let path = fileId == "" ? nil : await CloudFactory.shared.data.getData(storage: chosenStorage, fileId: fileId)?.path
            backing = BackingFolder(storage: chosenStorage, fileId: fileId, displayPath: formatFolderDisplayPath(storage: chosenStorage, path: path))
        }
    }

    private func randomSecret() -> String? {
        var data = Data(count: 16)
        let status = data.withUnsafeMutableBytes { SecRandomCopyBytes(kSecRandomDefault, 16, $0.baseAddress!) }
        guard status == errSecSuccess else { return nil }
        return data.base64EncodedString().replacing("+", with: "-").replacing("/", with: "_").replacing("=", with: "")
    }

    private func importConfig(url: URL) {
        importMessage = nil
        guard url.startAccessingSecurityScopedResource() else { return }
        defer { url.stopAccessingSecurityScopedResource() }
        guard let text = try? String(contentsOf: url, encoding: .utf8) else {
            importMessage = "The config file could not be read."
            return
        }
        if RcloneConfigFile.isEncrypted(text) {
            guard let box = RcloneConfigFile.encryptedBox(text) else {
                importMessage = "The config file could not be read."
                return
            }
            configBox = box
            askConfigPassword = true
            return
        }
        showRemotes(RcloneConfigFile.cryptRemotes(text))
    }

    private func showRemotes(_ remotes: [RcloneCryptRemote]) {
        guard !remotes.isEmpty else {
            importMessage = "The config file has no crypt remote."
            return
        }
        importMessage = nil
        configRemotes = remotes
        chooseRemote = true
    }

    private func apply(_ remote: RcloneCryptRemote) {
        pass = remote.pass
        salt = remote.salt
        rcloneFilenameEncryption = remote.filenameEncryption
        rcloneSuffix = remote.suffix
        rcloneEncoding = remote.filenameEncoding
    }

    private func cancel() {
        // an opening in progress sees the changed phase and removes what it made
        phase = .idle
        if let index = env.path.lastIndex(of: .encryptedFolder) {
            env.path.removeSubrange(index...)
        }
    }

    private func open() {
        if opening { return }
        guard case let .success(tagname) = validateLocationName(name, existingNames: existingNames), let backing, let config else { return }
        let creating = isCreatingVault
        let current = UUID()
        phase = .opening(current)
        Task {
            let storage: RemoteStorage
            do {
                storage = try await CloudFactory.shared.createNewStorage(service: config.format.cloudStorage, tagname: tagname)
            } catch {
                // the name was taken meanwhile: the refreshed names show why
                existingNames = await CloudFactory.shared.storages()
                if phase == .opening(current) {
                    phase = .idle
                }
                return
            }
            do {
                guard phase == .opening(current), let child = storage as? ChildStorage else {
                    throw CancellationError()
                }
                if creating {
                    try await child.createNew(backingStorage: backing.storage, backingFileId: backing.fileId, config: config)
                } else {
                    try await child.configureExisting(backingStorage: backing.storage, backingFileId: backing.fileId, config: config)
                }
                guard phase == .opening(current) else {
                    throw CancellationError()
                }
            } catch {
                await CloudFactory.shared.cleanupUnfinishedSetup(tagname: tagname, instance: storage)
                existingNames = await CloudFactory.shared.storages()
                if phase == .opening(current) {
                    phase = .failed((error as? EncryptedFolderValidationError)?.message ?? error.localizedDescription)
                }
                return
            }
            await storage.list(fileId: "")
            phase = .idle
            env.path = [HomePath.items(storage: tagname, fileid: "")]
        }
    }
}

#Preview {
    @Previewable @State var env = UserEnvObject()
    NavigationStack {
        EncryptedFolderSetupUIView(env: $env)
    }
}
