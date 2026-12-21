//
//  NewStorageUIView.swift
//  CryptCloudViewer
//
//  Created by rei9 on 2025/10/22.
//

import SwiftUI
import RemoteCloud
internal import AuthenticationServices

enum AddLocationPhase: Equatable {
    case choosingProvider
    case configuring(CloudStorages)
    case connecting(CloudStorages)
    case failed(CloudStorages, String)
}

private struct ProviderGroup: Identifiable {
    let title: LocalizedStringKey
    let footer: LocalizedStringKey?
    let services: [CloudStorages]
    var id: [CloudStorages] { services }
}

private var providerGroups: [ProviderGroup] { [
    ProviderGroup(title: "Cloud accounts", footer: nil, services: [.DropBox, .GoogleDrive, .OneDrive, .pCloud, .Drime, .Filen]),
    ProviderGroup(title: "Servers", footer: nil, services: [.WebDAV, .Samba, .S3, .sftp]),
    ProviderGroup(title: "Files", footer: nil, services: [.Files]),
] }

private func providerSubtitle(_ service: CloudStorages) -> LocalizedStringKey {
    switch service {
    case .DropBox, .GoogleDrive, .OneDrive, .pCloud, .Drime, .Filen:
        "Sign in to your \(CloudFactory.getServiceDisplayName(service: service)) account."
    case .WebDAV:
        "Connect to a WebDAV server."
    case .Samba:
        "Connect to an SMB file share."
    case .S3:
        "Connect to an S3-compatible bucket."
    case .sftp:
        "Connect to an SFTP server."
    case .Files:
        "Use a folder from the Files app."
    // encrypted folders open through EncryptedFolderSetupUIView
    case .CryptCarotDAV, .CryptRclone, .Cryptomator, .CryptGocryptfs, .Local:
        ""
    }
}

func validationMessage(_ error: LocationNameError) -> LocalizedStringKey {
    switch error {
    case .empty:
        "Enter a name for this location."
    case .reservedLocal:
        "\"Local\" is reserved. Choose another name."
    case let .duplicate(existing):
        "A location named \"\(existing)\" already exists. Choose another name."
    }
}

struct NewStorageUIView: View {
    @Environment(\.webAuthenticationSession) private var webAuthenticationSession
    @Binding var env: UserEnvObject
    /// Set while connecting the location an encrypted folder lives in: gets the new location's name instead of opening it.
    var onConnected: ((String) -> Void)? = nil
    @ScaledMetric private var iconSize: CGFloat = 32

    private var route: HomePath { onConnected == nil ? .storage : .connectBacking }

    @State var phase = AddLocationPhase.choosingProvider
    @State var name = ""
    @State var existingNames: [String] = []
    /// The running setup. Cleared by cancel, so a late result of it is ignored.
    @State var attempt: UUID?
    @State var pass = false
    /// The storage this view created, removed again unless its setup finishes
    @State var created: (name: String, storage: RemoteStorage)?

    var body: some View {
        Group {
            switch phase {
            case .choosingProvider:
                providerList
            case let .configuring(service), let .connecting(service), let .failed(service, _):
                configureForm(service)
            }
        }
        .navigationTitle("Add location")
        .task {
            existingNames = await CloudFactory.shared.storages()
        }
        .onDisappear {
            guard let created, !pass else { return }
            if env.path.contains(route) {
                return
            }
            attempt = nil
            Task {
                await CloudFactory.shared.cleanupUnfinishedSetup(tagname: created.name, instance: created.storage)
            }
        }
    }

    private var providerList: some View {
        List {
            if onConnected == nil {
                Section {
                    NavigationLink(value: HomePath.encryptedFolder) {
                        HStack(spacing: 12) {
                            Image(systemName: "lock.rectangle.stack")
                                .font(.title2)
                                .frame(width: iconSize, height: iconSize)
                                .accessibilityHidden(true)
                            VStack(alignment: .leading, spacing: 2) {
                                Text("Open encrypted folder")
                                    .font(.body)
                                Text("CarotDAV, CryptRclone, Cryptomator or gocryptfs")
                                    .font(.subheadline)
                                    .foregroundStyle(.secondary)
                            }
                        }
                        .frame(minHeight: 44)
                        .accessibilityElement(children: .combine)
                    }
                } header: {
                    Text("Encrypted folder")
                } footer: {
                    Text("Opens an encrypted folder inside a location you already connected, or one you connect during setup.")
                }
            }
            ForEach(providerGroups) { group in
                Section {
                    ForEach(group.services) { service in
                        Button {
                            name = suggestedLocationName(base: CloudFactory.getServiceDisplayName(service: service), existingNames: existingNames)
                            phase = .configuring(service)
                        } label: {
                            providerRow(service)
                        }
                        .foregroundStyle(.primary)
                    }
                } header: {
                    Text(group.title)
                } footer: {
                    if let footer = group.footer {
                        Text(footer)
                    }
                }
            }
        }
    }

