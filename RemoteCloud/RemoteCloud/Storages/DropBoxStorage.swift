//
//  DropBoxStorage.swift
//  RemoteCloud
//
//  Created by rei6 on 2019/03/20.
//  Copyright © 2019 lithium03. All rights reserved.
//

import SwiftUI
import Foundation
import AuthenticationServices
import os.log
import CoreData
import CryptoKit

public class DropBoxStorage: NetworkStorage, URLSessionDataDelegate {
    public override func getStorageType() -> CloudStorages {
        return .DropBox
    }

    let uploadSemaphore = Semaphore(value: 5)

    public convenience init(name: String) {
        self.init()
        service = CloudFactory.getServiceName(service: .DropBox)
        storageName = name
    }
    
    var code_verifier = ""
    let clientid = SecretItems.Dropbox.client_id
    let callbackUrlScheme = SecretItems.Dropbox.callbackUrlScheme
    
    override var authURL: URL {
        let chars = Array("ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-._~")
        // a new verifier each time: appending to the previous one grows past the 128 characters PKCE allows
        code_verifier = ""
        for _ in 0..<64 {
            code_verifier += String(chars.randomElement()!)
        }
        let hash = SHA256.hash(data: code_verifier.data(using: .utf8)!)
        let base64 = Data(hash.map({ $0 })).base64EncodedString()
        let code_challenge = base64.replacing("+", with: "-").replacing("/", with: "_").replacing("=", with: "")
        let url = "https://www.dropbox.com/oauth2/authorize?client_id=\(clientid)&response_type=code&token_access_type=offline&redirect_uri=\(callbackUrlScheme)://dropbox_callback&code_challenge=\(code_challenge)&code_challenge_method=S256"
        return URL(string: url)!
    }
    override var authCallback: ASWebAuthenticationSession.Callback {
        ASWebAuthenticationSession.Callback.customScheme(SecretItems.Dropbox.callbackUrlScheme)
    }
    override var additionalHeaderFields: [String: String] {
        return [:]
    }
    
    override func signIn(_ successURL: URL) async throws -> Bool {
        let oauthToken = NSURLComponents(string: (successURL.absoluteString))?.queryItems?.filter({$0.name == "code"}).first
        
        if let oauthTokenString = oauthToken?.value {
            return await getToken(oauthToken: oauthTokenString)
        }
        return false
    }
    
    override func getToken(oauthToken: String) async -> Bool {
        os_log("%{public}@", log: log, type: .debug, "getToken(dropbox:\(storageName ?? ""))")
        
        var request: URLRequest = URLRequest(url: URL(string: "https://api.dropboxapi.com/oauth2/token")!)
        request.httpMethod = "POST"
        request.setValue("application/x-www-form-urlencoded; charset=UTF-8", forHTTPHeaderField: "Content-Type")
        
        let post = "code=\(oauthToken)&grant_type=authorization_code&redirect_uri=\(callbackUrlScheme)://dropbox_callback&code_verifier=\(code_verifier)&client_id=\(clientid)"
        let postData = post.data(using: .ascii, allowLossyConversion: false)!
        let postLength = "\(postData.count)"
        request.setValue(postLength, forHTTPHeaderField: "Content-Length")
        request.httpBody = postData
        
        do {
            let (data, _) = try await URLSession.shared.data(for: request)
            let object = try JSONSerialization.jsonObject(with: data, options: [])
            guard let json = object as? [String: Any] else {
                lastAuthError = "Dropbox did not sign in."
                return false
            }
            guard let accessToken = json["access_token"] as? String,
                  let refreshToken = json["refresh_token"] as? String,
                  let expires_in = json["expires_in"] as? Int else {
                lastAuthError = "Dropbox did not sign in. \(json["error"] as? String ?? "")"
                return false
            }
            // signing in again must be to the same account: nothing is saved before that is known
            var account = json["account_id"] as? String
            if account == nil {
                account = await fetchAccountId(accessToken: accessToken)
            }
            guard await acceptAccount(account) else {
                return false
            }
            let tokenLife = TimeInterval(expires_in)
            await saveToken(accessToken: accessToken, refreshToken: refreshToken, tokenLife: tokenLife)
            return true
        }
        catch {
            print(error)
            lastAuthError = "Could not reach Dropbox."
        }
        return false
    }
    
    override func fetchAccountId(accessToken: String) async -> String? {
        var request = URLRequest(url: URL(string: "https://api.dropboxapi.com/2/users/get_current_account")!)
        request.httpMethod = "POST"
        request.setValue("Bearer \(accessToken)", forHTTPHeaderField: "Authorization")
        // an RPC endpoint without arguments takes the JSON null as body
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = "null".data(using: .utf8)
        guard let (data, response) = try? await URLSession.shared.data(for: request),
              (response as? HTTPURLResponse)?.statusCode == 200,
              let json = try? JSONSerialization.jsonObject(with: data, options: []) as? [String: Any] else {
            return nil
        }
        let accountId = json["account_id"] as? String
        if let accountId, let email = json["email"] as? String {
            let existing = await savedAccountId()
            if existing == "" || existing == accountId {
                await saveAccountEmail(email)
            }
        }
        return accountId
    }
    
