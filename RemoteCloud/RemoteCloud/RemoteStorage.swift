//
//  RemoteStorage.swift
//  ccViewer
//
//  Created by rei6 on 2019/03/09.
//  Copyright © 2019 lithium03. All rights reserved.
//

import Foundation
import os.log
import CoreData
import SwiftUI
import AuthenticationServices
import Combine

func DummyView() -> some View {
    Color.clear
}

public protocol RemoteStorage {
    func auth(callback: @escaping (any View, CheckedContinuation<Bool, Never>) -> Void, webAuthenticationSession: WebAuthenticationSession, selectItem: @escaping () async -> (String, String)?) async -> Bool
    func logout() async
    
    func list(fileId: String) async
    func list(path: String) async
    
    func read(fileId: String, start: Int64?, length: Int64?) async throws -> Data?
    
    func mkdir(parentId: String, newname: String) async -> String?
    func delete(fileId: String) async -> Bool
    func rename(fileId: String, newname: String) async -> String?
    func chagetime(fileId: String, newdate: Date) async -> String?
    func move(fileId: String, fromParent: String, toParent: String) async -> String?

    func upload(parentId: String, uploadname: String, target: URL, progress: ((Int64, Int64) async throws -> Void)?) async throws -> String?
    
    func get(fileId: String) async -> RemoteItem?
    func get(path: String) async -> RemoteItem?

    func config() -> String
    func getStorageType() -> CloudStorages
    
    func cancel() async
    
    func targetIsMovable(srcFileId: String, dstFileId: String) async -> Bool

    var rootName: String { get }

    /// Whether this storage can sign in again while staying registered. When false, reauth is never offered.
    var canReauth: Bool { get async }
    /// The service refused the saved sign-in (expired, revoked, key removed): only a new sign-in helps.
    /// A line that is down is not a reason: this is true only after a definite refusal.
    func needsReauth() async -> Bool
    /// Signs in again to the same account or server. It is a contract for every storage that
    /// - nothing saved is changed unless the new sign-in works,
    /// - a sign-in to another account or server is refused (.differentAccount),
    /// - the storage stays registered, whatever the result.
    func reauth(callback: @escaping (any View, CheckedContinuation<Bool, Never>) -> Void, webAuthenticationSession: WebAuthenticationSession) async -> ReauthResult
    /// Why the last sign-in failed, to show the user. nil when unknown or the user closed it.
    func lastAuthErrorMessage() async -> String?
    /// Non-secret connection details (account for cloud providers, host/user for servers) for display in the locations list.
    func connectionSummary() async -> LocationConnectionSummary
}

public struct LocationConnectionSummary: Equatable, Sendable {
    public let account: String?
    public let host: String?
    public let user: String?
    public let path: String?

    public init(account: String? = nil, host: String? = nil, user: String? = nil, path: String? = nil) {
        self.account = account?.isEmpty == true ? nil : account
        self.host = host?.isEmpty == true ? nil : host
        self.user = user?.isEmpty == true ? nil : user
        self.path = path?.isEmpty == true ? nil : path
    }
}

public enum ReauthResult: Sendable {
    case success
    /// the user closed the sign-in
    case cancelled
    /// with a message to show
    case failed(String)
    /// signed in, but not to the account or server of this storage
    case differentAccount
}

public class RemoteItem {
    public let storage: String
    public let id: String
    public let name: String
    public let ext: String
    public let internal_size: Int64
    public let path: String
    public let parent: String
    public let parentDate: Date?
    public let isFolder: Bool
    public let mDate: Date?
    public let cDate: Date?
    public let substart: Int64
    public let subend: Int64
    public let subid: String?
    let service: RemoteStorage

    public var size: Int64 {
        internal_size
    }
    
    init?(storage: String, id: String) async {
        self.storage = storage
        self.id = id
        guard let service = await CloudFactory.shared.storageList.get(storage) else {
            return nil
        }
        self.service = service
        if id == "" {
            self.name = ""
            self.ext = ""
            self.internal_size = 0
            self.path = "\(storage):/"
            self.parent = ""
            self.parentDate = nil
            self.isFolder = true
            self.mDate = nil
            self.cDate = nil
            self.substart = -1
            self.subend = -1
            self.subid = nil
        }
        else {
            let item1 = await CloudFactory.shared.data.getData(storage: storage, fileId: id)
            guard let origin = item1 else {
                return nil
            }
            guard let name = origin.name else {
                return nil
            }
            self.name = name
            self.ext = origin.ext?.lowercased() ?? ""
            self.internal_size = origin.size
            guard let path = origin.path else {
                return nil
            }
            self.path = path
            guard let parent = origin.parent else {
                return nil
            }
            self.isFolder = origin.folder
            self.parent = parent
            self.parentDate = origin.parentDate
            self.mDate = origin.mdate
            self.cDate = origin.cdate
            self.substart = origin.substart
            self.subend = origin.subend
            self.subid = origin.subid
        }
    }
    
    convenience init?(path: String) async {
        guard let origin = await CloudFactory.shared.data.getData(path: path) else {
            return nil
        }
        guard let storage = origin.storage else {
            return nil
        }
        guard let id = origin.id else {
            return nil
        }
        await self.init(storage: storage, id: id)
    }
    
    public func list(force: Bool = false) async -> [RemoteDataDTO] {
        if force {
            await service.list(fileId: id)
        }
        let items = await CloudFactory.shared.data.listData(storage: storage, parentID: id)
        if items.isEmpty, !force {
            await service.list(fileId: id)
            return await CloudFactory.shared.data.listData(storage: storage, parentID: id)
        }
        return items
    }
    
