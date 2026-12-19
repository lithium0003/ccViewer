//
//  TutorialUIView.swift
//  CryptCloudViewer
//
//  Created by rei9 on 2025/10/19.
//

import SwiftUI

struct TutorialUIView: View {
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            List {
                Section("Add a location") {
                    Label("From **Browse**, tap **Add new storage** to connect a cloud account, server, or Files folder.", systemImage: "plus.circle")
                }
                Section("Open an encrypted folder") {
                    Label("In **Add location**, tap **Open encrypted folder**.", systemImage: "lock.rectangle.stack")
                    Label("Choose a location you already connected, or connect a new one.", systemImage: "externaldrive")
                    Label("Open the encrypted folder and tap **Use this folder**.", systemImage: "folder")
                    Label("Choose the encryption format and enter its credentials.", systemImage: "key")
                }
                Section("Hide or disconnect") {
                    Label("Open **Manage locations** to reorder or hide locations. Hidden locations stay connected, so encrypted folders inside them keep working.", systemImage: "eye.slash")
                    Label("**Disconnect** removes a location and its encrypted folders from this device. Remote files are not deleted.", systemImage: "xmark.circle")
                    Label("**Local** is always visible.", systemImage: "iphone")
                }
                Section("Protect on Launch") {
                    Label("Set an app lock in **Setting > Protect on Launch**. You can also turn on **Allow Face ID / Passcode**.", systemImage: "lock")
                    Label("Resetting a forgotten app lock clears all local app data.", systemImage: "exclamationmark.triangle")
                }
            }
            .navigationTitle("Help")
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("Done") {
                        dismiss()
                    }
                }
            }
        }
    }
}

#Preview {
    TutorialUIView()
}
