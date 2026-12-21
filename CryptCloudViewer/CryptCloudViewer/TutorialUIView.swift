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
                    Label("From **Browse**, tap **+** in the top-right toolbar to connect a cloud account, server, or Files folder.", systemImage: "plus.circle")
                    Label("For **Files** and **SMB**, you can browse into subfolders and tap **Use this folder** to choose the starting folder.", systemImage: "folder")
                }
                Section("Encrypted folders") {
                    Label("In **Add location**, tap **Open encrypted folder**.", systemImage: "lock.rectangle.stack")
                    Label("Choose a connected location, or connect a new one, then pick the folder and tap **Use this folder**.", systemImage: "externaldrive")
                    Label("Choose the encryption format and enter its credentials. For **Cryptomator** and **gocryptfs**, switch to **Create new** on an empty folder to create a new vault.", systemImage: "key")
                }
                Section("Manage locations") {
                    Label("Tap the sliders button in the **Browse** toolbar to open **Manage locations**, and drag rows directly to reorder.", systemImage: "slider.horizontal.3")
                    Label("Tap **Edit** on a location to rename it or update its folder, server settings, sign-in, or encryption credentials.", systemImage: "square.and.pencil")
                    Label("Tap the eye button to hide or show a location in **Browse**. Hidden locations stay connected, so encrypted folders inside them keep working.", systemImage: "eye.slash")
                    Label("**Disconnect** removes a location and its encrypted folders from this device. Remote files are not deleted.", systemImage: "xmark.circle")
                    Label("**Local** (this app's local folder) is always visible.", systemImage: "iphone")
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
