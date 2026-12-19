//
//  MainUIView.swift
//  CryptCloudViewer
//
//  Created by rei9 on 2025/10/19.
//

import SwiftUI
internal import UniformTypeIdentifiers
import CommonCrypto

import RemoteCloud
import Combine
internal import AuthenticationServices

@Observable class UserEnvObject {
    var storage: String?
    var fileid: String?
    var path = [HomePath]() {
        didSet {
            // leaving the item selection without confirming it (back swipe, pop) is a cancel
            if case .select(_, _) = oldValue.last, storage == nil, fileid == nil, let cont = continuation {
                if let last = path.last, case .select(_, _) = last {
                    // pass
                } else {
                    continuation = nil
                    cont.resume(returning: false)
                    return
                }
            }
            if let last = path.last {
                if case .select(_, _) = last {
                    // pass
                }
                else if case .auth = last {
                    // pass
                }
                else if storage == nil, fileid == nil, let cont = continuation, case .edit(_, _) = last {
                    cont.resume(returning: false)
                }
            }
        }
    }
    var continuation: CheckedContinuation<Bool, Never>?
    var authView: (any View)?
    /// A location connected for an encrypted folder setup, picked up by EncryptedFolderSetupUIView
    var connectedLocation: String?
}

struct AuthProxyView: View {
    @Binding var env: UserEnvObject

    var body: some View {
        if let authView = env.authView {
            AnyView(authView)
                .task {
                    if let continuation = env.continuation {
                        env.continuation = nil
                        continuation.resume(returning: true)
                    }
                }
        }
    }
}

enum HomePath: Hashable {
    case root
    case items(storage: String, fileid: String)
    case open(storages: [String], fileids: [String], idx: Int, playlist: Bool)
    case rawopen(storage: String, fileid: String)
    case txtopen(storage: String, fileid: String)
    case edit(storage: String, fileid: String)
    case setting
    case select(storage: String, fileid: String)
    case storage
    case encryptedFolder
    case connectBacking
    case manageLocations
    case auth
    case playlist(name: String)
    case shop

    var toString: LocalizedStringKey {
        switch self {
        case .root:
            "Browse"
        case let .items(storage: storage, fileid: fileid):
            "\(storage):\(fileid)"
        case .open:
            "Open"
        case .rawopen:
            "Binary"
        case .txtopen:
            "Text"
        case let .edit(storage: storage, fileid: fileid):
            "\(storage):\(fileid)"
        case .setting:
            "Setting"
        case let .select(storage: storage, fileid: fileid):
            "\(storage):\(fileid)"
        case .storage:
            "Storages"
        case .encryptedFolder:
            "Open encrypted folder"
        case .connectBacking:
            "Connect a new location"
        case .manageLocations:
            "Manage locations"
        case .auth:
            "Auth"
        case let .playlist(name: name):
            "Playlist: \(name)"
        case .shop:
            "Shop"
        }
    }

    @ViewBuilder
    func Destination(env: Binding<UserEnvObject>, locations: LocationListModel) -> some View {
        switch self {
        case .root:
            EmptyView()
        case let .items(storage: storage, fileid: fileid):
            ItemsUIView(storage: storage, fileid: fileid, env: env)
        case let .open(storages: storages, fileids: fileids, idx: idx, playlist: playlist):
            OpenfileUIView(storages: storages, fileids: fileids, idx: idx, playlist: playlist)
        case let .rawopen(storage: storage, fileid: fileid):
            RawTextUIView(storage: storage, fileid: fileid)
        case let .txtopen(storage: storage, fileid: fileid):
            TextViewUIView(storage: storage, fileid: fileid)
        case let .edit(storage: storage, fileid: fileid):
            EditItemsUIView(storage: storage, fileid: fileid, env: env)
        case .setting:
            SettingUIView(env: env)
        case let .select(storage: storage, fileid: fileid):
            SelectItemsUIView(storage: storage, fileid: fileid, env: env)
        case .storage:
            NewStorageUIView(env: env)
        case .encryptedFolder:
            EncryptedFolderSetupUIView(env: env)
        case .connectBacking:
            NewStorageUIView(env: env, onConnected: { env.wrappedValue.connectedLocation = $0 })
        case .manageLocations:
            ManageLocationsUIView(locations: locations)
        case .auth:
            AuthProxyView(env: env)
        case let .playlist(name: name):
            PlaylistUIView(playlistName: name, env: env)
        case .shop:
            StoreUIView()
        }
    }
}

struct MainUIView: View {
    @Environment(\.webAuthenticationSession) private var webAuthenticationSession
    @State var env = UserEnvObject()
    @StateObject private var locations = LocationListModel()
    // storages whose saved sign-in was refused, and storages which can sign in again
    @State private var needsReauth: Set<String> = []
    @State private var canReauth: Set<String> = []
    @State private var reauthResult: ReauthResult?
    @State private var downloading = false
    @State private var uploading = false
    @State private var showingHelp = false
    @State private var cancellables = Set<AnyCancellable>()

