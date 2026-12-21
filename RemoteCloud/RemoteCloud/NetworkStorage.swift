//
//  NetworkStorage.swift
//  RemoteCloud
//
//  Created by rei6 on 2019/03/13.
//  Copyright © 2019 lithium03. All rights reserved.
//

import Foundation
import CoreData
import os.log
import SwiftUI
import AuthenticationServices

struct WebLoginView: View {
    let webAuthenticationSession: WebAuthenticationSession
    let url: URL
    let callback: ASWebAuthenticationSession.Callback
    let additionalHeaderFields: [String: String]

    let signIn: (URL) async throws -> Bool
    let authContinuation: CheckedContinuation<Bool, Never>

    var body: some View {
        ProgressView("Connecting...")
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .task {
                try? await Task.sleep(for: .seconds(1))
                do {
                     // Perform the authentication and await the result.
                    let urlWithToken = try await webAuthenticationSession.authenticate(using: url, callback: callback, preferredBrowserSession: .ephemeral, additionalHeaderFields: additionalHeaderFields)
                     // Call the method that completes the authentication using the
                     // returned URL.
                    guard try await signIn(urlWithToken) else {
                        authContinuation.resume(returning: false)
                        return
                    }
                    authContinuation.resume(returning: true)
                 } catch {
                     // Respond to any authorization errors.
                     print(error)
                     authContinuation.resume(returning: false)
                 }
            }
    }
}

public class NetworkStorage: RemoteStorageBase {
    actor URLProgressManeger {
        var callbacks: [String: ((Int64, Int64) async throws -> Void)?] = [:]
        var offsets: [String: Int64] = [:]
        var totals: [String: Int64] = [:]

        func progress(url: URL, currnt: Int64) async throws {
            if let callback = callbacks[url.absoluteString] {
                if let offset = offsets[url.absoluteString], let total = totals[url.absoluteString] {
                    try await callback?(currnt+offset, total)
                }
            }
        }
        
        func setCallback(url: URL, total: Int64, callback: ((Int64, Int64) async throws -> Void)?) {
            callbacks[url.absoluteString] = callback
            offsets[url.absoluteString] = 0
            totals[url.absoluteString] = total
        }
        
        func setOffset(url: URL, offset: Int64) {
            offsets[url.absoluteString] = offset
        }
        
        func removeCallback(url: URL) {
            callbacks[url.absoluteString] = nil
            offsets[url.absoluteString] = nil
            totals[url.absoluteString] = nil
        }
    }
    let uploadProgressManeger = URLProgressManeger()
    
    actor TokenCache {
        var access = ""
        var refresh = ""
        var date: Date = Date(timeIntervalSince1970: 0)
        var life: TimeInterval = 0
        
        func setAccess(_ t: String) { access = t }
        func setRefresh(_ t: String) { refresh = t }
        func setToken(access: String, refresh: String) {
            self.access = access
            self.refresh = refresh
            self.date = Date()
        }
        func setLife(_ l: TimeInterval) { life = l }
        
        // one refresh at a time: concurrent calls share it instead of each refreshing
        // (with rotating refresh tokens a parallel refresh could leave an older token saved)
        var refreshing: Task<Bool, Never>?
        func refreshTask(_ make: @Sendable () -> Task<Bool, Never>) -> Task<Bool, Never> {
            if let refreshing {
                return refreshing
            }
            let task = make()
            refreshing = task
            return task
        }
        func endRefresh(_ task: Task<Bool, Never>) {
            if refreshing == task {
                refreshing = nil
            }
        }
        
        func clear() {
            access = ""
            refresh = ""
            date = Date(timeIntervalSince1970: 0)
            life = 0
        }
    }
    let tokenCache = TokenCache()
    
    let callSemaphore = Semaphore(value: 5)
    let callWait = 0.2
    
    func accessToken() async -> String {
        let cached = await tokenCache.access
        if cached != "" {
            return cached
        }
        if let name = storageName {
            if let token = await getKeyChain(key: "\(name)_accessToken") {
                await tokenCache.setAccess(token)
            }
            return await tokenCache.access
        }
        else {
            return ""
        }
    }
    