    // MARK: - sign in again
    
    public override var canReauth: Bool {
        get async { true }
    }
    
    public override func needsReauth() async -> Bool {
        if reauthRefused { return true }
        return await getRefreshToken() == ""
    }
    
    public override func reauth(callback: @escaping (any View, CheckedContinuation<Bool, Never>) -> Void, webAuthenticationSession: WebAuthenticationSession) async -> ReauthResult {
        await reauthByAuth(callback: callback, webAuthenticationSession: webAuthenticationSession)
    }
    
    
    override func refreshToken() async -> Bool {
        os_log("%{public}@", log: log, type: .debug, "refreshToken(dropbox:\(storageName ?? ""))")
        
        let currentRefreshToken = await getRefreshToken()
        guard !currentRefreshToken.isEmpty else { return false }
        
        var request: URLRequest = URLRequest(url: URL(string: "https://api.dropboxapi.com/oauth2/token")!)
        request.httpMethod = "POST"
        request.setValue("application/x-www-form-urlencoded; charset=UTF-8", forHTTPHeaderField: "Content-Type")
        
        let post = "refresh_token=\(currentRefreshToken)&client_id=\(clientid)&grant_type=refresh_token"
        let postData = post.data(using: .ascii, allowLossyConversion: false)!
        let postLength = "\(postData.count)"
        request.setValue(postLength, forHTTPHeaderField: "Content-Length")
        request.httpBody = postData
        
        do {
            let (data, _) = try await URLSession.shared.data(for: request)
            let object = try JSONSerialization.jsonObject(with: data, options: [])
            guard let json = object as? [String: Any] else {
                return false
            }
            guard let accessToken = json["access_token"] as? String else {
                // revoked, or the app was disconnected by the user: only a new sign-in helps
                if json["error"] as? String == "invalid_grant" {
                    os_log("%{public}@", log: log, type: .error, "refreshToken(dropbox:\(storageName ?? "")) invalid_grant")
                    reauthRefused = true
                }
                return false
            }
            guard let expires_in = json["expires_in"] as? Int else {
                return false
            }
            let tokenLife = TimeInterval(expires_in)
            await saveToken(accessToken: accessToken, refreshToken: currentRefreshToken, tokenLife: tokenLife)
            reauthRefused = false
            await rememberAccountIfMissing()
            return true
        }
        catch {
            print(error)
        }
        return false
    }
    
    override func revokeToken(token: String) async -> Bool {
        os_log("%{public}@", log: log, type: .debug, "revokeToken(dropbox:\(storageName ?? ""))")
        guard await mayRevokeRemoteToken() else { return true }
        
        var request: URLRequest = URLRequest(url: URL(string: "https://api.dropboxapi.com/2/auth/token/revoke")!)
        request.httpMethod = "POST"
        request.setValue("Bearer \(await accessToken())", forHTTPHeaderField: "Authorization")
        
        do {
            let (_, response) = try await URLSession.shared.data(for: request)
            if let response = response as? HTTPURLResponse {
                if response.statusCode == 200 {
                    os_log("%{public}@", log: self.log, type: .info, "revokeToken(dropbox:\(storageName ?? "")) success")
                    return true
                }
            }
        }
        catch {
            print(error)
        }
        return false
    }
    
    class func namePatch(_ name: String) -> String {
        if !name.contains(where: { $0.unicodeScalars.first?.value ?? 0 < 0x20 }) {
            return name
        }
        return String(name.map{
            if let value = $0.unicodeScalars.first?.value {
                if value < 0x20 {
                    return Character(UnicodeScalar(0x2400 | value)!)
                }
            }
            return $0
        })
    }

    func storeItem(item: [String: Any], existingItem: RemoteData? = nil, parentFileId: String? = nil, context: NSManagedObjectContext) {
        let formatter = ISO8601DateFormatter()
        
        guard let id = item["id"] as? String,
              id != parentFileId,
              let name = item["name"] as? String,
              let path_display = item["path_display"] as? String else {
            return
        }
        
        let tag = item[".tag"] as? String ?? ""
        let ctime = item["server_modified"] as? String
        let mtime = item["client_modified"] as? String
        let size = item["size"] as? Int64 ?? 0
        let hashstr = item["content_hash"] as? String ?? ""
        
        let targetItem: RemoteData
        if let existing = existingItem {
            targetItem = existing
            targetItem.hashstr = nil
            targetItem.subinfo = nil
            targetItem.subid = nil
            targetItem.substart = 0
            targetItem.subend = 0
            targetItem.baseId = nil
            targetItem.baseStorage = nil
        } else {
            targetItem = RemoteData(context: context)
        }
        
        targetItem.storage = self.storageName
        targetItem.id = id
        targetItem.name = DropBoxStorage.namePatch(name)
        let comp = name.components(separatedBy: ".")
        if comp.count >= 1 {
            targetItem.ext = comp.last!.lowercased()
        }
        targetItem.cdate = formatter.date(from: ctime ?? "")
        targetItem.mdate = formatter.date(from: mtime ?? "")
        targetItem.folder = tag == "folder"
        targetItem.size = size
        targetItem.hashstr = hashstr
        targetItem.parent = (parentFileId == nil) ? targetItem.parent : parentFileId
        targetItem.path = "\(self.storageName ?? ""):\(path_display)"
    }
    