    public func open() async -> RemoteStream {
        return await RemoteStream(size: 0)
    }
    
    public func cancel() async {
        await service.cancel()
    }
    
    public func mkdir(newname: String) async -> String? {
        if isFolder {
            return await service.mkdir(parentId: id, newname: newname)
        }
        else {
            return nil
        }
    }
    
    public func delete() async -> Bool {
        await service.delete(fileId: id)
    }
    
    public func rename(newname: String) async -> String? {
        await service.rename(fileId: id, newname: newname)
    }
    
    public func changetime(newdate: Date) async -> String? {
        await service.chagetime(fileId: id, newdate: newdate)
    }
    
    public func move(toParentId: String) async -> String? {
        await service.move(fileId: id, fromParent: parent, toParent: toParentId)
    }
    
    public func read(start: Int64? = nil, length: Int64? = nil) async throws -> Data? {
        try await service.read(fileId: id, start: start, length: length)
    }
}

public class RemoteStream {
    public internal(set) var size: Int64
    public var isLive = true
    
    public func closeSync() {
        guard isLive else { return }
        isLive = false
        Task(priority: .userInitiated) {
            await cancelInternal()
        }
    }
    
    public func close() async {
        guard isLive else { return }
        isLive = false
        await cancelInternal()
    }
    
    func cancelInternal() async {
    }
    
    /// Ends this stream only. close() also cancels the other requests running on the storage;
    /// use this for a reader working beside others (thumbnails).
    public func release() async {
        isLive = false
        await releaseInternal()
    }
    
    /// what the stream itself holds (file handles etc.)
    func releaseInternal() async {
    }
    
    init(size: Int64) async {
        self.size = size
    }
    
    public func read(position: Int64 = 0, length: Int = -1, onProgress: ((Int) async throws ->Void)? = nil) async throws -> Data? {
        return nil
    }
    
    public func preload(position: Int64, length: Int) async {
    }
}

public class CloudFactory {
    private static let _shared = CloudFactory()
    public static var shared: CloudFactory { return _shared }
    let log = OSLog(subsystem: Bundle.main.bundleIdentifier!, category: "application")
    
    public let subject = PassthroughSubject<Int, Never>()
    public let initiaize = PassthroughSubject<Bool, Never>()
    public private(set) var initialized = false
    
    public actor StorageList {
        var list: [String: RemoteStorage] = [:]
        public var count: Int { list.count }
        public var keys: [String] { Array(list.keys) }
        
        public func clear() {
            list.removeAll()
        }
        
        public func assign(_ dict: [String: RemoteStorage]) {
            list = dict
        }
        
        public func add(_ key: String, _ value: RemoteStorage?) {
            list[key] = value
        }
        
        public func get() -> [String: RemoteStorage] {
            list
        }
        
        public func get(_ key: String) -> RemoteStorage? {
            list[key]
        }
        
        public func remove(_ key: String) {
            list.removeValue(forKey: key)
        }
    }
    public var storageList = StorageList()
    private let mutationGate = DisconnectMutationGate()
    
    private var initializationTask: Task<Void, Never>?

    private init() {
        initializationTask = Task {
            await initializeDatabase()
            initialized = true
            initiaize.send(true)
            subject.send(0)
        }
    }
    
    public func initializeDatabase() async {
        os_log("%{public}@", log: log, type: .info, "CloudFactory(init)")
        await storageList.clear()
        
        if let sList = await getKeyChain(key: "remoteStorageList") {
            let classmap = Dictionary(uniqueKeysWithValues: CloudStorages.allCases.map() { (CloudFactory.getServiceName(service: $0), $0) })
            do {
                if let d = try NSKeyedUnarchiver.unarchivedDictionary(ofKeyClass: NSString.self, objectClass: NSString.self, from: sList) as? [String: String] {
                    print(d)
                    let tList = await withTaskGroup { group in
                        for (key, value) in d {
                            guard let jsondata = value.data(using: .utf8) else {
                                continue
                            }
                            guard let json = try? JSONSerialization.jsonObject(with: jsondata, options: []) else {
                                continue
                            }
                            guard let conf = json as? [String: String?], conf["name"] == key else {
                                continue
                            }
                            guard let valueService = conf["service"], let newService = valueService else {
                                continue
                            }
                            if let newClass = classmap[newService] {
                                os_log("%{public}@", log: log, type: .info, "Restore \(key) \(newService)")
                                group.addTask {
                                    await (key, self.newStorage(service: newClass, tagname: key))
                                }
                            }
                        }
                        var ret = [String: RemoteStorage?]()
                        for await (key, item) in group {
                            ret[key] = item
                        }
                        return ret
                    }
                    await storageList.assign(Dictionary(uniqueKeysWithValues: tList.filter() { $1 != nil }.map() { ($0, $1!)} ))
                    await saveConfig()
                }
            }
            catch {
                let _ = await delKeyChain(key: "remoteStorageList")
                await saveConfig()
            }
        }
        await storageList.add("Local", await newStorage(service: .Local, tagname: "Local"))
    }
    
    public let data = dataItems()
    public let mark = PlayMark()
    public let cache = FileCache()
    