    func getRefreshToken() async -> String {
        let cached = await tokenCache.refresh
        if cached != "" {
            return cached
        }
        if let name = storageName {
            if let token = await getKeyChain(key: "\(name)_refreshToken") {
                await tokenCache.setRefresh(token)
            }
            return await tokenCache.refresh
        }
        else {
            return ""
        }
    }
    
    enum RetryError: Error {
        case Failed
        case Retry
    }

    func callWithRetry<T>(action: @escaping () async throws -> T, callcount: Int = 0, semaphore: Semaphore? = nil, maxCall: Int = 20) async throws -> T {
        let semaphore = semaphore ?? callSemaphore
        if callcount > maxCall {
            throw RetryError.Failed
        }
        if cancelTime.timeIntervalSinceNow > 0 {
            throw CancellationError()
        }
        if await semaphore.wait(timeout: .seconds(5)) == .timeout {
            if cancelTime.timeIntervalSinceNow > 0 {
                cancelTime = Date(timeIntervalSinceNow: 0.1)
                try await Task.sleep(for: .milliseconds(100))
                throw CancellationError()
            }
            try? await Task.sleep(for: .milliseconds(Int(1000 * (callWait + Double.random(in: 0..<callWait)))))
            return try await callWithRetry(action: action, callcount: callcount+1, semaphore: semaphore, maxCall: maxCall)
        }
        guard await checkToken() else {
            await semaphore.signal()
            throw RetryError.Failed
        }
        do {
            do {
                let ret = try await action()
                await semaphore.signal()
                return ret
            }
            catch {
                await semaphore.signal()
                throw error
            }
        }
        catch RetryError.Retry {
            try? await Task.sleep(for: .milliseconds(Int(1000 * (callWait + Double.random(in: 0..<callWait)))))
            return try await callWithRetry(action: action, callcount: callcount+1, semaphore: semaphore, maxCall: maxCall)
        }
    }
    
    var authURL: URL {
        URL(string: "https://example.com/oauth/authorize")!
    }
    var authCallback: ASWebAuthenticationSession.Callback {
        ASWebAuthenticationSession.Callback.customScheme("com.example.app")
    }
    var additionalHeaderFields: [String: String] {
        return [:]
    }

    func signIn(_: URL) async throws -> Bool {
        fatalError("signIn not implemented")
    }

    public override func auth(callback: @escaping (any View, CheckedContinuation<Bool, Never>) -> Void,  webAuthenticationSession: WebAuthenticationSession, selectItem: @escaping () async -> (String, String)?) async -> Bool {
        // after a refusal the access token may still work for a while: that is not a sign-in to keep
        if !forceSignIn {
            if await checkToken() {
                return true
            }
            if await isAuthorized() {
                return true
            }
        }
        let authRet = await withCheckedContinuation { authContinuation in
            Task {
                let presentRet = await withCheckedContinuation { continuation in
                    callback(WebLoginView(webAuthenticationSession: webAuthenticationSession, url: authURL, callback: authCallback, additionalHeaderFields: additionalHeaderFields, signIn: signIn(_:), authContinuation: authContinuation),  continuation)
                }
                guard presentRet else {
                    authContinuation.resume(returning: false)
                    return
                }
            }
        }
        return authRet
    }

    public override func logout() async {
        if let name = storageName {
            if let aToken = await getKeyChain(key: "\(name)_accessToken") {
                await revokeToken(token: aToken)
            }
            let _ = await delKeyChain(key: "\(name)_accessToken")
            let _ = await delKeyChain(key: "\(name)_refreshToken")
            let _ = await delKeyChain(key: "\(name)_accountId")
            let _ = await delKeyChain(key: "\(name)_accountEmail")
            await tokenCache.clear()
        }
        cache_accountId = ""
        cache_accountEmail = ""
        reauthRefused = false
        await super.logout()
    }
    
    // MARK: - sign in again (storages with a web sign-in)
    
    /// The service refused the saved sign-in (not: could not be reached). Kept in memory only:
    /// after a restart the first call finds it out again.
    var reauthRefused = false
    /// auth() shows the sign-in without trying the saved one first
    var forceSignIn = false
    /// Why the last sign-in did not work. nil when the user just closed it.
    var lastAuthError: String?

