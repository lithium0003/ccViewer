//
//  DrimeStorage.swift
//  RemoteCloud
//
//  Created by rei9 on 2026/12/10.
//

import Foundation
import AuthenticationServices
import os.log
import CoreData
import CryptoKit
import SwiftUI
internal import UniformTypeIdentifiers

/// Drime (https://drime.cloud)
///
/// API: https://docs.drime.cloud/  OAuth: https://docs.drime.cloud/oauth/overview
/// The id of an item is the numeric id of the file entry, as a string. The root folder is "".
public class DrimeStorage: NetworkStorage, URLSessionDataDelegate {
    public override func getStorageType() -> CloudStorages {
        return .Drime
    }

    let uploadSemaphore = Semaphore(value: 5)

    public convenience init(name: String) {
        self.init()
        service = CloudFactory.getServiceName(service: .Drime)
        storageName = name
    }

    private let clientid = SecretItems.Drime.client_id
    private let callbackUrlScheme = SecretItems.Drime.callbackUrlScheme
    private let scope = "files.read files.write folders.read folders.write"
    private let apiBase = "https://app.drime.cloud/api/v1"
    private let oauthBase = "https://app.drime.cloud/oauth"

    // Drime refuses custom URL schemes as redirect URI: the redirect goes to a loopback address,
    // where LoopbackRedirectServer passes it on to callbackUrlScheme. The port of 127.0.0.1 is ignored by Drime,
    // so the registered redirect URL is "http://127.0.0.1/oauth2redirect"
    private let redirectPath = "/oauth2redirect"
    private var redirectUri = "http://127.0.0.1/oauth2redirect"
    private var codeVerifier = ""
    private var authState = ""
    
    /// GET /users/me: the id of the user of a token, or nil when it could not be asked
    override func fetchAccountId(accessToken: String) async -> String? {
        var request = URLRequest(url: URL(string: "\(apiBase)/users/me")!)
        request.httpMethod = "GET"
        request.setValue("Bearer \(accessToken)", forHTTPHeaderField: "Authorization")
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        guard let (data, response) = try? await URLSession.shared.data(for: request),
              (response as? HTTPURLResponse)?.statusCode == 200,
              let json = try? JSONSerialization.jsonObject(with: data, options: []) as? [String: Any],
              let user = json["user"] as? [String: Any] else {
            return nil
        }
        let accountId = DrimeStorage.idString(user["id"])
        if let accountId, let email = user["email"] as? String {
            let existing = await savedAccountId()
            if existing == "" || existing == accountId {
                await saveAccountEmail(email)
            }
        }
        return accountId
    }

    /// files below this size are sent in one request, larger ones in parts straight to the object storage
    private let uploadCutoff: UInt64 = 5 * 1024 * 1024

    // MARK: - auth

    static func randomURLSafe(_ count: Int) -> String {
        var bytes = [UInt8](repeating: 0, count: count)
        _ = SecRandomCopyBytes(kSecRandomDefault, count, &bytes)
        return base64url(Data(bytes))
    }

    static func base64url(_ data: Data) -> String {
        data.base64EncodedString()
            .replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
    }

    /// a value for an application/x-www-form-urlencoded body or a query
    func formEncode(_ value: String) -> String {
        var allowed = CharacterSet.alphanumerics
        allowed.insert(charactersIn: "-._~")
        return value.addingPercentEncoding(withAllowedCharacters: allowed) ?? value
    }

    override var authURL: URL {
        let challenge = DrimeStorage.base64url(Data(SHA256.hash(data: Data(codeVerifier.utf8))))
        let query = [
            "client_id": clientid,
            "redirect_uri": redirectUri,
            "response_type": "code",
            "scope": scope,
            "state": authState,
            "code_challenge": challenge,
            "code_challenge_method": "S256",
        ].map({ "\($0.key)=\(formEncode($0.value))" }).joined(separator: "&")
        return URL(string: "\(oauthBase)/authorize?\(query)")!
    }
    override var authCallback: ASWebAuthenticationSession.Callback {
        ASWebAuthenticationSession.Callback.customScheme(callbackUrlScheme)
    }

    public override func auth(callback: @escaping (any View, CheckedContinuation<Bool, Never>) -> Void,  webAuthenticationSession: WebAuthenticationSession, selectItem: @escaping () async -> (String, String)?) async -> Bool {
        // the loopback server lives only while the user signs in
        guard let server = LoopbackRedirectServer(path: redirectPath, forwardTo: "\(callbackUrlScheme)://oauth2redirect"),
              let port = await server.start() else {
            os_log("%{public}@", log: log, type: .error, "auth(Drime:\(storageName ?? "")) loopback server failed")
            lastAuthError = "Could not start the sign-in."
            return false
        }
        defer {
            server.stop()
        }
        redirectUri = "http://127.0.0.1:\(port)\(redirectPath)"
        codeVerifier = DrimeStorage.randomURLSafe(48)
        authState = DrimeStorage.randomURLSafe(24)
        return await super.auth(callback: callback, webAuthenticationSession: webAuthenticationSession, selectItem: selectItem)
    }