    private let locationPreferences = LocationPreferencesStore(
        read: {
            guard let data = try await CloudFactory.shared.readKeyChain(key: "locationPreferences") else { return nil }
            return try JSONDecoder().decode(LocationPreferences.self, from: data)
        },
        legacyVisible: {
            guard let data = try await CloudFactory.shared.readKeyChain(key: "showList") else { return nil }
            guard let visible = try NSKeyedUnarchiver.unarchivedArrayOfObjects(ofClasses: [NSString.self], from: data) as? [String] else {
                throw CocoaError(.coderReadCorrupt)
            }
            return visible
        },
        names: { await CloudFactory.shared.storages() },
        write: { preferences in
            let data = try JSONEncoder().encode(preferences)
            guard await CloudFactory.shared.setKeyChain(key: "locationPreferences", data: data) else {
                throw NSError(domain: NSOSStatusErrorDomain, code: Int(errSecIO))
            }
        }
    )

    // A locked/unavailable keychain is not a first launch: do not overwrite hidden state.
    func readKeyChain(key: String) async throws -> Data? {
        try await Task.detached {
            let query: [String: Any] = [kSecClass as String: kSecClassGenericPassword,
                                        kSecAttrAccount as String: key,
                                        kSecReturnData as String: true]
            var result: CFTypeRef?
            let status = SecItemCopyMatching(query as CFDictionary, &result)
            if status == errSecItemNotFound { return nil }
            guard status == errSecSuccess, let data = result as? Data else {
                throw NSError(domain: NSOSStatusErrorDomain, code: Int(status))
            }
            return data
        }.value
    }

    public func syncLocationPreferences() async throws -> LocationPreferences {
        await initializationTask?.value
        return try await locationPreferences.sync()
    }

    @discardableResult
    public func setLocationVisible(_ name: String, visible: Bool) async throws -> LocationPreferences {
        await initializationTask?.value
        let value = try await locationPreferences.update { $0.setVisible(name, visible) }
        subject.send(0)
        return value
    }

    @discardableResult
    public func setLocationOrder(_ order: [String]) async throws -> LocationPreferences {
        await initializationTask?.value
        let value = try await locationPreferences.update { $0.reorder(order) }
        subject.send(0)
        return value
    }
    
    public func getIcon(service: CloudStorages) -> UIImage? {
        switch service {
        case .GoogleDrive:
            return UIImage(named: "google", in: Bundle(for: type(of: self)), compatibleWith: nil)
        case .DropBox:
            return UIImage(named: "dropbox", in: Bundle(for: type(of: self)), compatibleWith: nil)
        case .OneDrive:
            return UIImage(named: "onedrive", in: Bundle(for: type(of: self)), compatibleWith: nil)
        case .pCloud:
            return UIImage(named: "pcloud", in: Bundle(for: type(of: self)), compatibleWith: nil)
        case .WebDAV:
            return UIImage(named: "webdav", in: Bundle(for: type(of: self)), compatibleWith: nil)
        case .Samba:
            return UIImage(named: "samba", in: Bundle(for: type(of: self)), compatibleWith: nil)
        case .CryptCarotDAV:
            return UIImage(named: "carot", in: Bundle(for: type(of: self)), compatibleWith: nil)
        case .CryptRclone:
            return UIImage(named: "rclone", in: Bundle(for: type(of: self)), compatibleWith: nil)
        case .Cryptomator:
            return UIImage(named: "cryptomator", in: Bundle(for: type(of: self)), compatibleWith: nil)
        case .Local:
            return UIImage(named: "local", in: Bundle(for: type(of: self)), compatibleWith: nil)
        case .Files:
            return UIImage(named: "files", in: Bundle(for: type(of: self)), compatibleWith: nil)
        case .Filen:
            return UIImage(named: "filen", in: Bundle(for: type(of: self)), compatibleWith: nil)
        case .CryptGocryptfs:
            return UIImage(named: "gocryptfs", in: Bundle(for: type(of: self)), compatibleWith: nil)
        case .S3:
            return UIImage(named: "S3", in: Bundle(for: type(of: self)), compatibleWith: nil)
        case .sftp:
            return UIImage(named: "sftp", in: Bundle(for: type(of: self)), compatibleWith: nil)
        case .Drime:
            return UIImage(named: "drime", in: Bundle(for: type(of: self)), compatibleWith: nil)
        }
    }
    
    public class func getServiceDisplayName(service: CloudStorages) -> String {
        switch service {
        case .GoogleDrive:
            return "Google Drive"
        case .DropBox:
            return "Dropbox"
        case .CryptCarotDAV:
            return "CarotDAV"
        case .sftp:
            return "SFTP"
        case .Samba:
            return "SMB"
        default:
            return getServiceName(service: service)
        }
    }

    public class func getServiceName(service: CloudStorages) -> String {
        switch service {
        case .GoogleDrive:
            return "GoogleDrive"
        case .DropBox:
            return "DropBox"
        case .OneDrive:
            return "OneDrive"
        case .pCloud:
            return "pCloud"
        case .WebDAV:
            return "WebDAV"
        case .Samba:
            return "Samba"
        case .CryptCarotDAV:
            return "CryptCarotDAV"
        case .CryptRclone:
            return "CryptRclone"
        case .Cryptomator:
            return "Cryptomator"
        case .Local:
            return "Local"
        case .Files:
            return "Files"
        case .Filen:
            return "Filen"
        case .CryptGocryptfs:
            return "gocryptfs"
        case .S3:
            return "S3"
        case .sftp:
            return "sftp"
        case .Drime:
            return "Drime"
        }
    }
    