    func listFolder(path: String, cursor: String = "") async -> [[String:Any]]? {
        // every page goes through callWithRetry, and one failed page makes the whole list nil:
        // listChildren would delete the items of the missing pages from a partial list
        var result: [[String:Any]] = []
        var cursor = cursor
        repeat {
            guard let (entries, next) = try? await listFolderPage(path: path, cursor: cursor) else { return nil }
            result += entries
            cursor = next
        } while cursor != ""
        return result
    }

    func listFolderPage(path: String, cursor: String) async throws -> ([[String:Any]], String) {
        try await callWithRetry(action: { [self] in
            os_log("%{public}@", log: log, type: .debug, "listFolder(dropbox:\(storageName ?? ""))")

            let url: String
            if cursor == "" {
                url = "https://api.dropboxapi.com/2/files/list_folder"
            }
            else {
                url = "https://api.dropboxapi.com/2/files/list_folder/continue"
            }

            var request: URLRequest = URLRequest(url: URL(string: url)!)
            request.httpMethod = "POST"
            request.setValue("Bearer \(await accessToken())", forHTTPHeaderField: "Authorization")
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
            
            let jsondata: [String: Any]
            if cursor == "" {
                jsondata = ["path": path,
                            "limit": 2000]
            }
            else {
                // list_folder/continue takes only the cursor
                jsondata = ["cursor": cursor]
            }
            guard let postData = try? JSONSerialization.data(withJSONObject: jsondata) else {
                throw RetryError.Retry
            }
            request.httpBody = postData

            guard let (data, urlResponse) = try? await URLSession.shared.data(for: request) else {
                throw RetryError.Retry
            }
            try await checkResponse(urlResponse)
            let object = try JSONSerialization.jsonObject(with: data, options: [])
            guard let json = object as? [String: Any] else {
                throw RetryError.Retry
            }
            if let e = json["error"] {
                print(e)
                throw RetryError.Retry
            }
            guard let entries = json["entries"] as? [[String: Any]] else {
                throw RetryError.Retry
            }
            let hasMore = json["has_more"] as? Bool ?? false
            let next = json["cursor"] as? String ?? ""
            guard !hasMore || next != "" else {
                throw RetryError.Retry
            }
            return (entries, hasMore ? next : "")
        })
    }

    override func listChildren(fileId: String, path: String) async {
        let viewContext = CloudFactory.shared.data.backgroundContext
        let storage = storageName ?? ""
        
        let result = await listFolder(path: fileId)
        guard let items = result else { return }
        
        await viewContext.perform {
            let fetchRequest = NSFetchRequest<RemoteData>(entityName: "RemoteData")
            fetchRequest.predicate = NSPredicate(format: "parent == %@ && storage == %@", fileId, storage)
            let existingItems = (try? viewContext.fetch(fetchRequest)) ?? []
            
            var existingDict = [String: RemoteData]()
            for item in existingItems {
                if let id = item.id {
                    existingDict[id] = item
                }
            }
            
            for item in items {
                if let id = item["id"] as? String {
                    let existing = existingDict.removeValue(forKey: id)
                    self.storeItem(item: item, existingItem: existing, parentFileId: fileId, context: viewContext)
                }
            }
            
            for (_, orphanItem) in existingDict {
                DropBoxStorage.cascadeDelete(item: orphanItem, in: viewContext)
            }
            
            try? viewContext.save()
        }
    }
    