    public override func lastAuthErrorMessage() async -> String? {
        lastAuthError
    }
    /// The last sign-in was to another account than the one of this storage.
    var signedInDifferentAccount = false
    
    /// The id of the account this storage was signed in with. Signing in again must be to the same account:
    /// the cached items, and the storages made on this one, hold ids of that account's drive.
    var cache_accountId = ""
    func savedAccountId() async -> String {
        if cache_accountId != "" {
            return cache_accountId
        }
        if let name = storageName, let id = await getKeyChain(key: "\(name)_accountId") {
            cache_accountId = id
        }
        return cache_accountId
    }
    
    /// false while another registered storage of this service may hold a grant of the same account.
    func mayRevokeRemoteToken() async -> Bool {
        var peers: [(service: CloudStorages, accountId: String?)] = []
        for (_, storage) in await CloudFactory.shared.storageList.get() {
            guard let other = storage as? NetworkStorage, other !== self else { continue }
            peers.append((other.getStorageType(), await other.savedAccountId()))
        }
        return shouldRevokeRemoteToken(provider: getStorageType(), accountId: await savedAccountId(), survivingPeers: peers)
    }

    func saveAccountId(_ id: String) async {
        guard let name = storageName, id != "" else { return }
        cache_accountId = id
        _ = await setKeyChain(key: "\(name)_accountId", value: id)
    }

    var cache_accountEmail = ""
    func savedAccountEmail() async -> String {
        if cache_accountEmail != "" {
            return cache_accountEmail
        }
        if let name = storageName, let email = await getKeyChain(key: "\(name)_accountEmail") {
            cache_accountEmail = email
        }
        return cache_accountEmail
    }

    func saveAccountEmail(_ email: String) async {
        guard let name = storageName, email != "" else { return }
        cache_accountEmail = email
        _ = await setKeyChain(key: "\(name)_accountEmail", value: email)
    }

    public override func connectionSummary() async -> LocationConnectionSummary {
        let email = await savedAccountEmail()
        if !email.isEmpty {
            return LocationConnectionSummary(account: email)
        }
        let id = await savedAccountId()
        return LocationConnectionSummary(account: id.isEmpty ? nil : id)
    }
    
    /// Asks the service for the id of the account of a token. nil when it could not be asked.
    func fetchAccountId(accessToken: String) async -> String? {
        return nil
    }
    
    /// To be called with the account of a new sign-in, before any of it is saved.
    /// false: the sign-in must be dropped (another account, or the account could not be confirmed).
    /// A storage without a saved account takes this one.
    func acceptAccount(_ id: String?) async -> Bool {
        let expected = await savedAccountId()
        if expected == "" {
            if let id {
                await saveAccountId(id)
            }
            return true
        }
        guard let id, id != "" else {
            lastAuthError = "Could not confirm the account."
            return false
        }
        guard id == expected else {
            os_log("%{public}@", log: log, type: .error, "sign in again(\(service ?? ""):\(storageName ?? "")) another account")
            signedInDifferentAccount = true
            return false
        }
        return true
    }
    
    /// A storage signed in before the account id was kept: remember it while the tokens work.
    func rememberAccountIfMissing() async {
        guard await savedAccountId() == "" else { return }
        let token = await accessToken()
        guard token != "", let id = await fetchAccountId(accessToken: token) else { return }
        await saveAccountId(id)
    }
    
    /// reauth() for the storages which sign in with auth(): auth returns at once while the saved sign-in works,
    /// and getToken checks the account with acceptAccount before it saves the tokens.
    func reauthByAuth(callback: @escaping (any View, CheckedContinuation<Bool, Never>) -> Void, webAuthenticationSession: WebAuthenticationSession) async -> ReauthResult {
        lastAuthError = nil
        signedInDifferentAccount = false
        forceSignIn = reauthRefused
        defer {
            forceSignIn = false
        }
        if await auth(callback: callback, webAuthenticationSession: webAuthenticationSession, selectItem: { nil }) {
            reauthRefused = false
            return .success
        }
        if signedInDifferentAccount {
            return .differentAccount
        }
        if let lastAuthError {
            return .failed(lastAuthError)
        }
        return .cancelled
    }