    class func createInstance(service: CloudStorages, tagname: String) async -> RemoteStorage {
        switch service {
        case .GoogleDrive:
            return GoogleDriveStorage(name: tagname)
        case .DropBox:
            return DropBoxStorage(name: tagname)
        case .OneDrive:
            return OneDriveStorage(name: tagname)
        case .pCloud:
            return pCloudStorage(name: tagname)
        case .WebDAV:
            return WebDAVStorage(name: tagname)
        case .Samba:
            return SambaStorage(name: tagname)
        case .CryptCarotDAV:
            return await CryptCarotDAV(name: tagname)
        case .CryptRclone:
            return await CryptRclone(name: tagname)
        case .Cryptomator:
            return await Cryptomator(name: tagname)
        case .Local:
            return LocalStorage(name: tagname)
        case .Files:
            return FilesStorage(name: tagname)
        case .Filen:
            return FilenStorage(name: tagname)
        case .CryptGocryptfs:
            return await CryptGocryptfs(name: tagname)
        case .S3:
            return S3Storage(name: tagname)
        case .sftp:
            return SftpStorage(name: tagname)
        case .Drime:
            return DrimeStorage(name: tagname)
        }
    }
    
    @discardableResult
    func saveConfig() async -> Bool {
        var saved = false
        do {
            let seq = await storageList.get().filter({ $0.key != "Local" }).map(){ key, value in (key, value.config()) }
            let d = Dictionary(uniqueKeysWithValues: seq)
            let rData = try NSKeyedArchiver.archivedData(withRootObject: d, requiringSecureCoding: true)
            saved = await setKeyChain(key: "remoteStorageList", data: rData)
            os_log("%{public}@", log: log, type: .info, "saveConfig \(saved ? "success" : "failed")")
        }
        catch {
            let _ = await delKeyChain(key: "remoteStorageList")
        }
        await subject.send(storageList.count)
        return saved
    }
    
    @discardableResult
    private func storageMembershipDidChange() async -> Bool {
        let saved = await saveConfig()
        guard initialized else { return saved }
        do {
            _ = try await syncLocationPreferences()
        } catch {
            os_log("Unable to save location preferences: %{public}@", log: log, type: .error, error.localizedDescription)
        }
        subject.send(0)
        return saved
    }

    public func newStorage(service: CloudStorages, tagname: String) async -> RemoteStorage? {
        if let p = await storageList.get()[tagname] {
            return p
        }
        await storageList.add(tagname, CloudFactory.createInstance(service: service, tagname: tagname))
        await storageMembershipDidChange()
        return await storageList.get()[tagname]
    }
    
    /// Registers a new storage, never handing back an existing one: a failed setup then cleans up only what it made.
    public func createNewStorage(service: CloudStorages, tagname: String) async throws -> RemoteStorage {
        await initializationTask?.value
        return try await mutationGate.run {
            let name = try validateLocationName(tagname, existingNames: Array(await storageList.get().keys)).get()
            let storage = await CloudFactory.createInstance(service: service, tagname: name)
            await storageList.add(name, storage)
            await storageMembershipDidChange()
            return storage
        }
    }

    public func storages() async -> [String] {
        return await [String](storageList.get().keys).sorted()
    }

    /// Locations that can hold a folder: an encrypted folder whose setup did not finish has no folder yet, so it never backs another.
    public func selectableStorages() async -> [String: RemoteStorage] {
        await storageList.get().filter { ($0.value as? ChildStorage)?.disconnectBackingState() != .unfinishedSetup }
    }
    
    private func disconnectSnapshot() async -> DisconnectRegistrySnapshot {
        var entries: [String: DisconnectRegistryEntry] = [:]
        for (name, storage) in await storageList.get() {
            let backing = (storage as? ChildStorage)?.disconnectBackingState() ?? .none
            entries[name] = DisconnectRegistryEntry(name: name, instanceID: ObjectIdentifier(storage as AnyObject), service: storage.getStorageType(), backing: backing)
        }
        return DisconnectRegistrySnapshot(entries: entries)
    }

    /// What disconnecting would remove. Changes nothing.
    public func planDisconnect(name: String) async throws -> DisconnectPlan {
        await initializationTask?.value
        return try buildDisconnectPlan(selecting: name, snapshot: await disconnectSnapshot())
    }

    public func executeDisconnect(_ plan: DisconnectPlan) async -> DisconnectOutcome {
        await initializationTask?.value
        return await mutationGate.run {
            guard revalidateDisconnectPlan(plan, current: await disconnectSnapshot()) else {
                return .rejected(.registryChanged)
            }
            let registered = await storageList.get()
            let order = plan.removalOrder
            let saved = await remove(order.compactMap { name in registered[name].map { (name, $0) } })
            return saved ? .completed(removed: order) : .partialFailure(removed: [], failed: order)
        }
    }

    /// Removes a storage whose setup did not finish, only if it is still that very instance.
    public func cleanupUnfinishedSetup(tagname: String, instance: RemoteStorage) async {
        await mutationGate.run {
            guard let current = await storageList.get(tagname), current as AnyObject === instance as AnyObject else { return }
            _ = await remove([(tagname, current)])
        }
    }

    /// Out of the list before logout: a logout that looks for other storages of its account sees only the surviving ones.
    private func remove(_ storages: [(String, RemoteStorage)]) async -> Bool {
        for (name, _) in storages {
            await storageList.remove(name)
        }
        for (name, storage) in storages {
            await storage.logout()
            // records of older versions, "<base>_depended_<child>" holding the child's name
            for (key, value) in await getKeyChain(prefix: "\(name)_depended_") where key == "\(name)_depended_\(String(decoding: value, as: UTF8.self))" {
                _ = await delKeyChain(key: key)
            }
        }
        return await storageMembershipDidChange()
    }

    public func delStorage(tagname: String) async {
        guard let plan = try? await planDisconnect(name: tagname) else { return }
        _ = await executeDisconnect(plan)
    }
    