    override func readFile(fileId: String, start: Int64? = nil, length: Int64? = nil) async throws -> Data? {
        if let cache = await CloudFactory.shared.cache.getCache(storage: storageName!, id: fileId, offset: start ?? 0, size: length ?? -1) {
            if let data = try? Data(contentsOf: cache) {
                os_log("%{public}@", log: log, type: .debug, "hit cache(dropbox:\(storageName ?? "") \(fileId) \(start ?? -1) \(length ?? -1) \((start ?? 0) + (length ?? 0))")
                return data
            }
        }
        do {
            return try await callWithRetry(action: { [self] in
                os_log("%{public}@", log: log, type: .debug, "readFile(dropbox:\(storageName ?? "") \(fileId) \(start ?? -1) \(length ?? -1) \((start ?? 0) + (length ?? 0))")
                var request: URLRequest = URLRequest(url: URL(string: "https://content.dropboxapi.com/2/files/download")!)
                request.httpMethod = "POST"
                request.setValue("Bearer \(await accessToken())", forHTTPHeaderField: "Authorization")
                
                let jsondata: [String: Any] = ["path": fileId]
                guard let postData = try? JSONSerialization.data(withJSONObject: jsondata) else {
                    throw RetryError.Retry
                }
                request.setValue(String(bytes: postData, encoding: .utf8) ?? "", forHTTPHeaderField: "Dropbox-API-Arg")
                let s = start ?? 0
                if length == nil {
                    request.setValue("bytes=\(s)-", forHTTPHeaderField: "Range")
                }
                else {
                    request.setValue("bytes=\(s)-\(s+length!-1)", forHTTPHeaderField: "Range")
                }
                guard let (data, urlResponse) = try? await URLSession.shared.data(for: request) else {
                    throw RetryError.Retry
                }
                try await checkResponse(urlResponse)
                // an error answer (409 not found, 429 too many requests...) has a JSON body: never return or cache it as file data
                let status = (urlResponse as? HTTPURLResponse)?.statusCode ?? 0
                guard status == 200 || status == 206 else {
                    os_log("%{public}@", log: log, type: .error, "readFile(dropbox:\(storageName ?? "") \(fileId)) status \(status)")
                    if status == 429 || status >= 500 {
                        throw RetryError.Retry
                    }
                    throw RetryError.Failed
                }
                if let length, data.count != length {
                    throw RetryError.Retry
                }
                await CloudFactory.shared.cache.saveCache(storage: storageName!, id: fileId, offset: start ?? 0, data: data)
                return data
            })
        }
        catch {
            return nil
        }
    }
    
    func getMetadata(fileId: String, parentId: String? = nil, parentPath: String? = nil, callCount: Int = 0) async -> Bool {
        do {
            return try await callWithRetry(action: { [self] in
                os_log("%{public}@", log: log, type: .debug, "getMetadata(dropbox:\(storageName ?? "") \(fileId)")
                var request: URLRequest = URLRequest(url: URL(string: "https://api.dropboxapi.com/2/files/get_metadata")!)
                request.httpMethod = "POST"
                request.setValue("Bearer \(await accessToken())", forHTTPHeaderField: "Authorization")
                request.setValue("application/json", forHTTPHeaderField: "Content-Type")
                
                let jsondata: [String: Any] = [
                    "path": fileId,
                    "include_media_info": false,
                    "include_deleted": false,
                    "include_has_explicit_shared_members": false]
                guard let postData = try? JSONSerialization.data(withJSONObject: jsondata) else {
                    throw RetryError.Retry
                }
                request.httpBody = postData
                
                guard let (data, urlResponse) = try? await URLSession.shared.data(for: request) else {
                    throw RetryError.Retry
                }
                try await checkResponse(urlResponse)
                let object = try JSONSerialization.jsonObject(with: data, options: [])
                guard let json = object as? [String: Any], let id = json["id"] as? String else {
                    throw RetryError.Retry
                }
                if let e = json["error"] {
                    print(e)
                    throw RetryError.Retry
                }
                let viewContext = CloudFactory.shared.data.backgroundContext
                let storage = storageName ?? ""
                await viewContext.perform {
                    let fetchRequest = NSFetchRequest<RemoteData>(entityName: "RemoteData")
                    fetchRequest.predicate = NSPredicate(format: "id == %@ && storage == %@", id, storage)
                    fetchRequest.fetchLimit = 1
                    let existing = (try? viewContext.fetch(fetchRequest))?.first
                    
                    self.storeItem(item: json, existingItem: existing, parentFileId: parentId, context: viewContext)
                    try? viewContext.save()
                }
                return true
            })
        }
        catch {
            return false
        }
    }
    
    public override func makeFolder(parentId: String, parentPath: String, newname: String) async -> String? {
        do {
            return try await callWithRetry(action: { [self] in
                let prefix = "\(storageName ?? ""):"
                let fixpath = String(parentPath.dropFirst(prefix.count))
                os_log("%{public}@", log: log, type: .debug, "makeFolder(dropbox:\(storageName ?? "") \(parentId) \(newname)")

                let url = "https://api.dropboxapi.com/2/files/create_folder_v2"
                
                var request: URLRequest = URLRequest(url: URL(string: url)!)
                request.httpMethod = "POST"
                request.setValue("Bearer \(await accessToken())", forHTTPHeaderField: "Authorization")
                request.setValue("application/json", forHTTPHeaderField: "Content-Type")
                
                let jsondata: [String: Any] = ["path": "\(fixpath)/\(newname)", "autorename": false]
                guard let postData = try? JSONSerialization.data(withJSONObject: jsondata) else {
                    throw RetryError.Retry
                }
                request.httpBody = postData
                
                guard let (data, urlResponse) = try? await URLSession.shared.data(for: request) else {
                    throw RetryError.Retry
                }
                try await checkResponse(urlResponse)
                let object = try JSONSerialization.jsonObject(with: data, options: [])
                guard let json = object as? [String: Any] else {
                    throw RetryError.Retry
                }
                guard let metadata = json["metadata"] as? [String: Any] else {
                    throw RetryError.Retry
                }
                guard let id = metadata["id"] as? String else {
                    throw RetryError.Retry
                }
                _ = await getMetadata(fileId: id, parentId: parentId, parentPath: parentPath)
                return id
            })
        }
        catch {
            return nil
        }
    }

