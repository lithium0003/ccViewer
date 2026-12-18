//
//  NewStorageUIView.swift
//  CryptCloudViewer
//
//  Created by rei9 on 2025/10/22.
//

import SwiftUI
import RemoteCloud
internal import AuthenticationServices

struct NewStorageUIView: View {
    @Environment(\.webAuthenticationSession) private var webAuthenticationSession
    @Binding var env: UserEnvObject

    let remotes = CloudStorages.allCases.filter({ $0 != .Local })
    @State var name = ""
    @State var warning = false {
        didSet {
            if warning {
                Task {
                    try await Task.sleep(for: .seconds(1))
                    warning = false
                }
            }
        }
    }
    @State var pass = false
    /// The storage this view created, removed again unless its setup finishes
    @State var created: (name: String, storage: RemoteStorage)?

    var body: some View {
        VStack {
            Form {
                Section(header: Text("Name")) {
                    TextField("New name", text: $name)
                        .padding(10)
                        .overlay(
                            RoundedRectangle(cornerRadius: 20)
                                .stroke(Color.orange)
                        )
                }
                .listRowBackground(warning ? Color.red : Color.clear)
                Section(header: Text("Select a storage to add.")) {
                    FlowLayout(alignment: .leading, spacing: 20) {
                        ForEach(remotes, id: \.self) { remote in
                            if let image = CloudFactory.shared.getIcon(service: remote) {
                                VStack {
                                    Image(uiImage: image)
                                    Text(verbatim: CloudFactory.getServiceName(service: remote))
                                }
                                .onTapGesture {
                                    guard !name.isEmpty else {
                                        withAnimation {
                                            warning.toggle()
                                        }
                                        return
                                    }
                                    Task {
                                        // A name in use is refused. newStorage would give the existing storage back
                                        // whatever service was tapped, and a failed or cancelled sign-in below
                                        // would then delete that storage and the storages made on it
                                        guard await !CloudFactory.shared.storages().contains(name) else {
                                            withAnimation {
                                                warning = true
                                            }
                                            return
                                        }
                                        let tagname = name
                                        guard let newitem = await CloudFactory.shared.newStorage(service: remote, tagname: tagname) else {
                                            return
                                        }
                                        created = (tagname, newitem)
                                        env.storage = nil
                                        env.fileid = nil
                                        env.authView = nil
                                        env.continuation = nil
                                        if await newitem.auth(callback: { (authView, continuation) in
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
                                        }) {
                                            await newitem.list(fileId: "")
                                            pass = true
                                            env.path.removeAll()
                                        }
                                        else {
                                            created = nil
                                            await CloudFactory.shared.cleanupUnfinishedSetup(tagname: tagname, instance: newitem)
                                            while let last = env.path.last {
                                                if case .storage = last {
                                                    break
                                                }
                                                env.path.removeLast()
                                            }
                                        }
                                    }
                                }
                            }
                        }
                    }
                }
            }
            Spacer()
        }
        .onDisappear {
            guard let created, !pass else { return }
            for p in env.path {
                if case .storage = p {
                    return
                }
            }
            Task {
                await CloudFactory.shared.cleanupUnfinishedSetup(tagname: created.name, instance: created.storage)
            }
        }
    }
}

#Preview {
    @Previewable @State var env = UserEnvObject()
    NewStorageUIView(env: $env)
}