    public func delAllStorage() async {
        for storage in await storageList.keys {
            await delStorage(tagname: storage)
        }
    }
    
    public func removeAllAuth() async {
        if await delAllKeyChain() {
            await storageList.clear()
            await storageList.add("Local", await newStorage(service: .Local, tagname: "Local"))
        }
    }
    
    func getKeyChain(key: String) async -> Data? {
        try? await readKeyChain(key: key)
    }
    
    // the keychain items whose account starts with prefix (a storage name may hold any character, so no regex)
    func getKeyChain(prefix: String) async -> [String: Data] {
        return await Task.detached {
            let dic: [String: Any] = [kSecClass as String: kSecClassGenericPassword,
                                      kSecReturnAttributes as String: kCFBooleanTrue as Any,
                                      kSecReturnData as String: kCFBooleanTrue as Any,
                                      kSecMatchLimit as String: kSecMatchLimitAll]
            
            var data: AnyObject?
            let matchingStatus = withUnsafeMutablePointer(to: &data){
                SecItemCopyMatching(dic as CFDictionary, UnsafeMutablePointer($0))
            }
            
            if matchingStatus == errSecSuccess {
                var ret: [String: Data] = [:]
                if let result = data as? [[String: Any]] {
                    for item in result {
                        if let account = item[kSecAttrAccount as String] as? String {
                            if account.hasPrefix(prefix) {
                                if let d = item[kSecValueData as String] as? Data {
                                    ret[account] = d
                                }
                                else {
                                    print("取得失敗: Dataが不正")
                                }
                            }
                        }
                    }
                }
                return ret
            } else {
                print("取得失敗")
                return [:]
            }
        }.value
    }
    
    func delAllKeyChain() async -> Bool {
        return await Task.detached {
            let dic: [String: Any] = [kSecClass as String: kSecClassGenericPassword,
                                      kSecAttrSynchronizable as String: kCFBooleanTrue as Any]
            let dic2: [String: Any] = [kSecClass as String: kSecClassGenericPassword]
            let dic3: [String: Any] = [kSecClass as String: kSecClassGenericPassword,
                                       kSecAttrSynchronizable as String: kCFBooleanTrue as Any,
                                       kSecAttrAccessible as String: kSecAttrAccessibleWhenUnlockedThisDeviceOnly]
            
            if SecItemDelete(dic as CFDictionary) == errSecSuccess {
                print("削除成功")
            } else {
                print("削除失敗")
            }
            if SecItemDelete(dic2 as CFDictionary) == errSecSuccess {
                print("削除成功")
            } else {
                print("削除失敗")
            }
            if SecItemDelete(dic3 as CFDictionary) == errSecSuccess {
                print("削除成功")
            } else {
                print("削除失敗")
            }
            return true
        }.value
    }
    
    func delKeyChain(key: String) async -> Bool {
        return await Task.detached {
            let dic: [String: Any] = [kSecClass as String: kSecClassGenericPassword,
                                      kSecAttrAccount as String: key]
            
            if SecItemDelete(dic as CFDictionary) == errSecSuccess {
                print("削除成功")
                return true
            } else {
                print("削除失敗")
                return false
            }
        }.value
    }
    
    func setKeyChain(key: String, data: Data) async -> Bool {
        return await Task.detached {
            let query: [String: Any] = [
                kSecClass as String: kSecClassGenericPassword,
                kSecAttrAccount as String: key
            ]
            
            let matchingStatus = SecItemCopyMatching(query as CFDictionary, nil)
            let itemAddStatus: OSStatus
            
            if matchingStatus == errSecItemNotFound {
                // 保存
                var addDic = query
                addDic[kSecValueData as String] = data
                itemAddStatus = SecItemAdd(addDic as CFDictionary, nil)
            } else if matchingStatus == errSecSuccess {
                // 更新
                itemAddStatus = SecItemUpdate(query as CFDictionary, [kSecValueData as String: data] as CFDictionary)
            } else {
                print("保存失敗: \(matchingStatus)")
                return false
            }
            
            if itemAddStatus == errSecSuccess {
                return true
            } else {
                print("保存失敗: \(itemAddStatus)")
                return false
            }
        }.value
    }
}

public class RemoteStorageBase: NSObject, RemoteStorage {
    static let semaphore_key = Semaphore(value: 1)
    
    public var rootName: String = ""
    
    public func read(fileId: String, start: Int64? = nil, length: Int64? = nil) async throws -> Data? {
        try await readFile(fileId: fileId, start: start, length: length)
    }
    
    public func upload(parentId: String, uploadname: String, target: URL, progress: ((Int64, Int64) async throws -> Void)? = nil) async throws -> String? {
        try await uploadFile(parentId: parentId, uploadname: uploadname, target: target, progress: progress)
    }
    
    public func move(fileId: String, fromParent: String, toParent: String) async -> String? {
        await moveItem(fileId: fileId, fromParentId: fromParent, toParentId: toParent)
    }
    
    public func chagetime(fileId: String, newdate: Date) async -> String? {
        await changeTime(fileId: fileId, newdate: newdate)
    }
    
    public func rename(fileId: String, newname: String) async -> String? {
        await renameItem(fileId: fileId, newname: newname)
    }
    
    public func delete(fileId: String) async -> Bool {
        await deleteItem(fileId: fileId)
    }
    
    func makeFolder(parentId: String, parentPath: String, newname: String) async -> String? {
        return nil
    }

    public func get(fileId: String) async -> RemoteItem? {
        if fileId.contains("\t") {
            return await CloudFactory.shared.data.getData(storage: storageName ?? "", fileId: fileId)?.getItem()
        }
        return await getRaw(fileId: fileId)
    }
    