    override func signIn(_ successURL: URL) async throws -> Bool {
        let items = URLComponents(string: successURL.absoluteString)?.queryItems
        // the state must be the one of this sign-in (the answer could come from another request otherwise)
        guard authState != "", items?.first(where: { $0.name == "state" })?.value == authState else {
            os_log("%{public}@", log: log, type: .error, "signIn(Drime:\(storageName ?? "")) state mismatch")
            lastAuthError = "The answer of the sign-in did not match the request."
            return false
        }
        authState = ""
        guard let code = items?.first(where: { $0.name == "code" })?.value, code != "" else {
            let error = items?.first(where: { $0.name == "error" })?.value ?? ""
            os_log("%{public}@", log: log, type: .error, "signIn(Drime:\(storageName ?? "")) no code \(error)")
            // access_denied: the user said no on the consent page, which is a cancel and not an error
            if error != "access_denied" {
                lastAuthError = "Drime did not sign in. \(error)"
            }
            return false
        }
        return await getToken(oauthToken: code)
    }

    /// POST /oauth/token. Returns the JSON and the HTTP status
    func tokenRequest(_ params: [String: String]) async -> ([String: Any], Int)? {
        var request = URLRequest(url: URL(string: "\(oauthBase)/token")!)
        request.httpMethod = "POST"
        request.setValue("application/x-www-form-urlencoded; charset=UTF-8", forHTTPHeaderField: "Content-Type")
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        request.httpBody = params.map({ "\($0.key)=\(formEncode($0.value))" }).joined(separator: "&").data(using: .utf8)
        guard let (data, response) = try? await URLSession.shared.data(for: request) else {
            return nil
        }
        let status = (response as? HTTPURLResponse)?.statusCode ?? 0
        let json = (try? JSONSerialization.jsonObject(with: data, options: [])) as? [String: Any] ?? [:]
        return (json, status)
    }

    func saveToken(json: [String: Any]) async -> Bool {
        guard let accessToken = json["access_token"] as? String, accessToken != "",
              let refreshToken = json["refresh_token"] as? String, refreshToken != "" else {
            return false
        }
        let life = (json["expires_in"] as? NSNumber)?.doubleValue ?? 3600
        await saveToken(accessToken: accessToken, refreshToken: refreshToken, tokenLife: life)
        return true
    }

    override func getToken(oauthToken: String) async -> Bool {
        os_log("%{public}@", log: log, type: .debug, "getToken(Drime:\(storageName ?? ""))")

        // a public client: no client secret, the code verifier proves that this app started the sign-in
        guard let (json, status) = await tokenRequest([
            "grant_type": "authorization_code",
            "code": oauthToken,
            "redirect_uri": redirectUri,
            "client_id": clientid,
            "code_verifier": codeVerifier,
        ]) else {
            lastAuthError = "Could not reach Drime."
            return false
        }
        codeVerifier = ""
        guard status == 200, let accessToken = json["access_token"] as? String, accessToken != "" else {
            os_log("%{public}@", log: log, type: .error, "getToken(Drime:\(storageName ?? "")) failed \(status) \(json["error"] as? String ?? "")")
            lastAuthError = "Drime did not sign in. \(json["error"] as? String ?? "\(status)")"
            return false
        }
        
        // Signing in again must be to the same user. The new tokens are saved only after that is known:
        // until then the storage is as it was. Refused tokens are revoked, so that no unused grant stays
        // at Drime (a revoke ends this sign-in only: other devices of the same user stay signed in).
        guard await acceptAccount(await fetchAccountId(accessToken: accessToken)) else {
            await revoke(json["refresh_token"] as? String ?? accessToken)
            return false
        }
        guard await saveToken(json: json) else {
            lastAuthError = "Drime did not sign in."
            return false
        }
        return true
    }

    override func refreshToken() async -> Bool {
        os_log("%{public}@", log: log, type: .debug, "refreshToken(Drime:\(storageName ?? ""))")

        let currentRefreshToken = await getRefreshToken()
        guard !currentRefreshToken.isEmpty else { return false }

        // Drime rotates the refresh token: each one works once, and the new one must be saved before any use.
        // NetworkStorage.checkToken runs one refresh at a time
        guard let (json, status) = await tokenRequest([
            "grant_type": "refresh_token",
            "refresh_token": currentRefreshToken,
            "client_id": clientid,
        ]) else {
            return false
        }
        if status == 200, await saveToken(json: json) {
            await rememberAccountIfMissing()
            return true
        }
        os_log("%{public}@", log: log, type: .error, "refreshToken(Drime:\(storageName ?? "")) failed \(status) \(json["error"] as? String ?? "")")
        if json["error"] as? String == "invalid_grant" {
            // expired (90 days), revoked, or disconnected by the user: only a new sign-in helps
            await tokenCache.clear()
            if let name = storageName {
                _ = await delKeyChain(key: "\(name)_accessToken")
                _ = await delKeyChain(key: "\(name)_refreshToken")
            }
        }
        return false
    }