    override func deleteItem(fileId: String) async -> Bool {
        do {
            let ret = try await callWithRetry(action: { [self] in
                os_log("%{public}@", log: log, type: .debug, "deleteItem(dropbox:\(storageName ?? "") \(fileId)")
                
                let url = "https://api.dropboxapi.com/2/files/delete_v2"
                
                var request: URLRequest = URLRequest(url: URL(string: url)!)
                request.httpMethod = "POST"
                request.setValue("Bearer \(await accessToken())", forHTTPHeaderField: "Authorization")
                request.setValue("application/json", forHTTPHeaderField: "Content-Type")
                
                let jsondata: [String: Any] = ["path": "\(fileId)"]
                guard let postData = try? JSONSerialization.data(withJSONObject: jsondata) else {
                    throw RetryError.Retry
                }
                request.httpBody = postData
                
                guard let (data, urlResponse) = try? await URLSession.shared.data(for: request) else {
                    throw RetryError.Retry
                }
                try await checkResponse(urlResponse)
                let object = try JSONSerialization.jsonObject(with: data, options: [])
                guard let json = object as? [String: Any] else {
                    throw RetryError.Retry
                }
                guard let metadata = json["metadata"] as? [String: Any] else {
                    throw RetryError.Retry
                }
                guard let id = metadata["id"] as? String else {
                    throw RetryError.Retry
                }
                let viewContext = CloudFactory.shared.data.backgroundContext
                let storage = storageName ?? ""
                await viewContext.perform {
                    let fetchRequest = NSFetchRequest<RemoteData>(entityName: "RemoteData")
                    fetchRequest.predicate = NSPredicate(format: "id == %@ && storage == %@", id, storage)
                    fetchRequest.fetchLimit = 1
                    if let existing = (try? viewContext.fetch(fetchRequest))?.first {
                        DropBoxStorage.cascadeDelete(item: existing, in: viewContext)
                    }
                    try? viewContext.save()
                }
                return true
            })
            if ret {
                await CloudFactory.shared.cache.remove(storage: storageName!, id: fileId)
            }
            return ret
        }
        catch {
            return false
        }
    }
    
    override func renameItem(fileId: String, newname: String) async -> String? {
        var parentId: String? = nil
        var targetObjectID: NSManagedObjectID? = nil
        
        let viewContext = CloudFactory.shared.data.backgroundContext
        let storage = storageName ?? ""
        
        await viewContext.perform {
            let fetchRequest = NSFetchRequest<RemoteData>(entityName: "RemoteData")
            fetchRequest.predicate = NSPredicate(format: "id == %@ && storage == %@", fileId, storage)
            fetchRequest.fetchLimit = 1
            if let results = try? viewContext.fetch(fetchRequest), let item = results.first {
                parentId = item.parent
                targetObjectID = item.objectID // ⭐️ 一度見つけたアイテムのIDを確保
            }
        }
        
        if let parentId = parentId, let objectID = targetObjectID {
            let newid = await subRenameItem(fileId: fileId, parentId: parentId, newname: newname, objectID: objectID)
            if newid != nil {
                await CloudFactory.shared.cache.remove(storage: storageName!, id: fileId)
            }
            return newid
        }
        else {
            return nil
        }
    }
    
    func subRenameItem(fileId: String, parentId: String, newname: String, objectID: NSManagedObjectID) async -> String? {
        do {
            return try await callWithRetry(action: { [self] in
                os_log("%{public}@", log: log, type: .debug, "renameItem(dropbox:\(storageName ?? "") \(fileId) \(newname)")
                
                let url = "https://api.dropboxapi.com/2/files/move_v2"
                
                var request: URLRequest = URLRequest(url: URL(string: url)!)
                request.httpMethod = "POST"
                request.setValue("Bearer \(await accessToken())", forHTTPHeaderField: "Authorization")
                request.setValue("application/json", forHTTPHeaderField: "Content-Type")
                
                let jsondata: [String: Any] = [
                    "from_path": fileId,
                    "to_path": "\(parentId)/\(newname)",
                    "allow_shared_folder": false,
                    "autorename": false,
                    "allow_ownership_transfer": false]
                guard let postData = try? JSONSerialization.data(withJSONObject: jsondata) else {
                    throw RetryError.Retry
                }
                request.httpBody = postData
                
                guard let (data, urlResponse) = try? await URLSession.shared.data(for: request) else {
                    throw RetryError.Retry
                }
                try await checkResponse(urlResponse)
                let object = try JSONSerialization.jsonObject(with: data, options: [])
                guard let json = object as? [String: Any], let metadata = json["metadata"] as? [String: Any], let id = metadata["id"] as? String else {
                    throw RetryError.Retry
                }
                
                let viewContext = CloudFactory.shared.data.backgroundContext
                await viewContext.perform {
                    let existing = try? viewContext.existingObject(with: objectID) as? RemoteData
                    
                    self.storeItem(item: metadata, existingItem: existing, parentFileId: parentId, context: viewContext)
                    try? viewContext.save()
                }
                return id
            })
        }
        catch {
            return nil
        }
    }
    