    public func get(path: String) async -> RemoteItem? {
        await getRaw(path: path)
    }

    public func getRaw(fileId: String) async -> RemoteItem? {
        await RemoteItem(storage: storageName ?? "", id: fileId)
    }
    
    public func getRaw(path: String) async -> RemoteItem? {
        await RemoteItem(path: path)
    }
    
    public func getStorageType() -> CloudStorages {
        return .GoogleDrive
    }
    
    let log = OSLog(subsystem: Bundle.main.bundleIdentifier!, category: "application")
    var storageName: String?
    var service: String?
    var cancelTime = Date(timeIntervalSince1970: 0)

    public func cancel() async {
        cancelTime = Date(timeIntervalSinceNow: 0.1)
        try? await Task.sleep(for: .milliseconds(100))
    }
    
    public func config() -> String {
        let conf = ["name": storageName,
                    "service": service
        ]
        do {
            let json = try JSONSerialization.data(withJSONObject: conf, options: [])
            return String(bytes: json, encoding: .utf8) ?? ""
        }
        catch {
            return ""
        }
    }

    public func auth(callback: @escaping (any View, CheckedContinuation<Bool, Never>) -> Void,  webAuthenticationSession: WebAuthenticationSession, selectItem: @escaping () async -> (String, String)?) async -> Bool {
        return await withCheckedContinuation { continuation in
            callback(DummyView(), continuation)
        }
    }
    
    public var canReauth: Bool {
        get async { false }
    }
    
    public func needsReauth() async -> Bool {
        false
    }
    
    public func reauth(callback: @escaping (any View, CheckedContinuation<Bool, Never>) -> Void, webAuthenticationSession: WebAuthenticationSession) async -> ReauthResult {
        .failed("This storage cannot sign in again.")
    }

    public func lastAuthErrorMessage() async -> String? {
        nil
    }

    public func connectionSummary() async -> LocationConnectionSummary {
        LocationConnectionSummary()
    }
    
    @discardableResult
    func deleteItems(name: String) async -> Bool {
        await CloudFactory.shared.data.persistentContainer.performBackgroundTask { context in
            let fetchRequest = NSFetchRequest<NSFetchRequestResult>(entityName: "RemoteData")
            fetchRequest.predicate = NSPredicate(format: "storage == %@", name)
            if let result = try? context.fetch(fetchRequest) {
                for object in result {
                    context.delete(object as! NSManagedObject)
                }
            }
            
            try? context.save()
            return true
        }
    }
    
    public func logout() async {
        if let name = storageName {
            os_log("%{public}@", log: log, type: .info, "logout(\(name))")
            
            await deleteItems(name: name)
        }
    }

    class func cascadeDelete(item: RemoteData, in context: NSManagedObjectContext) {
        guard let itemId = item.id, let storage = item.storage else {
            context.delete(item)
            return
        }
        
        if item.folder {
            let fetchRequest = NSFetchRequest<RemoteData>(entityName: "RemoteData")
            fetchRequest.predicate = NSPredicate(format: "parent == %@ && storage == %@", itemId, storage)
            
            if let children = try? context.fetch(fetchRequest) {
                for child in children {
                    cascadeDelete(item: child, in: context)
                }
            }
        }
        
        let baseFetchRequest = NSFetchRequest<RemoteData>(entityName: "RemoteData")
        baseFetchRequest.predicate = NSPredicate(format: "baseId == %@ && baseStorage == %@", itemId, storage)
        
        if let dependents = try? context.fetch(baseFetchRequest) {
            for dependentItem in dependents {
                cascadeDelete(item: dependentItem, in: context)
            }
        }

        Task {
            await CloudFactory.shared.cache.remove(storage: storage, id: itemId)
        }
        context.delete(item)
    }
    
    func listChildren(fileId: String = "", path: String = "") async {
    }
    
    public func list(fileId: String) async {
        if fileId == "" {
            await listChildren()
        }
        else {
            var path = ""
            var isFoler = false
            let storage = storageName ?? ""
            let context = CloudFactory.shared.data.backgroundContext
            await context.perform {
                let fetchRequest = NSFetchRequest<RemoteData>(entityName: "RemoteData")
                fetchRequest.predicate = NSPredicate(format: "id == %@ && storage == %@", fileId, storage)
                fetchRequest.fetchLimit = 1
                if let results = try? context.fetch(fetchRequest) {
                    if let item = results.first {
                        path = item.path ?? ""
                        isFoler = item.folder
                    }
                }
            }
            if !isFoler {
                return
            }
            await listChildren(fileId: fileId, path: path)
        }
    }
    
    public func list(path: String) async {
        if path == "" || path == "\(storageName ?? ""):/" || path == "\(storageName ?? ""):" {
            await listChildren()
        }
        else {
            let parentPath = path.components(separatedBy: "/").dropLast().joined(separator: "/")
            await list(path: parentPath)
            
            var ids: [String] = []
            let context = CloudFactory.shared.data.backgroundContext
            await context.perform {
                let fetchRequest = NSFetchRequest<RemoteData>(entityName: "RemoteData")
                fetchRequest.predicate = NSPredicate(format: "path == %@", path)
                if let results = try? context.fetch(fetchRequest) {
                    ids = results.filter { $0.id != nil && $0.folder }.map { $0.id! }
                }
            }

            for id in ids {
                await listChildren(fileId: id, path: path)
            }
        }
    }