    // MARK: - sign in again
    
    public override var canReauth: Bool {
        get async { true }
    }
    
    /// No refresh token: never signed in, or the refresh was refused (invalid_grant) and the tokens were dropped
    public override func needsReauth() async -> Bool {
        await getRefreshToken() == ""
    }
    
    public override func reauth(callback: @escaping (any View, CheckedContinuation<Bool, Never>) -> Void, webAuthenticationSession: WebAuthenticationSession) async -> ReauthResult {
        await reauthByAuth(callback: callback, webAuthenticationSession: webAuthenticationSession)
    }
    
    override func revokeToken(token: String) async -> Bool {
        os_log("%{public}@", log: log, type: .debug, "revokeToken(Drime:\(storageName ?? ""))")
        guard await mayRevokeRemoteToken() else { return true }

        // revoking the refresh token ends this sign-in, the access token alone only that token
        let refresh = await getRefreshToken()
        return await revoke(refresh.isEmpty ? token : refresh)
    }
    
    /// POST /oauth/revoke
    @discardableResult
    func revoke(_ token: String) async -> Bool {
        var request = URLRequest(url: URL(string: "\(oauthBase)/revoke")!)
        request.httpMethod = "POST"
        request.setValue("application/x-www-form-urlencoded; charset=UTF-8", forHTTPHeaderField: "Content-Type")
        request.httpBody = "token=\(formEncode(token))&client_id=\(formEncode(clientid))".data(using: .utf8)
        guard let (_, response) = try? await URLSession.shared.data(for: request) else {
            return false
        }
        return (response as? HTTPURLResponse)?.statusCode == 200
    }

    override func isAuthorized() async -> Bool {
        let token = await accessToken()
        guard token != "" else { return false }
        var request = URLRequest(url: URL(string: "\(apiBase)/users/me")!)
        request.httpMethod = "GET"
        request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        guard let (_, response) = try? await URLSession.shared.data(for: request) else {
            return false
        }
        return (response as? HTTPURLResponse)?.statusCode == 200
    }

    // MARK: - API call

    /// 401: refresh the token and retry. 429 and 5xx: wait and retry. Other errors are answers about the request: fail.
    func checkStatus(_ response: URLResponse?, data: Data? = nil) async throws {
        guard let http = response as? HTTPURLResponse else {
            throw RetryError.Retry
        }
        switch http.statusCode {
        case 200..<300:
            return
        case 401:
            await tokenCache.setLife(0)
            throw RetryError.Retry
        case 429:
            let wait = min(30, max(1, Double(http.value(forHTTPHeaderField: "Retry-After") ?? "") ?? 2))
            try? await Task.sleep(for: .milliseconds(Int(wait * 1000)))
            throw RetryError.Retry
        case 500...:
            throw RetryError.Retry
        default:
            let body = String(data: data?.prefix(500) ?? Data(), encoding: .utf8) ?? ""
            os_log("%{public}@", log: log, type: .error, "Drime:\(storageName ?? "") \(http.url?.path ?? "") \(http.statusCode) \(body)")
            throw RetryError.Failed
        }
    }

    /// one API call which answers with a JSON object
    func call(_ method: String, _ path: String, query: String = "", json: [String: Any]? = nil, headers: [String: String] = [:]) async throws -> [String: Any] {
        let url = URL(string: "\(apiBase)\(path)\(query.isEmpty ? "" : "?\(query)")")!
        let body = try json.map({ try JSONSerialization.data(withJSONObject: $0, options: []) })
        return try await callWithRetry(action: { [self] in
            var request = URLRequest(url: url)
            request.httpMethod = method
            request.setValue("Bearer \(await accessToken())", forHTTPHeaderField: "Authorization")
            request.setValue("application/json", forHTTPHeaderField: "Accept")
            for (key, value) in headers {
                request.setValue(value, forHTTPHeaderField: key)
            }
            if let body {
                request.setValue("application/json", forHTTPHeaderField: "Content-Type")
                request.httpBody = body
            }
            guard let (data, response) = try? await URLSession.shared.data(for: request) else {
                throw RetryError.Retry
            }
            try await checkStatus(response, data: data)
            guard let object = try? JSONSerialization.jsonObject(with: data, options: []) as? [String: Any] else {
                throw RetryError.Retry
            }
            return object
        })
    }