    override func moveItem(fileId: String, fromParentId: String, toParentId: String) async -> String? {
        if fromParentId == toParentId {
            return nil
        }
        var orgname: String? = nil
        var targetObjectID: NSManagedObjectID? = nil
        
        let viewContext = CloudFactory.shared.data.backgroundContext
        let storage = storageName ?? ""
        
        await viewContext.perform {
            let fetchRequest = NSFetchRequest<RemoteData>(entityName: "RemoteData")
            fetchRequest.predicate = NSPredicate(format: "id == %@ && storage == %@", fileId, storage)
            fetchRequest.fetchLimit = 1
            if let results = try? viewContext.fetch(fetchRequest), let item = results.first {
                orgname = item.name
                targetObjectID = item.objectID // ⭐️ こちらも確保
            }
        }
        
        if let orgname = orgname, let objectID = targetObjectID {
            let newid = await subMoveItem(fileId: fileId, orgname: orgname, toParentId: toParentId, objectID: objectID)
            if newid != nil {
                await CloudFactory.shared.cache.remove(storage: storageName!, id: fileId)
            }
            return newid
        }
        else {
            return nil
        }
    }
    
    func subMoveItem(fileId: String, orgname: String, toParentId: String, objectID: NSManagedObjectID) async -> String? {
        do {
            return try await callWithRetry(action: { [self] in
                os_log("%{public}@", log: log, type: .debug, "moveItem(dropbox:\(storageName ?? "") \(fileId) ->\(toParentId)")
                
                let url = "https://api.dropboxapi.com/2/files/move_v2"
                
                var request: URLRequest = URLRequest(url: URL(string: url)!)
                request.httpMethod = "POST"
                request.setValue("Bearer \(await accessToken())", forHTTPHeaderField: "Authorization")
                request.setValue("application/json", forHTTPHeaderField: "Content-Type")
                
                let jsondata: [String: Any] = [
                    "from_path": fileId,
                    "to_path": "\(toParentId)/\(orgname)",
                    "allow_shared_folder": false,
                    "autorename": false,
                    "allow_ownership_transfer": false]
                guard let postData = try? JSONSerialization.data(withJSONObject: jsondata) else {
                    throw RetryError.Retry
                }
                request.httpBody = postData
                
                guard let (data, urlResponse) = try? await URLSession.shared.data(for: request) else {
                    throw RetryError.Retry
                }
                try await checkResponse(urlResponse)
                let object = try JSONSerialization.jsonObject(with: data, options: [])
                guard let json = object as? [String: Any], let metadata = json["metadata"] as? [String: Any], let id = metadata["id"] as? String else {
                    throw RetryError.Retry
                }
                
                let viewContext = CloudFactory.shared.data.backgroundContext
                await viewContext.perform {
                    // ⭐️ 2度目のフェッチを廃止！
                    let existing = try? viewContext.existingObject(with: objectID) as? RemoteData
                    
                    self.storeItem(item: metadata, existingItem: existing, parentFileId: toParentId, context: viewContext)
                    try? viewContext.save()
                }
                return id
            })
        }
        catch {
            return nil
        }
    }
    
    public override func getRaw(fileId: String) async -> RemoteItem? {
        return await NetworkRemoteItem(storage: storageName ?? "", id: fileId)
    }
    
    public override func getRaw(path: String) async -> RemoteItem? {
        return await NetworkRemoteItem(path: path)
    }