    public func mkdir(parentId: String, newname: String) async -> String? {
        if parentId == "" {
            return await makeFolder(parentId: parentId, parentPath: "", newname: newname)
        }
        else{
            var path = ""
            let storage = storageName ?? ""
            let viewContext = CloudFactory.shared.data.backgroundContext
            
            await viewContext.perform {
                let fetchRequest = NSFetchRequest<RemoteData>(entityName: "RemoteData")
                fetchRequest.predicate = NSPredicate(format: "id == %@ && storage == %@", parentId, storage)
                fetchRequest.fetchLimit = 1
                if let results = try? viewContext.fetch(fetchRequest) {
                    if let items = results.first {
                        path = items.path ?? ""
                    }
                }
            }
            if path != "" {
                return await makeFolder(parentId: parentId, parentPath: path, newname: newname)
            }
            else {
                return nil
            }
        }
    }
    
    @discardableResult
    func deleteItem(fileId: String) async -> Bool {
        return false
    }
    
    func renameItem(fileId: String, newname: String) async -> String? {
        return nil
    }
    
    func changeTime(fileId: String, newdate: Date) async -> String? {
        return nil
    }
    
    func moveItem(fileId: String, fromParentId: String, toParentId: String) async -> String? {
        return nil
    }
    
    func readFile(fileId: String, start: Int64?, length: Int64?) async throws -> Data? {
        return nil
    }
    
    func uploadFile(parentId: String, uploadname: String, target: URL, progress: ((Int64, Int64) async throws -> Void)? = nil) async throws -> String? {
        return nil
    }

    func getParentPath(parentId: String) async -> String? {
        let viewContext = CloudFactory.shared.data.backgroundContext
        let storage = storageName ?? ""

        return await viewContext.perform {
            let fetchRequest = NSFetchRequest<RemoteData>(entityName: "RemoteData")
            fetchRequest.predicate = NSPredicate(format: "id == %@ && storage == %@", parentId, storage)
            fetchRequest.fetchLimit = 1
            if let results = try? viewContext.fetch(fetchRequest) {
                if let item = results.first {
                    return item.path ?? ""
                }
            }
            return nil
        }
    }

    func getKeyChain(key: String) async -> String? {
        await RemoteStorageBase.semaphore_key.wait()
        let result = await Task.detached {
            let dic: [String: Any] = [kSecClass as String: kSecClassGenericPassword,
                                      kSecAttrAccount as String: key,
                                      kSecReturnData as String: kCFBooleanTrue as Any]
            
            var data: AnyObject?
            let matchingStatus = withUnsafeMutablePointer(to: &data){
                SecItemCopyMatching(dic as CFDictionary, UnsafeMutablePointer($0))
            }
            
            if matchingStatus == errSecSuccess, let getData = data as? Data {
                return String(data: getData, encoding: .utf8)
            } else {
                return nil
            }
        }.value
        await RemoteStorageBase.semaphore_key.signal()
        return result
    }

    func delKeyChain(key: String) async -> Bool {
        await RemoteStorageBase.semaphore_key.wait()
        let result = await Task.detached {
            let dic: [String: Any] = [kSecClass as String: kSecClassGenericPassword,
                                      kSecAttrAccount as String: key]
            if SecItemDelete(dic as CFDictionary) == errSecSuccess {
                return true
            } else {
                return false
            }
        }.value
        await RemoteStorageBase.semaphore_key.signal()
        return result
    }

    func setKeyChain(key: String, value: String) async -> Bool{
        let data = value.data(using: .utf8)
        
        guard let _data = data else {
            return false
        }
        
        await RemoteStorageBase.semaphore_key.wait()
        let result = await Task.detached {
            let query: [String: Any] = [kSecClass as String: kSecClassGenericPassword,
                                        kSecAttrAccount as String: key]

            let matchingStatus = SecItemCopyMatching(query as CFDictionary, nil)
            let itemAddStatus: OSStatus
            
            if matchingStatus == errSecItemNotFound {
                // 保存
                var addDic = query
                addDic[kSecValueData as String] = _data
                itemAddStatus = SecItemAdd(addDic as CFDictionary, nil)
            } else if matchingStatus == errSecSuccess {
                // 更新
                itemAddStatus = SecItemUpdate(query as CFDictionary, [kSecValueData as String: _data] as CFDictionary)
            } else {
                print("保存失敗: \(matchingStatus)")
                return false
            }
            
            if itemAddStatus == errSecSuccess {
                return true
            } else {
                print("保存失敗: \(itemAddStatus)")
                return false
            }
        }.value
        await RemoteStorageBase.semaphore_key.signal()
        return result
    }
    
    public func targetIsMovable(srcFileId: String, dstFileId: String) async -> Bool {
        true
    }
}

public actor Semaphore {
    private var value: Int64
    private var waiters: [UUID: CheckedContinuation<Void, Never>] = [:]
    private var idlist: [UUID] = []
    public enum waitResult {
        case timeout
        case success
    }
    
    public init(value: Int = 0) {
        self.value = Int64(value)
    }
    
    public func wait() async {
        await wait(id: UUID())
    }
    
    private func wait(id: UUID) async {
        if OSAtomicDecrement64(&value) >= 0 { return }
        await withCheckedContinuation {
            idlist.append(id)
            waiters[id] = $0
        }
    }
    
    @discardableResult
    public func wait(timeout: Duration) async -> waitResult {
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
                guard let waiter = waiters.removeValue(forKey: id) else {
                    // signal() handed the slot to this waiter at the same moment as the timeout:
                    // the slot is ours, and the caller must signal() it later
                    return .success
                }
                // still waiting: give the slot back, and let the waiting task end
                OSAtomicIncrement64(&value)
                if let i = idlist.firstIndex(of: id) {
                    idlist.remove(at: i)
                }
                waiter.resume()
            }
            return v
        }
    }
    
    public func signal() {
        OSAtomicIncrement64(&value)
        guard let id = idlist.first else { return }
        idlist.removeFirst()
        waiters[id]?.resume()
        waiters.removeValue(forKey: id)
    }
}