    /// ids are numbers in the JSON, but some answers carry them as strings
    static func idString(_ value: Any?) -> String? {
        if let s = value as? String, s != "" {
            return s
        }
        if let n = value as? NSNumber {
            return n.stringValue
        }
        return nil
    }

    /// a folder id for a JSON body: the number, or null for the root
    static func idValue(_ id: String) -> Any {
        if let n = Int64(id) {
            return n
        }
        return NSNull()
    }

    static func isItemId(_ id: String) -> Bool {
        !id.isEmpty && id.allSatisfy({ $0.isASCII && $0.isNumber })
    }

    /// "2024-01-14T08:20:00.000000Z"
    static func parseDate(_ value: Any?) -> Date? {
        guard let str = value as? String else { return nil }
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        if let date = formatter.date(from: str) {
            return date
        }
        formatter.formatOptions = [.withInternetDateTime]
        return formatter.date(from: str.replacingOccurrences(of: "\\.\\d+", with: "", options: .regularExpression))
    }

    // MARK: - list

    /// All entries of a folder ("" is the root), or nil on error
    func listFolder(folderId: String) async -> [[String: Any]]? {
        os_log("%{public}@", log: log, type: .debug, "listFolder(Drime:\(storageName ?? "") \(folderId))")

        // The folder is given by parentIds (numeric ids). When the answer holds entries of another folder,
        // the parameter was not taken: folderId is tried instead (rclone lists with it)
        for param in ["parentIds", "folderId"] {
            var result: [[String: Any]] = []
            var page = 1
            var wrongParent = false
            do {
                while true {
                    var query = "workspaceId=0&perPage=1000&page=\(page)"
                    if folderId != "" {
                        query += "&\(param)=\(folderId)"
                    }
                    let json = try await call("GET", "/drive/file-entries", query: query)
                    guard let data = json["data"] as? [[String: Any]] else {
                        return nil
                    }
                    if data.contains(where: { (DrimeStorage.idString($0["parent_id"]) ?? "") != folderId }) {
                        wrongParent = true
                        break
                    }
                    result += data
                    let current = (json["current_page"] as? NSNumber)?.intValue ?? page
                    let last = (json["last_page"] as? NSNumber)?.intValue ?? current
                    if current != page {
                        // Drime does not page past a limit, and answers with the last allowed page again
                        os_log("%{public}@", log: log, type: .error, "listFolder(Drime:\(storageName ?? "") \(folderId)) too many items: stopped at page \(current)")
                        break
                    }
                    if current >= last || data.isEmpty {
                        break
                    }
                    page += 1
                }
            }
            catch {
                return nil
            }
            if !wrongParent {
                return result
            }
            os_log("%{public}@", log: log, type: .info, "listFolder(Drime:\(storageName ?? "") \(folderId)) \(param) not taken")
            if folderId == "" {
                // the root is asked without a folder parameter: keep the entries of the root only
                break
            }
        }
        return nil
    }

    func storeItem(item: [String: Any], existingItem: RemoteData? = nil, parentFileId: String? = nil, parentPath: String? = nil, context: NSManagedObjectContext) {
        guard let id = DrimeStorage.idString(item["id"]),
              let name = item["name"] as? String else {
            return
        }
        let folder = (item["type"] as? String) == "folder"
        let size = (item["file_size"] as? NSNumber)?.int64Value ?? 0
        let ctime = DrimeStorage.parseDate(item["created_at"])
        var mtime = DrimeStorage.parseDate(item["updated_at"])
        // the modification time of the file itself, in ms, when the uploading client sent it
        if let clientTime = (item["client_last_modified"] as? NSNumber)?.doubleValue, clientTime > 0 {
            mtime = Date(timeIntervalSince1970: clientTime / 1000)
        }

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
        targetItem.name = name
        let comp = name.components(separatedBy: ".")
        if comp.count >= 1 {
            targetItem.ext = comp.last!.lowercased()
        }
        targetItem.cdate = ctime
        targetItem.mdate = mtime ?? ctime
        targetItem.folder = folder
        targetItem.size = size
        targetItem.hashstr = item["file_hash"] as? String ?? ""

        targetItem.parent = (parentFileId == nil) ? targetItem.parent : parentFileId
        if parentFileId == "" {
            targetItem.path = "\(self.storageName ?? ""):/\(name)"
        }
        else {
            let pPath = (parentPath == nil) ? targetItem.path?.components(separatedBy: "/").dropLast().joined(separator: "/") : parentPath
            if let pPath = pPath {
                targetItem.path = "\(pPath)/\(name)"
            }
        }
    }