    func checkToken() async -> Bool {
        let d = Date()
        let cDate = await tokenCache.date
        let cLife = await tokenCache.life
        
        os_log("%{public}@", log: log, type: .debug, "\(d) \(cDate),\(cLife)")
        
        if cDate < d, cLife > 0, d < cDate + cLife / 2 {
            return true
        }
        else if await getRefreshToken() == "" {
            return false
        }
        else {
            let task = await tokenCache.refreshTask { Task { await self.refreshToken() } }
            let ret = await task.value
            await tokenCache.endRefresh(task)
            return ret
        }
    }
    
    /// A 401 means the access token was revoked or expired early: make the next checkToken refresh it, and retry this call.
    /// A refresh that fails (revoked refresh token) makes callWithRetry fail instead of retrying with the same token.
    /// A 409 is an answer about the request itself (Dropbox: not found, already exists...; OneDrive: name conflict),
    /// which would only repeat: fail at once instead of retrying it.
    func checkResponse(_ response: URLResponse?) async throws {
        switch (response as? HTTPURLResponse)?.statusCode {
        case 401:
            await tokenCache.setLife(0)
            throw RetryError.Retry
        case 409:
            throw RetryError.Failed
        default:
            break
        }
    }
    
    func saveToken(accessToken: String, refreshToken: String, tokenLife: TimeInterval = 0) async -> Void {
        if let name = storageName {
            guard accessToken != "" && refreshToken != "" else {
                return
            }
            os_log("%{public}@", log: log, type: .info, "saveToken")
            await tokenCache.setToken(access: accessToken, refresh: refreshToken)
            if tokenLife > 0 {
                await tokenCache.setLife(tokenLife)
            }
            _ = await setKeyChain(key: "\(name)_accessToken", value: accessToken)
            _ = await setKeyChain(key: "\(name)_refreshToken", value: refreshToken)
        }
    }
    
    func isAuthorized() async -> Bool {
        return false
    }
    
    func getToken(oauthToken: String) async -> Bool {
        return false
    }
    
    func refreshToken() async -> Bool {
        return false
    }
    
    @discardableResult
    func revokeToken(token: String) async -> Bool {
        return false
    }
    
}

public class NetworkRemoteItem: RemoteItem {
    let remoteStorage: RemoteStorageBase
    
    override init?(storage: String, id: String) async {
        guard let s = await CloudFactory.shared.storageList.get(storage) as? RemoteStorageBase else {
            return nil
        }
        remoteStorage = s
        await super.init(storage: storage, id: id)
    }
    
    public override func open() async -> RemoteStream {
        return await RemoteNetworkStream(remote: self)
    }
}

public class SlotStream: RemoteStream {
    static let slotcount = 20
    static let slotadvance: Int64 = 5
    static let bufSize:Int64 = 1*1024*1024
    // slots read ahead of the requested one. 0 for a reader that picks small parts (thumbnail) to save traffic
    public var readAhead: Int64 = SlotStream.slotadvance
    public private(set) var error = false

    public func setErrorSync() {
        guard !error else { return }
        self.error = true
        closeSync()
    }

    public func setError() async {
        guard !error else { return }
        self.error = true
        await close()
    }
    
    let waitlist = WaitListManager()
    let initialized = InitialManager()
    let buffer: BufferManager
    
    actor InitialManager {
        private var initialized = false
        private var waiters: [UUID: CheckedContinuation<Void, Never>] = [:]
        private var idlist: [UUID] = []
        public enum waitResult {
            case timeout
            case success
        }
        
        public func wait() async {
            await wait(id: UUID())
        }
        
        func wait(id: UUID) async {
            if initialized { return }
            await withCheckedContinuation {
                idlist.append(id)
                waiters[id] = $0
            }
        }
        
        @discardableResult
        public func wait(timeout: ContinuousClock.Instant.Duration) async -> waitResult {
            if initialized { return .success }
            let id = UUID()
            return await withTaskGroup(of: waitResult.self) { group in
                group.addTask {
                    await self.wait(id: id)
                    return .success
                }
                group.addTask {
                    try? await Task.sleep(for: timeout)
                    return .timeout
                }
                let v = await group.next()!
                group.cancelAll()
                if v == .timeout {
                    if let i = idlist.firstIndex(of: id) {
                        idlist.remove(at: i)
                    }
                    waiters[id]?.resume()
                    waiters.removeValue(forKey: id)
                }
                return v
            }
        }
        
        public func signal() {
            initialized = true
            for id in idlist {
                waiters[id]?.resume()
                waiters.removeValue(forKey: id)
            }
            idlist.removeAll()
        }
    }