    func refreshReauthState() async {
        var needs: Set<String> = []
        var can: Set<String> = []
        for (name, s) in await CloudFactory.shared.storageList.get() {
            if await s.canReauth {
                can.insert(name)
                if await s.needsReauth() {
                    needs.insert(name)
                }
            }
        }
        needsReauth = needs
        canReauth = can
    }

    var body: some View {
        NavigationStack(path: $env.path) {
            List {
                Section {
                    NavigationLink(value: HomePath.storage) {
                        Label("Add new storage", systemImage: "plus")
                            .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
                            .contentShape(Rectangle())
                    }
                    NavigationLink(value: HomePath.manageLocations) {
                        Label("Manage locations", systemImage: "slider.horizontal.3")
                            .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
                            .contentShape(Rectangle())
                    }
                }
                Section("Locations") {
                    ForEach(locations.preferences.visible, id: \.self) { name in
                        if let location = locations.details[name] {
                            NavigationLink(value: HomePath.items(storage: name, fileid: "")) {
                                HStack {
                                    LocationRowLabel(location: location)
                                    if needsReauth.contains(name) {
                                        Image(systemName: "exclamationmark.triangle.fill")
                                            .foregroundStyle(.orange)
                                    }
                                }
                            }
                            .swipeActions {
                                if !LocationPreferences.isLocal(name) {
                                    Button("Disconnect", role: .destructive) {
                                        locations.requestDisconnect(for: name)
                                    }
                                    .disabled(locations.isSaving)
                                    Button("Hide") {
                                        locations.setVisible(name, false)
                                    }
                                    .disabled(locations.isSaving)
                                }
                            }
                            .contextMenu {
                                if canReauth.contains(name) {
                                    Button {
                                        Task {
                                            reauthResult = await signInAgain(storage: name, env: env, webAuthenticationSession: webAuthenticationSession)
                                            await refreshReauthState()
                                        }
                                    } label: {
                                        Label("Sign in again", systemImage: "person.badge.key")
                                    }
                                }
                            }
                        }
                    }
                }
                Section {
                    NavigationLink(value: HomePath.playlist(name: "default")) {
                        HStack {
                            Image("playlist")
                                .renderingMode(.template)
                                .accessibilityHidden(true)
                            Text("Playlist")
                        }
                        .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
                        .contentShape(Rectangle())
                    }
                }
            }
            .overlay {
                if locations.isLoading { ProgressView() }
            }
            .reauthAlert($reauthResult)
            .onAppear {
                // also when coming back from a storage, where a sign-in may have been refused meanwhile
                Task {
                    await refreshReauthState()
                }
            }
            .navigationTitle(HomePath.root.toString)
            .toolbarTitleDisplayMode(.inline)
            .navigationDestination(for: HomePath.self) { appended in
                appended.Destination(env: $env, locations: locations)
                    .navigationTitle(appended.toString)
                    .toolbarTitleDisplayMode(.inline)
            }
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    Button {
                        showingHelp = true
                    } label: {
                        Image(systemName: "questionmark.circle")
                            .frame(minWidth: 44, minHeight: 44)
                    }
                    .accessibilityLabel(Text("Help"))
                }
                ToolbarItem {
                    NavigationLink(value: HomePath.setting) {
                        Image(systemName: "gear")
                            .frame(minWidth: 44, minHeight: 44)
                    }
                    .accessibilityLabel(Text("Setting"))
                }
                if UserStateObject.shared.isPassworded {
                    ToolbarItem(placement: .navigation) {
                        Button {
                            UserStateObject.shared.locked.toggle()
                        } label: {
                            Image(systemName: "lock")
                                .frame(minWidth: 44, minHeight: 44)
                        }
                        .accessibilityLabel(Text("Lock"))
                    }
                }
                if downloading {
                    ToolbarItem(placement: .status) { DownloadProgressUIView() }
                }
                if uploading {
                    ToolbarItem(placement: .status) { UploadProgressUIView() }
                }
            }
            .task {
                // The root can reappear after navigation; keep only one subscription set.
                cancellables.removeAll()
                DownloadProgressManeger.shared.subject
                    .sink { _ in
                        Task { downloading = await DownloadProgressManeger.shared.progressManeger.isPresent() }
                    }
                    .store(in: &cancellables)
                UploadProgressManeger.shared.subject
                    .sink { _ in
                        Task { uploading = await UploadProgressManeger.shared.progressManeger.isPresent() }
                    }
                    .store(in: &cancellables)
                CloudFactory.shared.subject
                    .sink { _ in
                        Task {
                            await refreshReauthState()
                        }
                    }
                    .store(in: &cancellables)
                await locations.refresh()
                await refreshReauthState()
            }
        }
        .sheet(isPresented: $showingHelp) {
            TutorialUIView()
        }
        .modifier(LocationAlerts(locations: locations))
    }
}

#Preview {
    MainUIView()
}