    override func listChildren(fileId: String, path: String) async {
        guard fileId == "" || DrimeStorage.isItemId(fileId) else {
            return
        }
        guard let items = await listFolder(folderId: fileId) else { return }

        let viewContext = CloudFactory.shared.data.backgroundContext
        let storage = storageName ?? ""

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
                if let id = DrimeStorage.idString(item["id"]) {
                    let existing = existingDict.removeValue(forKey: id)
                    self.storeItem(item: item, existingItem: existing, parentFileId: fileId, parentPath: path, context: viewContext)
                }
            }

            for (_, orphan) in existingDict {
                DrimeStorage.cascadeDelete(item: orphan, in: viewContext)
            }

            try? viewContext.save()
        }
    }

    /// stores the entry of an answer over the item of objectID (or over the item with the same id, or as a new one)
    func storeAnswer(item: [String: Any], objectID: NSManagedObjectID? = nil, parentFileId: String? = nil, parentPath: String? = nil) async {
        guard let newid = DrimeStorage.idString(item["id"]) else { return }
        let viewContext = CloudFactory.shared.data.backgroundContext
        let storage = storageName ?? ""
        await viewContext.perform {
            var existing: RemoteData? = nil
            if let objectID {
                existing = try? viewContext.existingObject(with: objectID) as? RemoteData
            }
            if existing == nil {
                let fetchRequest = NSFetchRequest<RemoteData>(entityName: "RemoteData")
                fetchRequest.predicate = NSPredicate(format: "id == %@ && storage == %@", newid, storage)
                fetchRequest.fetchLimit = 1
                existing = (try? viewContext.fetch(fetchRequest))?.first
            }
            self.storeItem(item: item, existingItem: existing, parentFileId: parentFileId, parentPath: parentPath, context: viewContext)
            try? viewContext.save()
        }
    }

    func findObject(fileId: String) async -> (objectID: NSManagedObjectID?, path: String?) {
        let viewContext = CloudFactory.shared.data.backgroundContext
        let storage = storageName ?? ""
        return await viewContext.perform {
            let fetchRequest = NSFetchRequest<RemoteData>(entityName: "RemoteData")
            fetchRequest.predicate = NSPredicate(format: "id == %@ && storage == %@", fileId, storage)
            fetchRequest.fetchLimit = 1
            let item = (try? viewContext.fetch(fetchRequest))?.first
            return (item?.objectID, item?.path)
        }
    }

    // MARK: - read

    override func readFile(fileId: String, start: Int64? = nil, length: Int64? = nil) async throws -> Data? {
        guard DrimeStorage.isItemId(fileId) else {
            return nil
        }

        if let cache = await CloudFactory.shared.cache.getCache(storage: storageName!, id: fileId, offset: start ?? 0, size: length ?? -1) {
            if let data = try? Data(contentsOf: cache) {
                os_log("%{public}@", log: log, type: .debug, "hit cache(Drime:\(storageName ?? "") \(fileId) \(start ?? -1) \(length ?? -1) \((start ?? 0) + (length ?? 0))")
                return data
            }
        }

        do {
            return try await callWithRetry(action: { [self] in
                os_log("%{public}@", log: log, type: .debug, "readFile(Drime:\(storageName ?? "") \(fileId) \(start ?? -1) \(length ?? -1) \((start ?? 0) + (length ?? 0))")

                var request = URLRequest(url: URL(string: "\(apiBase)/file-entries/\(fileId)")!)
                request.httpMethod = "GET"
                request.setValue("Bearer \(await accessToken())", forHTTPHeaderField: "Authorization")
                let s = start ?? 0
                if length == nil {
                    request.setValue("bytes=\(s)-", forHTTPHeaderField: "Range")
                }
                else {
                    request.setValue("bytes=\(s)-\(s+length!-1)", forHTTPHeaderField: "Range")
                }

                guard let (data, response) = try? await URLSession.shared.data(for: request) else {
                    throw RetryError.Retry
                }
                try await checkStatus(response, data: data)
                if let length, data.count != length {
                    if (response as? HTTPURLResponse)?.statusCode == 200, s > 0 || data.count > length {
                        // the whole file came instead of the range: asking again would only repeat it
                        os_log("%{public}@", log: log, type: .error, "readFile(Drime:\(storageName ?? "") \(fileId)) Range ignored")
                        throw RetryError.Failed
                    }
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

    public override func getRaw(fileId: String) async -> RemoteItem? {
        return await NetworkRemoteItem(storage: storageName ?? "", id: fileId)
    }

    public override func getRaw(path: String) async -> RemoteItem? {
        return await NetworkRemoteItem(path: path)
    }

    // MARK: - edit

    public override func makeFolder(parentId: String, parentPath: String, newname: String) async -> String? {
        guard parentId == "" || DrimeStorage.isItemId(parentId) else {
            return nil
        }
        os_log("%{public}@", log: log, type: .debug, "makeFolder(Drime:\(storageName ?? "") \(parentId) \(newname)")

        guard let json = try? await call("POST", "/folders", query: "workspaceId=0", json: ["name": newname, "parentId": DrimeStorage.idValue(parentId)]),
              let folder = json["folder"] as? [String: Any],
              let newid = DrimeStorage.idString(folder["id"]) else {
            return nil
        }
        await storeAnswer(item: folder, parentFileId: parentId, parentPath: parentPath)
        return newid
    }

    override func deleteItem(fileId: String) async -> Bool {
        guard DrimeStorage.isItemId(fileId) else {
            return false
        }
        os_log("%{public}@", log: log, type: .debug, "deleteItem(Drime:\(storageName ?? "") \(fileId)")

        // to the trash of Drime, where the user can restore it
        guard let _ = try? await call("POST", "/file-entries/delete", json: ["entryIds": [DrimeStorage.idValue(fileId)], "deleteForever": false]) else {
            return false
        }

        let viewContext = CloudFactory.shared.data.backgroundContext
        let storage = storageName ?? ""
        await viewContext.perform {
            let fetchRequest = NSFetchRequest<RemoteData>(entityName: "RemoteData")
            fetchRequest.predicate = NSPredicate(format: "id == %@ && storage == %@", fileId, storage)
            fetchRequest.fetchLimit = 1
            if let existing = (try? viewContext.fetch(fetchRequest))?.first {
                DrimeStorage.cascadeDelete(item: existing, in: viewContext)
            }
            try? viewContext.save()
        }
        await CloudFactory.shared.cache.remove(storage: storageName!, id: fileId)
        return true
    }

    /// Renames an entry. Returns the entry
    func renameEntry(fileId: String, newname: String) async -> [String: Any]? {
        // a literal PUT is answered with an error page of the CDN (rclone has the same workaround)
        guard let json = try? await call("POST", "/file-entries/\(fileId)", query: "workspaceId=0", json: ["name": newname], headers: ["X-HTTP-Method-Override": "PUT"]) else {
            return nil
        }
        return json["fileEntry"] as? [String: Any]
    }

    override func renameItem(fileId: String, newname: String) async -> String? {
        guard DrimeStorage.isItemId(fileId) else {
            return nil
        }
        os_log("%{public}@", log: log, type: .debug, "renameItem(Drime:\(storageName ?? "") \(fileId) \(newname)")

        let (objectID, _) = await findObject(fileId: fileId)
        guard let entry = await renameEntry(fileId: fileId, newname: newname),
              let newid = DrimeStorage.idString(entry["id"]) else {
            return nil
        }
        await storeAnswer(item: entry, objectID: objectID)
        await CloudFactory.shared.cache.remove(storage: storageName!, id: fileId)
        return newid
    }

    override func changeTime(fileId: String, newdate: Date) async -> String? {
        guard DrimeStorage.isItemId(fileId) else {
            return nil
        }
        os_log("%{public}@", log: log, type: .debug, "changeTime(Drime:\(storageName ?? "") \(fileId) \(newdate)")

        let (objectID, _) = await findObject(fileId: fileId)
        guard let json = try? await call("POST", "/file-entries/\(fileId)/metadata", json: ["lastModified": Int64(newdate.timeIntervalSince1970 * 1000)]),
              (json["status"] as? String) == "success" else {
            return nil
        }
        if let objectID {
            let viewContext = CloudFactory.shared.data.backgroundContext
            await viewContext.perform {
                if let item = try? viewContext.existingObject(with: objectID) as? RemoteData {
                    item.mdate = newdate
                    try? viewContext.save()
                }
            }
        }
        return fileId
    }

    override func moveItem(fileId: String, fromParentId: String, toParentId: String) async -> String? {
        if fromParentId == toParentId { return nil }
        guard DrimeStorage.isItemId(fileId), toParentId == "" || DrimeStorage.isItemId(toParentId) else {
            return nil
        }
        os_log("%{public}@", log: log, type: .debug, "moveItem(Drime:\(storageName ?? "") \(fileId) \(fromParentId) \(toParentId)")

        let (objectID, _) = await findObject(fileId: fileId)
        var toParentPath = "\(storageName ?? ""):"
        if toParentId != "" {
            guard let path = await findObject(fileId: toParentId).path else {
                return nil
            }
            toParentPath = path
        }

        guard let json = try? await call("POST", "/file-entries/move", query: "workspaceId=0", json: ["entryIds": [DrimeStorage.idValue(fileId)], "destinationId": DrimeStorage.idValue(toParentId)]),
              let entries = json["entries"] as? [[String: Any]],
              let entry = entries.first(where: { DrimeStorage.idString($0["id"]) == fileId }) ?? entries.first,
              let newid = DrimeStorage.idString(entry["id"]) else {
            return nil
        }
        await storeAnswer(item: entry, objectID: objectID, parentFileId: toParentId, parentPath: toParentPath)
        return newid
    }

    // MARK: - upload

    /// One request with the whole file (multipart/form-data). Returns the entry
    func uploadSimple(parentId: String, uploadname: String, target: URL, fileSize: UInt64, progress: ((Int64, Int64) async throws -> Void)?) async throws -> [String: Any] {
        let handle = try FileHandle(forReadingFrom: target)
        defer {
            try? handle.close()
        }
        let tmpurl = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("\(Int.random(in: 0...0xffffffff))")

        let url = URL(string: "\(apiBase)/uploads")!
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.setValue("Bearer \(await accessToken())", forHTTPHeaderField: "Authorization")
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        let boundary = "Boundary-\(UUID().uuidString)"
        request.setValue("multipart/form-data; boundary=\(boundary)", forHTTPHeaderField: "Content-Type")

        // a quote or a line break would end the header field early (browsers send them as %22, %0D, %0A):
        // such a file is renamed to its real name after the upload
        let headerName = uploadname.replacingOccurrences(of: "\"", with: "%22").replacingOccurrences(of: "\r", with: "%0D").replacingOccurrences(of: "\n", with: "%0A")
        let ext = (uploadname as NSString).pathExtension
        let mime = UTType(filenameExtension: ext)?.preferredMIMEType ?? "application/octet-stream"

        var body = Data()
        func field(_ name: String, _ value: String) {
            body.append("--\(boundary)\r\nContent-Disposition: form-data; name=\"\(name)\"\r\n\r\n\(value)\r\n".data(using: .utf8)!)
        }
        if parentId != "" {
            field("parentId", parentId)
        }
        field("workspaceId", "0")
        body.append("--\(boundary)\r\nContent-Disposition: form-data; name=\"file\"; filename=\"\(headerName)\"\r\nContent-Type: \(mime)\r\n\r\n".data(using: .utf8)!)
        let footer = "\r\n--\(boundary)--\r\n".data(using: .utf8)!

        guard let stream = OutputStream(url: tmpurl, append: false) else {
            throw RetryError.Failed
        }
        defer {
            try? FileManager.default.removeItem(at: tmpurl)
        }
        stream.open()
        do {
            defer {
                stream.close()
            }
            func write(_ data: Data) throws {
                guard !data.isEmpty else { return }
                if data.withUnsafeBytes({ stream.write($0.baseAddress!, maxLength: data.count) }) < data.count {
                    throw RetryError.Failed
                }
            }
            try write(body)
            while let srcData = try handle.read(upToCount: 1024 * 1024), !srcData.isEmpty {
                try write(srcData)
            }
            try write(footer)
        }

        let total = Int64((try FileManager.default.attributesOfItem(atPath: tmpurl.path)[.size] as? UInt64) ?? fileSize)
        try await progress?(0, total)
        await uploadProgressManeger.setCallback(url: url, total: total, callback: progress)
        defer {
            Task { await uploadProgressManeger.removeCallback(url: url) }
        }

        let (data, response) = try await URLSession.shared.upload(for: request, fromFile: tmpurl, delegate: self)
        try await checkStatus(response, data: data)
        guard let object = try? JSONSerialization.jsonObject(with: data, options: []) as? [String: Any],
              var entry = object["fileEntry"] as? [String: Any] else {
            throw RetryError.Failed
        }
        if (entry["name"] as? String) != uploadname, let id = DrimeStorage.idString(entry["id"]),
           let renamed = await renameEntry(fileId: id, newname: uploadname) {
            entry = renamed
        }
        try await progress?(total, total)
        return entry
    }

    /// PUT of one part to its signed URL. Returns the ETag
    func uploadPart(url: URL, data: Data, offset: Int64, total: Int64, progress: ((Int64, Int64) async throws -> Void)?) async throws -> String {
        try await callWithRetry(action: { [self] in
            // the signed URL is the authorization: no token goes to the object storage
            var request = URLRequest(url: url)
            request.httpMethod = "PUT"
            request.setValue("application/octet-stream", forHTTPHeaderField: "Content-Type")

            await uploadProgressManeger.setCallback(url: url, total: total, callback: progress)
            await uploadProgressManeger.setOffset(url: url, offset: offset)
            defer {
                Task { await uploadProgressManeger.removeCallback(url: url) }
            }
            let (_, response): (Data, URLResponse)
            do {
                (_, response) = try await URLSession.shared.upload(for: request, from: data, delegate: self)
            }
            catch {
                // cancelled by the progress callback, or the line broke
                if cancelTime.timeIntervalSinceNow > 0 || Task.isCancelled {
                    throw CancellationError()
                }
                throw RetryError.Retry
            }
            guard let http = response as? HTTPURLResponse, http.statusCode == 200,
                  let etag = http.value(forHTTPHeaderField: "ETag"), etag != "" else {
                throw RetryError.Retry
            }
            return etag
        }, maxCall: 5)
    }

    /// The file in parts, sent straight to the object storage, then registered as an entry. Returns the entry
    func uploadMultipart(parentId: String, uploadname: String, target: URL, fileSize: UInt64, progress: ((Int64, Int64) async throws -> Void)?) async throws -> [String: Any] {
        let handle = try FileHandle(forReadingFrom: target)
        defer {
            try? handle.close()
        }
        // the API fails with an empty extension (rclone sends "bin" too)
        var ext = (uploadname as NSString).pathExtension
        let mime = UTType(filenameExtension: ext)?.preferredMIMEType ?? "application/octet-stream"
        if ext.isEmpty {
            ext = "bin"
        }
        let parent = DrimeStorage.idValue(parentId)
        let total = Int64(fileSize)

        // parts of 8 MiB, or larger to stay below 10,000 parts
        let MiB: UInt64 = 1024 * 1024
        let partSize = Int(max(8 * MiB, (fileSize / 9000 / MiB + 1) * MiB))

        let created = try await call("POST", "/s3/multipart/create", json: [
            "filename": uploadname, "mime": mime, "size": fileSize, "extension": ext,
            "parentId": parent, "relativePath": uploadname, "workspaceId": 0,
        ])
        guard let key = created["key"] as? String, let uploadId = created["uploadId"] as? String else {
            throw RetryError.Failed
        }

        do {
            try await progress?(0, total)
            var parts: [[String: Any]] = []
            var offset: Int64 = 0
            var partNumber = 1
            while offset < total {
                guard let data = try handle.read(upToCount: partSize), !data.isEmpty else {
                    throw RetryError.Failed
                }
                // signed just before use: a signed URL expires
                let signed = try await call("POST", "/s3/multipart/batch-sign-part-urls", json: ["key": key, "uploadId": uploadId, "partNumbers": [partNumber]])
                guard let urls = signed["urls"] as? [[String: Any]],
                      let urlStr = urls.first(where: { ($0["partNumber"] as? NSNumber)?.intValue == partNumber })?["url"] as? String,
                      let url = URL(string: urlStr) else {
                    throw RetryError.Failed
                }
                let etag = try await uploadPart(url: url, data: data, offset: offset, total: total, progress: progress)
                parts.append(["PartNumber": partNumber, "ETag": etag])
                offset += Int64(data.count)
                partNumber += 1
                try await progress?(offset, total)
            }

            _ = try await call("POST", "/s3/multipart/complete", json: ["key": key, "uploadId": uploadId, "parts": parts])
            let registered = try await call("POST", "/s3/entries", json: [
                "filename": key.components(separatedBy: "/").last ?? key, "size": fileSize,
                "clientName": uploadname, "clientMime": mime, "clientExtension": ext,
                "parentId": parent, "relativePath": uploadname, "workspaceId": 0,
            ])
            guard let entry = registered["fileEntry"] as? [String: Any] else {
                throw RetryError.Failed
            }
            return entry
        }
        catch {
            // do not leave the parts in the storage
            _ = try? await call("POST", "/s3/multipart/abort", json: ["key": key, "uploadId": uploadId])
            throw error
        }
    }

    override func uploadFile(parentId: String, uploadname: String, target: URL, progress: ((Int64, Int64) async throws -> Void)? = nil) async throws -> String? {
        defer {
            try? FileManager.default.removeItem(at: target)
        }

        guard parentId == "" || DrimeStorage.isItemId(parentId) else {
            return nil
        }
        do {
            return try await callWithRetry(action: { [self] in
                os_log("%{public}@", log: log, type: .debug, "uploadFile(Drime:\(storageName ?? "") \(uploadname)->\(parentId) \(target)")

                let attr = try FileManager.default.attributesOfItem(atPath: target.path(percentEncoded: false))
                let fileSize = attr[.size] as! UInt64

                var parentPath = "\(storageName ?? ""):"
                if parentId != "" {
                    parentPath = await getParentPath(parentId: parentId) ?? parentPath
                }

                // Drime keeps an existing file of the same name: the new file is added beside it
                let entry: [String: Any]
                if fileSize < uploadCutoff {
                    entry = try await uploadSimple(parentId: parentId, uploadname: uploadname, target: target, fileSize: fileSize, progress: progress)
                }
                else {
                    entry = try await uploadMultipart(parentId: parentId, uploadname: uploadname, target: target, fileSize: fileSize, progress: progress)
                }
                guard let newid = DrimeStorage.idString(entry["id"]) else {
                    throw RetryError.Failed
                }
                await storeAnswer(item: entry, parentFileId: parentId, parentPath: parentPath)
                return newid
            }, semaphore: uploadSemaphore, maxCall: 3)
        }
        catch {
            return nil
        }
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