    actor BufferManager {
        let size: Int64
        var read_start: Int64 = 0
        var read_end: Int64 = 0
        var buffer: [Int64:Data] = [:]
        
        init(size: Int64) {
            self.size = size
        }

        func read(position : Int64, length: Int, read_start: Int64, read_end: Int64) -> Data {
            var ret = Data()
            var len = length
            var p = position
            self.read_start = read_start
            self.read_end = read_end

            for key in Array(buffer.keys).sorted() {
                guard let buf = buffer[key] else {
                    continue
                }
                if key <= p && p < key+Int64(buf.count) {
                    let s = Int(p - key)
                    let l = (len + s > buf.count) ? buf.count : len + s
                    ret += buf.subdata(in: s..<l)
                    len -= l-s
                    p += Int64(l-s)
                }
                if len == 0 {
                    break
                }
            }
            assert(len == 0)
            disposeBuffer()
            return ret
        }
        
        func store(pos: Int64, data: Data) {
            buffer[pos] = data
        }
        
        func dataAvailable(pos: ClosedRange<Int64>) -> Bool {
            // available when one buffer covers the whole range: key <= lowerBound && key + count - 1 >= upperBound
            return !buffer.allSatisfy({ $0.key > pos.lowerBound || $0.key + Int64($0.value.count) <= pos.upperBound })
        }

        func disposeBuffer() {
            if read_start < SlotStream.bufSize * 2 || read_end > size - SlotStream.bufSize*2 {
                return
            }
            if buffer.count > SlotStream.slotcount {
                let del = buffer.keys.sorted().filter({ $0 > SlotStream.bufSize*4 }).filter({ $0 < size - SlotStream.bufSize*5 })
                let target = del.map({ ($0, max(read_start - SlotStream.bufSize - $0, $0 - read_end + SlotStream.bufSize*SlotStream.slotadvance)) }).sorted(by: { $0.1 > $1.1 })
                for (d, dist) in target {
                    if dist < 0 {
                        break
                    }
                    buffer[d] = nil
                    if buffer.count <= SlotStream.slotcount {
                       break
                    }
                }
            }
        }
    }

    actor WaitListManager {
        var waitlist: [Int64] = []
        
        func add(_ pos: Int64) -> Bool {
            if waitlist.contains(pos) {
                return false
            }
            waitlist.append(pos)
            return true
        }
        
        func done(_ pos: Int64) {
            waitlist.removeAll(where: { $0 == pos })
        }
    }
    
    override init(size: Int64) async {
        buffer = BufferManager(size: size)
        await super.init(size: size)
        await fillHeader()
        await firstFill()
    }

    override public func preload(position: Int64, length: Int) async {
        let len1 = (position + Int64(length) < size) ? Int64(length) : size - position
        let read_start = position
        let read_end = position + len1 - 1
        for p in read_start/SlotStream.bufSize...read_end/SlotStream.bufSize+SlotStream.slotadvance {
            Task {
                await fillBuffer(slot: p)
            }
        }
    }
    
    func fillHeader() async {
        await initialized.signal()
    }

    func firstFill() async {
        await withTaskGroup() { group in
            group.addTask { [self] in
                let pos1 = Int64(0)
                let pos2 = Int64(min(size-1, SlotStream.bufSize - 1))
                guard pos1 <= pos2 else {
                    return
                }
                _ = await waitlist.add(pos1)
                await subFillBuffer(pos: pos1...pos2)
            }
            if size / SlotStream.bufSize > 0 {
                group.addTask { [self] in
                    let slot = size / SlotStream.bufSize
                    let pos1 = slot * SlotStream.bufSize
                    let pos2 = min(size-1, (slot+1) * SlotStream.bufSize - 1)
                    guard pos1 <= pos2 else {
                        return
                    }
                    _ = await waitlist.add(pos1)
                    await subFillBuffer(pos: pos1...pos2)
                }
            }
        }
    }