    override func uploadFile(parentId: String, uploadname: String, target: URL, progress: ((Int64, Int64) async throws -> Void)? = nil) async throws -> String? {
        defer {
            try? FileManager.default.removeItem(at: target)
        }
        os_log("%{public}@", log: log, type: .debug, "uploadFile(dropbox:\(storageName ?? "") \(uploadname)->\(parentId) \(target)")
        
        var parentPath = ""
        let viewContext = CloudFactory.shared.data.backgroundContext
        
        await viewContext.perform {
            let fetchRequest = NSFetchRequest<RemoteData>(entityName: "RemoteData")
            fetchRequest.predicate = NSPredicate(format: "id == %@ && storage == %@", parentId, self.storageName ?? "")
            fetchRequest.fetchLimit = 1
            if let results = try? viewContext.fetch(fetchRequest) {
                if let item = results.first {
                    parentPath = item.path ?? ""
                }
            }
        }
        let p = "\(self.storageName ?? ""):"
        if parentPath.hasPrefix(p) {
            parentPath = String(parentPath.dropFirst(p.count))
        }
        let attr = try FileManager.default.attributesOfItem(atPath: target.path)
        let fileSize = attr[.size] as! UInt64
        try await progress?(0, Int64(fileSize))

        if fileSize < 150*1000*1000 {
            return try await uploadShortFile(parentId: parentId, parentPath: parentPath, uploadname: uploadname, target: target, progress: progress)
        }
        else {
            return try await uploadLongFile(parentId: parentId, parentPath: parentPath, uploadname: uploadname, target: target, progress: progress)
        }
    }
    
    func uploadShortFile(parentId: String, parentPath: String, uploadname: String, target: URL, progress: ((Int64, Int64) async throws -> Void)? = nil) async throws -> String? {
        do {
            return try await callWithRetry(action: { [self] in
                let attr = try FileManager.default.attributesOfItem(atPath: target.path)
                let fileSize = attr[.size] as! UInt64
                
                let url = "https://content.dropboxapi.com/2/files/upload"
                
                var request: URLRequest = URLRequest(url: URL(string: url)!)
                request.httpMethod = "POST"
                request.setValue("Bearer \(await accessToken())", forHTTPHeaderField: "Authorization")
                request.setValue("application/octet-stream", forHTTPHeaderField: "Content-Type")
                
                let jsondata = "{\"path\":\"\(self.convertUnicode("\(parentId)/\(uploadname)"))\",\"mode\":\"add\",\"autorename\":true,\"mute\":false,\"strict_conflict\":false}";
                
                request.setValue(jsondata, forHTTPHeaderField: "Dropbox-API-Arg")
                guard let postData = try? Data(contentsOf: target) else {
                    throw RetryError.Retry
                }
                request.httpBody = postData
                
                await uploadProgressManeger.setCallback(url: request.url!, total: Int64(fileSize), callback: progress)
                defer {
                    Task { await uploadProgressManeger.removeCallback(url: request.url!) }
                }
                
                guard let (data, urlResponse) = try? await URLSession.shared.data(for: request, delegate: self) else {
                    throw RetryError.Retry
                }
                try await checkResponse(urlResponse)
                let object = try JSONSerialization.jsonObject(with: data, options: [])
                guard let json = object as? [String: Any], let id = json["id"] as? String else {
                    throw RetryError.Retry
                }
                let viewContext = CloudFactory.shared.data.backgroundContext
                let storage = storageName ?? ""
                await viewContext.perform {
                    let fetchRequest = NSFetchRequest<RemoteData>(entityName: "RemoteData")
                    fetchRequest.predicate = NSPredicate(format: "id == %@ && storage == %@", id, storage)
                    fetchRequest.fetchLimit = 1
                    let existing = (try? viewContext.fetch(fetchRequest))?.first
                    
                    self.storeItem(item: json, existingItem: existing, parentFileId: parentId, context: viewContext)
                    try? viewContext.save()
                    print("done")
                }
                try await progress?(Int64(fileSize), Int64(fileSize))
                return id
            }, semaphore: uploadSemaphore)
        }
        catch {
            return nil
        }
    }
    
