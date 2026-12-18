//
//  ReauthUI.swift
//  CryptCloudViewer
//
//  Created by rei9 on 2026/12/10.
//

import SwiftUI
import RemoteCloud
internal import AuthenticationServices

/// Signs in again to a registered storage, and comes back to the page it was started from.
/// The storage stays registered whatever the result. Returns nil when the storage cannot sign in again.
@MainActor
func signInAgain(storage: String, env: UserEnvObject, webAuthenticationSession: WebAuthenticationSession) async -> ReauthResult? {
    guard let s = await CloudFactory.shared.storageList.get(storage), await s.canReauth else {
        return nil
    }
    let depth = env.path.count
    env.authView = nil
    env.continuation = nil
    let result = await s.reauth(callback: { (authView, continuation) in
        env.authView = authView
        env.continuation = continuation
        env.path.append(HomePath.auth)
    }, webAuthenticationSession: webAuthenticationSession)
    // leave the sign-in page
    if env.path.count > depth {
        env.path.removeLast(env.path.count - depth)
    }
    env.authView = nil
    env.continuation = nil
    return result
}

/// Tells why signing in again did not work. Nothing is shown for a success or a cancel.
struct ReauthAlert: ViewModifier {
    @Binding var result: ReauthResult?
    
    private var isPresented: Binding<Bool> {
        Binding(get: {
            switch result {
            case .failed, .differentAccount:
                true
            default:
                false
            }
        }, set: {
            if !$0 {
                result = nil
            }
        })
    }
    
    func body(content: Content) -> some View {
        content
            .alert("Sign-in failed", isPresented: isPresented) {
                Button("OK", role: .cancel) {
                }
            } message: {
                if case .failed(let message) = result {
                    Text(verbatim: message)
                }
                else {
                    Text("You signed in with a different account. Sign in with the account this storage was added with.")
                }
            }
    }
}

extension View {
    func reauthAlert(_ result: Binding<ReauthResult?>) -> some View {
        modifier(ReauthAlert(result: result))
    }
}