    func subFillBuffer(pos: ClosedRange<Int64>) async {
        print("error on implimant")
        await setError()
    }
    
    func fillBuffer(slot: Int64) async {
        if slot >= 0 && slot * SlotStream.bufSize < size {
            let slot2 = min(slot+readAhead, size / SlotStream.bufSize)
            for i in slot...slot2 {
                let pos1 = i * SlotStream.bufSize
                let pos2 = min(size-1, (i+1) * SlotStream.bufSize - 1)
                if isLive, pos1 >= 0, pos1 < size, await !buffer.dataAvailable(pos: pos1...pos2) {
                    guard await waitlist.add(pos1) else {
                        continue
                    }
                    await subFillBuffer(pos: pos1...pos2)
                    await waitlist.done(pos1)
                }
            }
        }
    }
    
    func subRead(position : Int64, length: Int) async throws -> Data? {
        if position >= size {
            return nil
        }
        if size <= 0 {
            return nil
        }
        let len1 = (position + Int64(length) < size) ? Int64(length) : size - position
        let read_start = position
        let read_end = position + len1 - 1
        let start = Date()
        while !error && isLive {
            var done = true
            do {
                for p in read_start/SlotStream.bufSize...(read_end/SlotStream.bufSize) {
                    let pos1 = p * SlotStream.bufSize
                    let pos2 = min(size-1, (p+1) * SlotStream.bufSize - 1)
                    let slotdone = await buffer.dataAvailable(pos: pos1...pos2)
                    if !slotdone {
                        Task.detached(priority: .high) {
                            await self.fillBuffer(slot: p)
                        }
                    }
                    done = done && slotdone
                }
                if done {
                    break
                }
                try await Task.sleep(for: .milliseconds(100))
                // Give up when the data does not come for 40 s: a 1 MiB slot at about 32 KB/s (enough for music),
                // sharing the line with the slots read ahead. A dead line fails earlier, in the network layer.
                if start.timeIntervalSinceNow < min(-40, Double(length) * -1e-4) {
                    print("error on timeout")
                    throw CancellationError()
                }
            }
            catch {
                print(error)
                await setError()
                return nil
            }
        }
        if error || !isLive {
            return nil
        }
        return await buffer.read(position: position, length: Int(len1), read_start: read_start, read_end: read_end)
    }

    override public func read(position : Int64 = 0, length: Int = -1, onProgress: ((Int) async throws ->Void)? = nil) async throws -> Data? {
        if error {
            return nil
        }
        guard await initialized.wait(timeout: .seconds(30)) == .success else {
            return nil
        }
        var data = Data()
        if position >= size {
            return data
        }
        let length = length < 0 ? size - position : min(size - position, Int64(length))
        for p in stride(from: position, to: position + length, by: 32 * 1024) {
            try Task.checkCancellation()
            let len = min(position + length - p, 32*1024)
            if !isLive { return nil }
            guard let d = try await subRead(position: p, length: Int(len)) else {
                return nil
            }
            data.append(d)
            try await onProgress?(Int(p))
        }
        return data
    }
}


public class RemoteNetworkStream: SlotStream {
    let remote: NetworkRemoteItem

    init(remote: NetworkRemoteItem) async {
        self.remote = remote
        await super.init(size: remote.size)
    }

    override func cancelInternal() async {
        await remote.cancel()
    }
    
    override func subFillBuffer(pos: ClosedRange<Int64>) async {
        guard pos.lowerBound >= 0 else { return }
        if isLive, await !buffer.dataAvailable(pos: pos) {
            let len = min(size-1, pos.upperBound) - max(0, pos.lowerBound) + 1
            let data = try? await remote.remoteStorage.readFile(fileId: remote.id, start: pos.lowerBound, length: len)
            if let data = data {
                await buffer.store(pos: pos.lowerBound, data: data)
            }
            else {
                print("error on readFile")
                await setError()
            }
        }
    }
}