    func uploadLongFile(parentId: String, parentPath: String, uploadname: String, target: URL, progress: ((Int64, Int64) async throws -> Void)? = nil) async throws -> String? {
        do {
            return try await callWithRetry(action: { [self] in
                let attr = try FileManager.default.attributesOfItem(atPath: target.path(percentEncoded: false))
                let fileSize = attr[.size] as! UInt64
                
                let handle = try FileHandle(forReadingFrom: target)
                defer {
                    try? handle.close()
                }
                
                var session_id = ""
                var offset = 0
                var eof = false
                while !eof {
                    guard let srcData = try handle.read(upToCount: 32*1024*1024) else {
                        throw RetryError.Retry
                    }
                    
                    var request: URLRequest
                    if session_id == "" {
                        let url = "https://content.dropboxapi.com/2/files/upload_session/start"
                        
                        request = URLRequest(url: URL(string: url)!)
                        request.httpMethod = "POST"
                        request.setValue("Bearer \(await accessToken())", forHTTPHeaderField: "Authorization")
                        request.setValue("application/octet-stream", forHTTPHeaderField: "Content-Type")
                        
                        let jsondata: [String: Any] = [
                            "close": false]
                        guard let argData = try? JSONSerialization.data(withJSONObject: jsondata) else {
                            throw RetryError.Retry
                        }
                        request.setValue(String(data: argData, encoding: .utf8) ?? "", forHTTPHeaderField: "Dropbox-API-Arg")
                    }
                    else if srcData.count == 32*1024*1024 {
                        let url = "https://content.dropboxapi.com/2/files/upload_session/append_v2"
                        
                        request = URLRequest(url: URL(string: url)!)
                        request.httpMethod = "POST"
                        request.setValue("Bearer \(await accessToken())", forHTTPHeaderField: "Authorization")
                        request.setValue("application/octet-stream", forHTTPHeaderField: "Content-Type")
                        
                        let jsondata: [String: Any] = [
                            "cursor": [
                                "session_id": session_id,
                                "offset": offset
                            ],
                            "close": false]
                        guard let argData = try? JSONSerialization.data(withJSONObject: jsondata) else {
                            throw RetryError.Retry
                        }
                        request.setValue(String(data: argData, encoding: .utf8) ?? "", forHTTPHeaderField: "Dropbox-API-Arg")
                    }
                    else {
                        eof = true
                        let url = "https://content.dropboxapi.com/2/files/upload_session/finish"
                        
                        request = URLRequest(url: URL(string: url)!)
                        request.httpMethod = "POST"
                        request.setValue("Bearer \(await accessToken())", forHTTPHeaderField: "Authorization")
                        request.setValue("application/octet-stream", forHTTPHeaderField: "Content-Type")
                        
                        let jsondata = "{\"cursor\":{\"session_id\":\"\(session_id)\",\"offset\":\(offset)},\"commit\": {\"path\":\"\(self.convertUnicode("\(parentId)/\(uploadname)"))\",\"mode\":\"add\",\"autorename\":true,\"mute\":false,\"strict_conflict\":false}}";
                        request.setValue(jsondata, forHTTPHeaderField: "Dropbox-API-Arg")
                    }
                    await uploadProgressManeger.setCallback(url: request.url!, total: Int64(fileSize), callback: progress)
                    defer {
                        Task { await uploadProgressManeger.removeCallback(url: request.url!) }
                    }
                    await uploadProgressManeger.setOffset(url: request.url!, offset: Int64(offset))
                    offset += srcData.count
                    
                    guard let (data, urlResponse) = try? await URLSession.shared.upload(for: request, from: srcData, delegate: self) else {
                        throw RetryError.Retry
                    }
                    try await checkResponse(urlResponse)
                    if let object = try? JSONSerialization.jsonObject(with: data, options: []) as? [String: Any] {
                        if let e = object["error"] as? [String: Any] {
                            print(e)
                            guard let correct_offset = e["correct_offset"] as? Int else {
                                throw RetryError.Retry
                            }
                            print(correct_offset)
                            if correct_offset != offset {
                                try handle.seek(toOffset: UInt64(correct_offset))
                                offset = correct_offset
                            }
                        }
                        if let s = object["session_id"] as? String {
                            session_id = s
                        }
                        if eof {
                            guard let id = object["id"] as? String else {
                                print(object)
                                throw RetryError.Retry
                            }
                            let viewContext = CloudFactory.shared.data.backgroundContext
                            let storage = storageName ?? ""
                            await viewContext.perform {
                                let fetchRequest = NSFetchRequest<RemoteData>(entityName: "RemoteData")
                                fetchRequest.predicate = NSPredicate(format: "id == %@ && storage == %@", id, storage)
                                fetchRequest.fetchLimit = 1
                                let existing = (try? viewContext.fetch(fetchRequest))?.first
                                
                                self.storeItem(item: object, existingItem: existing, parentFileId: parentId, context: viewContext)
                                try? viewContext.save()
                                print("done")
                            }
                            try await progress?(Int64(fileSize), Int64(fileSize))
                            return id
                        }
                    }
                }
                throw RetryError.Retry
            }, semaphore: uploadSemaphore, maxCall: 3)
        }
        catch {
            return nil
        }
    }
    
    /// Escape a string for a JSON string literal in the Dropbox-API-Arg header, which must be ASCII:
    /// every non-ASCII character as \uXXXX of its UTF-16 code units (so characters beyond the BMP become a surrogate pair)
    func convertUnicode(_ str: String) -> String {
        var ret = ""
        for unit in str.utf16 {
            switch unit {
            case 0x22:
                ret += "\\\""
            case 0x5C:
                ret += "\\\\"
            case 0x20..<0x7F:
                ret.unicodeScalars.append(Unicode.Scalar(unit)!)
            default:
                ret += String(format: "\\u%04x", unit)
            }
        }
        return ret
    }

    public func urlSession(_ session: URLSession, task: URLSessionTask, didSendBodyData bytesSent: Int64, totalBytesSent: Int64, totalBytesExpectedToSend: Int64) {
        if let url = task.originalRequest?.url {
            Task {
                do {
                    try await uploadProgressManeger.progress(url: url, currnt: totalBytesSent)
                }
                catch {
                    task.cancel()
                }
            }
        }
    }
}
