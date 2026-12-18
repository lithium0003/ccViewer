//
//  ProtectUIView.swift
//  CryptCloudViewer
//
//  Created by rei9 on 2025/10/19.
//

import SwiftUI
import LocalAuthentication

struct ProtectUIView: View {
    @Binding var locked: Bool
    @State var text = ""
    @State var showResetAlert = false
    @State var isResetting = false

    func getKeyChain(key: String) -> String? {
        
        let dic: [String: Any] = [kSecClass as String: kSecClassGenericPassword,
                                  kSecAttrAccount as String: key,
                                  kSecReturnData as String: kCFBooleanTrue as Any]
        
        var data: AnyObject?
        let matchingStatus = withUnsafeMutablePointer(to: &data){
            SecItemCopyMatching(dic as CFDictionary, UnsafeMutablePointer($0))
        }
        
        if matchingStatus == errSecSuccess {
            if let getData = data as? Data,
                let getStr = String(data: getData, encoding: .utf8) {
                return getStr
            }
            return nil
        } else {
            return nil
        }
    }

    var allowDeviceAuth: Bool {
        getKeyChain(key: "allowDeviceAuth") != "false"
    }

    func authenticate() async {
        guard allowDeviceAuth else { return }
        
        let context = LAContext()
        var error: NSError?

        // 生体認証（Face IDやTouch ID）が利用可能であるかどうかを確認
        if context.canEvaluatePolicy(.deviceOwnerAuthenticationWithBiometrics, error: &error) {
            let reason = String(localized: "unlock to start app")
            do {
                if try await context.evaluatePolicy(.deviceOwnerAuthentication, localizedReason: reason) {
                    locked = false
                }
            }
            catch {
                print(error)
            }
        }
    }
    
    var body: some View {
        if locked, let password = getKeyChain(key: "password"), password != "" {
            ZStack {
                Color.black
                    .ignoresSafeArea()
                VStack(spacing: 16) {
                    Spacer()
                    
                    Text("Require authentication")
                        .foregroundStyle(.white)
                    SecureField("password", text: $text)
                        .padding()
                        .frame(maxWidth: 300)
                        .textFieldStyle(.roundedBorder)
                        .onSubmit {
                            if let password = getKeyChain(key: "password"), password == text {
                                locked = false
                            }
                        }
                    Button {
                        if let password = getKeyChain(key: "password"), password == text {
                            locked = false
                        } else if allowDeviceAuth {
                            Task {
                                await authenticate()
                            }
                        }
                    } label: {
                        Text("Run Application")
                    }
                    
                    Spacer()
                    
                    Button(role: .destructive) {
                        showResetAlert = true
                    } label: {
                        Text("Forgot password? Reset all data")
                            .font(.footnote)
                    }
                    .disabled(isResetting)
                    .padding(.bottom, 16)
                }
                .padding()
            }
            .task {
                await authenticate()
            }
            .alert("Reset All Data", isPresented: $showResetAlert) {
                Button("Delete All & Reset", role: .destructive) {
                    isResetting = true
                    Task {
                        // the message promises the files in Local storage go too
                        await SettingUIView.doFactoryReset()
                        isResetting = false
                        locked = false
                    }
                }
                Button("Cancel", role: .cancel) {
                    showResetAlert = false
                }
            } message: {
                Text("This will permanently delete all saved credentials, settings, cached data, and files in Local storage, including the app password. You will need to sign in again.")
            }
        }
    }
}

#Preview {
    @Previewable @State var locked = true
    ProtectUIView(locked: $locked)
}