public enum LocationRenameError: Error, Equatable, Sendable, LocalizedError {
    case protectedLocal
    case notFound(String)
    case invalidName(LocationNameError)
    case failed

    public var errorDescription: String? {
        switch self {
        case .protectedLocal:
            String(localized: "Local can't be renamed.")
        case let .notFound(name):
            String(localized: "\(name) is no longer connected.")
        case .invalidName(.empty):
            String(localized: "Enter a name for this location.")
        case .invalidName(.reservedLocal):
            String(localized: "\"Local\" is reserved. Choose another name.")
        case let .invalidName(.duplicate(existing)):
            String(localized: "A location named \"\(existing)\" already exists. Choose another name.")
        case .failed:
            String(localized: "The location could not be renamed. Try again.")
        }
    }
}

extension CloudFactory {
    /// Renames a location in place: its keychain records, the encrypted folders on it, its cached listing and its place in Browse follow the new name.
    public func renameLocation(from oldName: String, to rawNewName: String) async throws -> String {
        await initializationTask?.value
        return try await mutationGate.run {
            guard !LocationPreferences.isLocal(oldName) else { throw LocationRenameError.protectedLocal }
            guard let storage = await storageList.get(oldName) else { throw LocationRenameError.notFound(oldName) }
            if normalizeLocationName(rawNewName) == oldName { return oldName }
            let registered = await storageList.get()
            let newName: String
            switch validateLocationName(rawNewName, existingNames: registered.keys.filter { $0 != oldName }) {
            case let .success(name): newName = name
            case let .failure(error): throw LocationRenameError.invalidName(error)
            }

            // "<old>_" also prefixes the records of a location named like "<old>_x": leave those alone
            let lookalikes = registered.keys.filter { $0 != oldName && $0.hasPrefix("\(oldName)_") }
            let items = await getKeyChain(prefix: "\(oldName)_").filter { key, _ in
                !lookalikes.contains { key.hasPrefix("\($0)_") }
            }
            // copy before deleting: a failed write leaves the old records intact
            for (key, value) in items {
                guard await setKeyChain(key: newName + key.dropFirst(oldName.count), data: value) else {
                    throw LocationRenameError.failed
                }
            }
            for key in items.keys {
                _ = await delKeyChain(key: key)
            }

            if let child = storage as? ChildStorage, !child.baseRootStorage.isEmpty {
                _ = await delKeyChain(key: "\(child.baseRootStorage)_depended_\(oldName)")
                _ = await setKeyChain(key: "\(child.baseRootStorage)_depended_\(newName)", data: Data(newName.utf8))
            }
            var dependents: [String] = []
            for (otherName, other) in registered {
                guard let other = other as? ChildStorage, other.baseRootStorage == oldName else { continue }
                other.baseRootStorage = newName
                _ = await setKeyChain(key: "\(otherName)_rootStorage", data: Data(newName.utf8))
                dependents.append(otherName)
            }

            let context = data.backgroundContext
            await context.perform {
                let request = NSFetchRequest<RemoteData>(entityName: "RemoteData")
                request.predicate = NSPredicate(format: "storage == %@ || baseStorage == %@ || storage IN %@", oldName, oldName, dependents)
                for item in (try? context.fetch(request)) ?? [] {
                    // an encrypted folder's item ids hold its base's name: drop them so they are listed again
                    if let owner = item.storage, dependents.contains(owner) {
                        context.delete(item)
                        continue
                    }
                    if item.storage == oldName {
                        item.storage = newName
                        if let path = item.path, path.hasPrefix("\(oldName):") {
                            item.path = newName + path.dropFirst(oldName.count)
                        }
                    }
                    if item.baseStorage == oldName {
                        item.baseStorage = newName
                    }
                }
                try? context.save()
            }

            (storage as? RemoteStorageBase)?.storageName = newName
            await storageList.remove(oldName)
            await storageList.add(newName, storage)
            // before saveConfig announces the change: a refresh would otherwise store the list without the old entry
            do {
                _ = try await locationPreferences.rename(from: oldName, to: newName)
            } catch {
                os_log("Unable to save location preferences: %{public}@", log: log, type: .error, error.localizedDescription)
            }
            await saveConfig()
            subject.send(0)
            return newName
        }
    }

    /// Changes the password and options of an encrypted folder. A refused change leaves the folder as it was.
    public func updateEncryptedFolder(_ name: String, config: EncryptedFolderConfig) async throws {
        await initializationTask?.value
        try await mutationGate.run {
            guard let current = await storageList.get(name) as? ChildStorage, let backing = await current.backingLocation() else {
                throw EncryptedFolderValidationError.missingBackingLocation
            }
            let service = current.getStorageType()
            // a scratch instance tries the credentials, so the open one keeps working if they are refused
            guard let trial = await CloudFactory.createInstance(service: service, tagname: name) as? ChildStorage else {
                throw EncryptedFolderValidationError.missingBackingLocation
            }
            try await trial.configureExisting(backingStorage: backing.storage, backingFileId: backing.fileId, config: config)
            // a fresh instance reads every saved option; the listing holds names decoded with the old ones
            await storageList.add(name, await CloudFactory.createInstance(service: service, tagname: name))
            await current.deleteItems(name: name)
            subject.send(0)
        }
    }
}