    private func providerRow(_ service: CloudStorages) -> some View {
        HStack(spacing: 12) {
            if let image = CloudFactory.shared.getIcon(service: service) {
                Image(uiImage: image)
                    .resizable()
                    .scaledToFit()
                    .frame(width: iconSize, height: iconSize)
                    .accessibilityHidden(true)
            }
            VStack(alignment: .leading, spacing: 2) {
                Text(verbatim: CloudFactory.getServiceDisplayName(service: service))
                    .font(.body)
                Text(providerSubtitle(service))
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
            }
            Spacer(minLength: 0)
        }
        .frame(minHeight: 44)
        .contentShape(Rectangle())
        .accessibilityElement(children: .combine)
    }

    private func configureForm(_ service: CloudStorages) -> some View {
        let validation = validateLocationName(name, existingNames: existingNames)
        let connecting = if case .connecting = phase { true } else { false }
        return Form {
            Section {
                TextField("Location name", text: $name)
                    .frame(minHeight: 44)
                    .submitLabel(.go)
                    .onSubmit { connect(service) }
                    .disabled(connecting)
            } header: {
                Text("Name")
            } footer: {
                if case let .failure(error) = validation {
                    Label(validationMessage(error), systemImage: "exclamationmark.circle")
                        .foregroundStyle(.red)
                }
            }
            Section {
                providerRow(service)
                Button("Choose a different provider") {
                    phase = .choosingProvider
                }
                .frame(minHeight: 44)
                .disabled(connecting)
            }
            if case let .failed(_, message) = phase {
                Section {
                    Label(message, systemImage: "exclamationmark.triangle")
                        .foregroundStyle(.red)
                }
            }
            Section {
                if connecting {
                    HStack(spacing: 12) {
                        ProgressView()
                        Text("Connecting...")
                    }
                    .frame(minHeight: 44)
                    .accessibilityElement(children: .combine)
                    Button("Cancel", role: .cancel) {
                        cancel(service)
                    }
                    .frame(minHeight: 44)
                } else {
                    Button {
                        connect(service)
                    } label: {
                        Group {
                            if case .failed = phase {
                                Text("Try again")
                            } else {
                                Text("Connect")
                            }
                        }
                        .font(.headline)
                        .frame(maxWidth: .infinity, minHeight: 44)
                    }
                    .buttonStyle(.borderedProminent)
                    .controlSize(.large)
                    .disabled((try? validation.get()) == nil)
                    .listRowInsets(EdgeInsets())
                    .listRowBackground(Color.clear)
                }
            }
        }
    }

    private func cancel(_ service: CloudStorages) {
        attempt = nil
        if let created {
            self.created = nil
            Task {
                await CloudFactory.shared.cleanupUnfinishedSetup(tagname: created.name, instance: created.storage)
                existingNames = await CloudFactory.shared.storages()
            }
        }
        phase = .configuring(service)
    }

    private func connect(_ service: CloudStorages) {
        if case .connecting = phase { return }
        guard case let .success(tagname) = validateLocationName(name, existingNames: existingNames) else { return }
        let current = UUID()
        attempt = current
        phase = .connecting(service)
        Task {
            let newitem: RemoteStorage
            do {
                newitem = try await CloudFactory.shared.createNewStorage(service: service, tagname: tagname)
            } catch {
                // the name was taken meanwhile: the refreshed names show why
                existingNames = await CloudFactory.shared.storages()
                if attempt == current {
                    attempt = nil
                    phase = .configuring(service)
                }
                return
            }
            guard attempt == current else {
                await CloudFactory.shared.cleanupUnfinishedSetup(tagname: tagname, instance: newitem)
                return
            }
            created = (tagname, newitem)
            env.storage = nil
            env.fileid = nil
            env.authView = nil
            env.continuation = nil
            let ok = await newitem.auth(callback: { (authView, continuation) in
                env.authView = authView
                env.continuation = continuation
                env.path.append(HomePath.auth)
            }, webAuthenticationSession: webAuthenticationSession, selectItem: {
                let ret = await withCheckedContinuation { continuation in
                    env.storage = nil
                    env.fileid = nil
                    env.continuation = continuation
                    env.path.append(HomePath.select(storage: "", fileid: ""))
                }
                env.continuation = nil
                guard ret, let storage = env.storage, let fileId = env.fileid else {
                    return nil
                }
                return (storage, fileId)
            })
            guard attempt == current else {
                // canceled meanwhile: cancel removed it; keys a late sign-in saved go too, unless the name was reused
                if await CloudFactory.shared.storageList.get(tagname) == nil {
                    await newitem.logout()
                }
                return
            }
            if ok {
                await newitem.list(fileId: "")
                pass = true
                created = nil
                attempt = nil
                if let onConnected {
                    if let index = env.path.lastIndex(of: route) {
                        env.path.removeSubrange(index...)
                    }
                    onConnected(tagname)
                } else {
                    env.path = [HomePath.items(storage: tagname, fileid: "")]
                }
                return
            }
            let message = await newitem.lastAuthErrorMessage()
            created = nil
            attempt = nil
            await CloudFactory.shared.cleanupUnfinishedSetup(tagname: tagname, instance: newitem)
            existingNames = await CloudFactory.shared.storages()
            while let last = env.path.last, last != route {
                env.path.removeLast()
            }
            phase = .failed(service, message ?? String(localized: "Connection was canceled or could not be completed. Check your details and try again."))
        }
    }
}

#Preview {
    @Previewable @State var env = UserEnvObject()
    NewStorageUIView(env: $env)
}
