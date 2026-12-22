//
//  ChildStorage.swift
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

public struct BackingLocation: Equatable, Sendable {
    public let storage: String
    public let fileId: String
    public let path: String?
}

public class ChildStorage: RemoteStorageBase {
    var baseRootStorage: String = ""
    var baseRootFileId: String = ""
    var baseRootFileChain: String = ""
    /// The keychain held a base that could not be read: the base is unknown, not missing.
    var baseRootUnreadable = false

    func disconnectBackingState() -> DisconnectBackingState {
        if !baseRootStorage.isEmpty { return .registered(parent: baseRootStorage) }
        return baseRootUnreadable ? .unreadableMetadata : .unfinishedSetup
    }

    public func backingLocation() async -> BackingLocation? {
        guard !baseRootStorage.isEmpty else { return nil }
        if baseRootFileId.isEmpty { return BackingLocation(storage: baseRootStorage, fileId: "", path: "/") }
        let item = await CloudFactory.shared.data.getData(storage: baseRootStorage, fileId: baseRootFileId)
        return BackingLocation(storage: baseRootStorage, fileId: baseRootFileId, path: item?.path)
    }
    
    public init(name: String) async {
        super.init()
        storageName = name
        do {
            if let data = try await CloudFactory.shared.readKeyChain(key: "\(name)_rootStorage") {
                let saved = String(data: data, encoding: .utf8)
                baseRootStorage = saved ?? ""
                baseRootUnreadable = saved == nil
            }
        } catch {
            baseRootUnreadable = true
        }
        baseRootFileId = await getKeyChain(key: "\(name)_rootFileId") ?? ""
        baseRootFileChain = await getKeyChain(key: "\(name)_rootFileChain") ?? ""
    }
    
    override public func cancel() async {
        await super.cancel()
        guard let s = await CloudFactory.shared.storageList.get(baseRootStorage) as? RemoteStorageBase else {
            return
        }
        await s.cancel()
    }
    
    // A storage made on another one has no sign-in of its own: when the base storage needs a new sign-in,
    // so does this one, and signing in again means signing in to the base storage
    public override var canReauth: Bool {
        get async {
            guard let s = await CloudFactory.shared.storageList.get(baseRootStorage) else {
                return false
            }
            return await s.canReauth
        }
    }
    
    public override func needsReauth() async -> Bool {
        guard let s = await CloudFactory.shared.storageList.get(baseRootStorage) else {
            return false
        }
        return await s.needsReauth()
    }
    
    public override func reauth(callback: @escaping (any View, CheckedContinuation<Bool, Never>) -> Void, webAuthenticationSession: WebAuthenticationSession) async -> ReauthResult {
        guard let s = await CloudFactory.shared.storageList.get(baseRootStorage), await s.canReauth else {
            return await super.reauth(callback: callback, webAuthenticationSession: webAuthenticationSession)
        }
        return await s.reauth(callback: callback, webAuthenticationSession: webAuthenticationSession)
    }
    
    private func traceRoot() async -> String {
        guard var b = await CloudFactory.shared.data.getData(storage: baseRootStorage, fileId: baseRootFileId) else {
            return ""
        }
        var rootChain: [String] = []
        while b.id != "" {
            if b.id == nil { break }
            rootChain.append(b.id!)
            if let b2 = await CloudFactory.shared.data.getData(storage: baseRootStorage, fileId: b.parent ?? "") {
                b = b2
            }
            else {
                break
            }
        }
        rootChain.append("")
        return rootChain.reversed().joined(separator: "\n")
    }
    
    func recoverBaseRootIfNeeded() async {
        if await CloudFactory.shared.data.getData(storage: baseRootStorage, fileId: baseRootFileId) != nil {
            if baseRootFileChain.isEmpty {
                baseRootFileChain = await traceRoot()
                let _ = await setKeyChain(key: "\(storageName!)_rootFileChain", value: baseRootFileChain)
            }
            return
        }
        let pathIds = baseRootFileChain.split(separator: "\n").map { String($0) }
        
        guard let baseService = await CloudFactory.shared.storageList.get(baseRootStorage) else { return }
        var currentId = ""

        for id in pathIds {
            await baseService.list(fileId: currentId)
            let children = await CloudFactory.shared.data.listData(storage: baseRootStorage, parentID: currentId)
            guard let nextFolder = children.first(where: { $0.id == id }), let nextId = nextFolder.id else {
                print("Recovery failed: \(id) not found.")
                break
            }
            
            currentId = nextId
        }
        
        if currentId == baseRootFileId {
            print("Successfully recovered baseRoot path!")
        }
    }

    public override func auth(callback: @escaping (any View, CheckedContinuation<Bool, Never>) -> Void,  webAuthenticationSession: WebAuthenticationSession, selectItem: @escaping () async -> (String, String)?) async -> Bool {
        // the root folder of a storage has the id ""
        if baseRootStorage != "" {
            return true
        }
        guard let (rootstrage, rootid) = await selectItem() else {
            return false
        }
        guard let s = await CloudFactory.shared.storageList.get(rootstrage) as? RemoteStorageBase else {
            return false
        }
        await s.list(fileId: rootid)
        await saveBacking(storage: rootstrage, fileId: rootid)
        return true
    }

    func saveBacking(storage: String, fileId: String) async {
        baseRootStorage = storage
        baseRootFileId = fileId
        baseRootFileChain = await traceRoot()

        os_log("%{public}@", log: self.log, type: .info, "saveInfo")
        let _ = await setKeyChain(key: "\(storageName!)_rootStorage", value: baseRootStorage)
        let _ = await setKeyChain(key: "\(storageName!)_rootFileId", value: baseRootFileId)
        let _ = await setKeyChain(key: "\(baseRootStorage)_depended_\(storageName!)", value: storageName!)
        let _ = await setKeyChain(key: "\(storageName!)_rootFileChain", value: baseRootFileChain)
    }

    /// Lists the chosen backing folder, changing nothing in it.
    func readBackingFolder(storage: String, fileId: String) async throws -> [RemoteDataDTO] {
        guard !storage.isEmpty, storage != storageName, let s = await CloudFactory.shared.storageList.get(storage) as? RemoteStorageBase else {
            throw EncryptedFolderValidationError.missingBackingLocation
        }
        await s.list(fileId: fileId)
        if fileId != "", await CloudFactory.shared.data.getData(storage: storage, fileId: fileId) == nil {
            throw EncryptedFolderValidationError.unreadableFolder(String(localized: "The folder was not found on \(storage)."))
        }
        return await CloudFactory.shared.data.listData(storage: storage, parentID: fileId)
    }

    /// Opens an existing encrypted folder: checks folder and credentials first, then saves them. Never creates or changes a vault.
    public func configureExisting(backingStorage: String, backingFileId: String, config: EncryptedFolderConfig) async throws {
        throw EncryptedFolderValidationError.incompatibleOptions(String(localized: "This location cannot open an encrypted folder."))
    }

    /// Creates a new encrypted vault in an empty backing folder, then saves its backing and credentials.
    public func createNew(backingStorage: String, backingFileId: String, config: EncryptedFolderConfig) async throws {
        throw EncryptedFolderValidationError.incompatibleOptions(String(localized: "This location cannot create a new encrypted vault."))
    }
    
    override public func logout() async {
        if let name = storageName {
            let _ = await delKeyChain(key: "\(name)_rootStorage")
            let _ = await delKeyChain(key: "\(name)_rootFileId")
            let _ = await delKeyChain(key: "\(baseRootStorage)_depended_\(name)")
            let _ = await delKeyChain(key: "\(name)_rootFileChain")
        }
        await super.logout()
    }
    
    func ConvertDecryptName(name: String) -> String {
        return name
    }
    
    func ConvertDecryptSize(size: Int64) -> Int64 {
        return size
    }

    func ConvertEncryptName(name: String, folder: Bool) -> String {
        return name
    }
    
    func ConvertEncryptSize(size: Int64) -> Int64 {
        return size
    }
    
    func getBaseList(baseStorage: String, baseFileId: String) async -> [RemoteDataDTO] {
        let viewContext = CloudFactory.shared.data.backgroundContext
        
        return await viewContext.perform {
            let fetchRequest = NSFetchRequest<RemoteData>(entityName: "RemoteData")
            fetchRequest.predicate = NSPredicate(format: "parent == %@ && storage == %@", baseFileId, baseStorage)
            if let results = try? viewContext.fetch(fetchRequest) {
                return results.map { result in
                    RemoteDataDTO(
                        cdate: result.cdate,
                        ext: result.ext,
                        folder: result.folder,
                        hashstr: result.hashstr,
                        id: result.id,
                        mdate: result.mdate,
                        name: result.name,
                        parent: result.parent,
                        parentDate: result.parentDate,
                        path: result.path,
                        size: result.size,
                        storage: result.storage,
                        subend: result.subend,
                        subid: result.subid,
                        subinfo: result.subinfo,
                        substart: result.substart,
                        baseStorage: result.baseStorage,
                        baseId: result.baseId,
                    )
                }
            }
            return []
        }
    }
    
    override func listChildren(fileId: String, path: String) async {
        await recoverBaseRootIfNeeded()
        let fixFileId = (fileId == "") ? "\(baseRootStorage)\n\(baseRootFileId)" : fileId
        let array = fixFileId.components(separatedBy: .newlines)
        let baseStorage = array[0]
        let baseFileId = array[1]
        
        guard let s = await CloudFactory.shared.storageList.get(baseRootStorage) as? RemoteStorageBase else {
            return
        }
        await s.list(fileId: baseFileId)
        
        let items = await getBaseList(baseStorage: baseStorage, baseFileId: baseFileId)
        let viewContext = CloudFactory.shared.data.backgroundContext
        let storageName = self.storageName ?? ""
        let decryptName = { name in
            self.ConvertDecryptName(name: name)
        }
        let decryptSize = { size in
            self.ConvertDecryptSize(size: size)
        }

        await viewContext.perform {
            let fetchRequest = NSFetchRequest<RemoteData>(entityName: "RemoteData")
            fetchRequest.predicate = NSPredicate(format: "parent == %@ && storage == %@", fileId, storageName)
            let existingItems = (try? viewContext.fetch(fetchRequest)) ?? []
            
            var existingDict = [String: RemoteData]()
            for item in existingItems {
                if let id = item.id { existingDict[id] = item }
            }
            
            for item in items {
                guard let storage = item.storage, let id = item.id, let name = item.name else {
                    continue
                }
                let newid = "\(storage)\n\(id)"
                let newname = decryptName(name)
                
                let existing = existingDict.removeValue(forKey: newid)
                let targetItem = existing ?? RemoteData(context: viewContext)
                
                targetItem.storage = storageName
                targetItem.id = newid
                targetItem.name = newname
                
                let comp = newname.components(separatedBy: ".")
                if comp.count >= 1 {
                    targetItem.ext = comp.last!.lowercased()
                } else {
                    targetItem.ext = ""
                }
                
                targetItem.cdate = item.cdate
                targetItem.mdate = item.mdate
                targetItem.folder = item.folder
                targetItem.size = decryptSize(item.size)
                targetItem.hashstr = nil
                targetItem.parent = fileId
                
                if fileId == "" {
                    targetItem.path = "\(storageName):/\(newname)"
                } else {
                    targetItem.path = "\(path)/\(newname)"
                }

                targetItem.baseStorage = storage
                targetItem.baseId = id
            }
            
            for (_, orphan) in existingDict {
                ChildStorage.cascadeDelete(item: orphan, in: viewContext)
            }
            
            try? viewContext.save()
        }
    }
    
    public override func getRaw(fileId: String) async -> RemoteItem? {
        return await NetworkRemoteItem(storage: storageName ?? "", id: fileId)
    }
    
    public override func getRaw(path: String) async -> RemoteItem? {
        return await NetworkRemoteItem(path: path)
    }

    public override func makeFolder(parentId: String, parentPath: String, newname: String) async -> String? {
        let array = (parentId == "") ? [baseRootStorage, baseRootFileId] : parentId.components(separatedBy: .newlines)
        let baseStorage = array[0]
        let baseFileId = array[1]
        if baseStorage == "" {
            return nil
        }
        guard let s = await CloudFactory.shared.storageList.get(baseStorage) as? RemoteStorageBase else {
            return nil
        }
        
        var newBaseId = ""
        let id = await s.mkdir(parentId: baseFileId, newname: ConvertEncryptName(name: newname, folder: true))
        if let id = id {
            newBaseId = id
        }
        
        let viewContext = CloudFactory.shared.data.backgroundContext
        let storage = storageName ?? ""
        let decryptName = { name in
            self.ConvertDecryptName(name: name)
        }
        let decryptSize = { size in
            self.ConvertDecryptSize(size: size)
        }

        return await viewContext.perform {
            var ret: String?
            let fetchRequest = NSFetchRequest<RemoteData>(entityName: "RemoteData")
            fetchRequest.predicate = NSPredicate(format: "id == %@ && storage == %@", newBaseId, baseStorage)
            fetchRequest.fetchLimit = 1
            if let results = try? viewContext.fetch(fetchRequest), let item = results.first {
                let newid = "\(item.storage ?? "")\n\(item.id ?? "")"
                let newname = decryptName(item.name ?? "")
                let newcdate = item.cdate
                let newmdate = item.mdate
                let newfolder = item.folder
                let newsize = decryptSize(item.size)
                
                let existingFetch = NSFetchRequest<RemoteData>(entityName: "RemoteData")
                existingFetch.predicate = NSPredicate(format: "id == %@ && storage == %@", newid, storage)
                existingFetch.fetchLimit = 1
                let existing = (try? viewContext.fetch(existingFetch))?.first
                
                let targetItem = existing ?? RemoteData(context: viewContext)
                targetItem.storage = storage
                targetItem.id = newid
                targetItem.name = newname
                
                let comp = newname.components(separatedBy: ".")
                if comp.count >= 1 {
                    targetItem.ext = comp.last!.lowercased()
                } else {
                    targetItem.ext = ""
                }
                
                targetItem.cdate = newcdate
                targetItem.mdate = newmdate
                targetItem.folder = newfolder
                targetItem.size = newsize
                targetItem.hashstr = nil
                targetItem.parent = parentId
                
                if parentId == "" {
                    targetItem.path = "\(storage):/\(newname)"
                } else {
                    targetItem.path = "\(parentPath)/\(newname)"
                }

                targetItem.baseStorage = storage
                targetItem.baseId = id

                ret = newid
                try? viewContext.save()
            }
            return ret
        }
    }
    
    override func deleteItem(fileId: String) async -> Bool {
        guard fileId != "" else {
            return false
        }
        
        let array = fileId.components(separatedBy: .newlines)
        let baseStorage = array[0]
        let baseFileId = array[1]
        if baseFileId == "" || baseStorage == "" {
            return false
        }
        guard let s = await CloudFactory.shared.storageList.get(baseStorage) as? RemoteStorageBase else {
            return false
        }
        
        let viewContext = CloudFactory.shared.data.backgroundContext
        let storage = storageName ?? ""
        var targetObjectID: NSManagedObjectID? = nil
        
        await viewContext.perform {
            let fetchRequest = NSFetchRequest<RemoteData>(entityName: "RemoteData")
            fetchRequest.predicate = NSPredicate(format: "id == %@ && storage == %@", fileId, storage)
            fetchRequest.fetchLimit = 1
            targetObjectID = (try? viewContext.fetch(fetchRequest))?.first?.objectID
        }
        
        guard await s.delete(fileId: baseFileId) else {
            return false
        }
        
        await viewContext.perform {
            if let objID = targetObjectID, let existing = try? viewContext.existingObject(with: objID) as? RemoteData {
                ChildStorage.cascadeDelete(item: existing, in: viewContext)
            }
            try? viewContext.save()
        }
        return true
    }
    
    override func renameItem(fileId: String, newname: String) async -> String? {
        guard fileId != "" else {
            return nil
        }
        
        let array = fileId.components(separatedBy: .newlines)
        let baseStorage = array[0]
        let baseFileId = array[1]
        if baseFileId == "" || baseStorage == "" {
            return nil
        }
        guard let b = await CloudFactory.shared.storageList.get(baseStorage)?.get(fileId: baseFileId) else {
            return nil
        }
        guard let c = await CloudFactory.shared.storageList.get(storageName!)?.get(fileId: fileId) else {
            return nil
        }
        
        var parentPath = ""
        let parentId = c.parent
        if parentId != "" {
            parentPath = await getParentPath(parentId: parentId) ?? parentPath
        }
        var newBaseId = ""
        let id = await b.rename(newname: self.ConvertEncryptName(name: newname, folder: b.isFolder))
        if let id = id {
            newBaseId = id
        }
        let decryptName = { name in
            self.ConvertDecryptName(name: name)
        }
        let decryptSize = { size in
            self.ConvertDecryptSize(size: size)
        }

        let viewContext = CloudFactory.shared.data.backgroundContext
        let storage = storageName ?? ""
        var targetObjectID: NSManagedObjectID? = nil
        
        await viewContext.perform {
            let fetchRequest1 = NSFetchRequest<RemoteData>(entityName: "RemoteData")
            fetchRequest1.predicate = NSPredicate(format: "id == %@ && storage == %@", fileId, storage)
            fetchRequest1.fetchLimit = 1
            targetObjectID = (try? viewContext.fetch(fetchRequest1))?.first?.objectID
        }
        
        return await viewContext.perform {
            var ret: String?
            let fetchRequest = NSFetchRequest<RemoteData>(entityName: "RemoteData")
            fetchRequest.predicate = NSPredicate(format: "id == %@ && storage == %@", newBaseId, baseStorage)
            fetchRequest.fetchLimit = 1
            if let results = try? viewContext.fetch(fetchRequest), let item = results.first {
                let newid = "\(item.storage ?? "")\n\(item.id ?? "")"
                let decryptedName = decryptName(item.name ?? "")
                
                if let objID = targetObjectID, let existing = try? viewContext.existingObject(with: objID) as? RemoteData {
                    ChildStorage.cascadeDelete(item: existing, in: viewContext)
                }
                
                let targetItem = RemoteData(context: viewContext)
                targetItem.storage = storage
                targetItem.id = newid
                targetItem.name = decryptedName
                
                let comp = decryptedName.components(separatedBy: ".")
                if comp.count >= 1 {
                    targetItem.ext = comp.last!.lowercased()
                } else {
                    targetItem.ext = ""
                }
                
                targetItem.cdate = item.cdate
                targetItem.mdate = item.mdate
                targetItem.folder = item.folder
                targetItem.size = decryptSize(item.size)
                targetItem.parent = parentId
                
                if parentId == "" {
                    targetItem.path = "\(storage):/\(decryptedName)"
                } else {
                    targetItem.path = "\(parentPath)/\(decryptedName)"
                }
                
                targetItem.baseStorage = storage
                targetItem.baseId = id

                ret = newid
            }
            try? viewContext.save()
            return ret
        }
    }
    
    override func changeTime(fileId: String, newdate: Date) async -> String? {
        guard fileId != "" else {
            return nil
        }
        
        let array = fileId.components(separatedBy: .newlines)
        let baseStorage = array[0]
        let baseFileId = array[1]
        if baseFileId == "" || baseStorage == "" {
            return nil
        }
        guard let b = await CloudFactory.shared.storageList.get(baseStorage)?.get(fileId: baseFileId) else {
            return nil
        }
        guard let c = await CloudFactory.shared.storageList.get(storageName!)?.get(fileId: fileId) else {
            return nil
        }
        
        var parentPath = ""
        let parentId = c.parent
        if parentId != "" {
            parentPath = await getParentPath(parentId: parentId) ?? parentPath
        }
        var newBaseId = ""
        let id = await b.changetime(newdate: newdate)
        if let id = id {
            newBaseId = id
        }
        let decryptName = { name in
            self.ConvertDecryptName(name: name)
        }
        let decryptSize = { size in
            self.ConvertDecryptSize(size: size)
        }

        let viewContext = CloudFactory.shared.data.backgroundContext
        let storage = storageName ?? ""
        var targetObjectID: NSManagedObjectID? = nil
        
        await viewContext.perform {
            let fetchRequest1 = NSFetchRequest<RemoteData>(entityName: "RemoteData")
            fetchRequest1.predicate = NSPredicate(format: "id == %@ && storage == %@", fileId, storage)
            fetchRequest1.fetchLimit = 1
            targetObjectID = (try? viewContext.fetch(fetchRequest1))?.first?.objectID
        }
        
        return await viewContext.perform {
            var ret: String?
            let fetchRequest = NSFetchRequest<RemoteData>(entityName: "RemoteData")
            fetchRequest.predicate = NSPredicate(format: "id == %@ && storage == %@", newBaseId, baseStorage)
            fetchRequest.fetchLimit = 1
            if let results = try? viewContext.fetch(fetchRequest), let item = results.first {
                let newid = "\(item.storage ?? "")\n\(item.id ?? "")"
                let decryptedName = decryptName(item.name ?? "")
                
                if let objID = targetObjectID, let existing = try? viewContext.existingObject(with: objID) as? RemoteData {
                    ChildStorage.cascadeDelete(item: existing, in: viewContext)
                }
                
                let targetItem = RemoteData(context: viewContext)
                targetItem.storage = storage
                targetItem.id = newid
                targetItem.name = decryptedName
                
                let comp = decryptedName.components(separatedBy: ".")
                if comp.count >= 1 {
                    targetItem.ext = comp.last!.lowercased()
                } else {
                    targetItem.ext = ""
                }
                
                targetItem.cdate = item.cdate
                targetItem.mdate = item.mdate
                targetItem.folder = item.folder
                targetItem.size = decryptSize(item.size)
                targetItem.parent = parentId
                
                if parentId == "" {
                    targetItem.path = "\(storage):/\(decryptedName)"
                } else {
                    targetItem.path = "\(parentPath)/\(decryptedName)"
                }
                
                targetItem.baseStorage = storage
                targetItem.baseId = id

                ret = newid
            }
            try? viewContext.save()
            return ret
        }
    }
    
    override func moveItem(fileId: String, fromParentId: String, toParentId: String) async -> String? {
        guard fileId != "" else {
            return nil
        }
        
        let array = fileId.components(separatedBy: .newlines)
        let baseStorage = array[0]
        let baseFileId = array[1]
        if baseFileId == "" || baseStorage == "" {
            return nil
        }
        
        let array3 = (toParentId == "") ? [baseRootStorage, baseRootFileId] : toParentId.components(separatedBy: .newlines)
        let tobaseStorage = array3[0]
        let tobaseFileId = array3[1]
        if tobaseStorage == "" {
            return nil
        }
        
        if baseStorage != tobaseStorage {
            return nil
        }
        
        guard let b = await CloudFactory.shared.storageList.get(baseStorage)?.get(fileId: baseFileId) else {
            return nil
        }
        
        var toParentPath = "\(tobaseStorage):/"
        if toParentId != "" {
            toParentPath = await getParentPath(parentId: toParentId) ?? toParentPath
        }
        
        var newBaseId = ""
        let id = await b.move(toParentId: tobaseFileId)
        if let id = id {
            newBaseId = id
        }
        let decryptName = { name in
            self.ConvertDecryptName(name: name)
        }
        let decryptSize = { size in
            self.ConvertDecryptSize(size: size)
        }

        let viewContext = CloudFactory.shared.data.backgroundContext
        let storage = storageName ?? ""
        var targetObjectID: NSManagedObjectID? = nil
        
        await viewContext.perform {
            let fetchRequest1 = NSFetchRequest<RemoteData>(entityName: "RemoteData")
            fetchRequest1.predicate = NSPredicate(format: "id == %@ && storage == %@", fileId, storage)
            fetchRequest1.fetchLimit = 1
            targetObjectID = (try? viewContext.fetch(fetchRequest1))?.first?.objectID
        }
        
        return await viewContext.perform {
            var ret: String?
            let fetchRequest = NSFetchRequest<RemoteData>(entityName: "RemoteData")
            fetchRequest.predicate = NSPredicate(format: "id == %@ && storage == %@", newBaseId, baseStorage)
            fetchRequest.fetchLimit = 1
            if let results = try? viewContext.fetch(fetchRequest), let item = results.first {
                let newid = "\(item.storage ?? "")\n\(item.id ?? "")"
                let decryptedName = decryptName(item.name ?? "")
                
                if let objID = targetObjectID, let existing = try? viewContext.existingObject(with: objID) as? RemoteData {
                    ChildStorage.cascadeDelete(item: existing, in: viewContext)
                }
                
                let targetItem = RemoteData(context: viewContext)
                targetItem.storage = storage
                targetItem.id = newid
                targetItem.name = decryptedName
                
                let comp = decryptedName.components(separatedBy: ".")
                if comp.count >= 1 {
                    targetItem.ext = comp.last!.lowercased()
                } else {
                    targetItem.ext = ""
                }
                
                targetItem.cdate = item.cdate
                targetItem.mdate = item.mdate
                targetItem.folder = item.folder
                targetItem.size = decryptSize(item.size)
                targetItem.parent = toParentId
                
                if toParentId == "" {
                    targetItem.path = "\(storage):/\(decryptedName)"
                } else {
                    targetItem.path = "\(toParentPath)/\(decryptedName)"
                }
                
                targetItem.baseStorage = storage
                targetItem.baseId = id

                ret = newid
            }
            try? viewContext.save()
            return ret
        }
    }
    
    override func uploadFile(parentId: String, uploadname: String, target: URL, progress: ((Int64, Int64) async throws -> Void)? = nil) async throws -> String? {
        os_log("%{public}@", log: log, type: .debug, "uploadFile(\(String(describing: type(of: self))):\(storageName ?? "") \(uploadname)->\(parentId) \(target)")
        defer {
            try? FileManager.default.removeItem(at: target)
        }
        
        let array = (parentId == "") ? [baseRootStorage, baseRootFileId] : parentId.components(separatedBy: .newlines)
        let baseStorage = array[0]
        let baseFileId = array[1]
        if baseStorage == "" {
            return nil
        }
        
        guard let s = await CloudFactory.shared.storageList.get(baseStorage) as? RemoteStorageBase else {
            return nil
        }
        guard let b = await CloudFactory.shared.storageList.get(baseStorage)?.get(fileId: baseFileId) else {
            return nil
        }
        let parentPath = b.path
        let storage = storageName ?? ""
        let decryptName = { name in
            self.ConvertDecryptName(name: name)
        }
        let decryptSize = { size in
            self.ConvertDecryptSize(size: size)
        }

        if let crypttarget = processFile(target: target) {
            let newBaseId = try await s.upload(parentId: baseFileId, uploadname: ConvertEncryptName(name: uploadname, folder: false), target: crypttarget, progress: progress)
            guard let newBaseId = newBaseId else {
                return nil
            }
            let viewContext = CloudFactory.shared.data.backgroundContext
            return await viewContext.perform {
                var ret: String? = nil
                let fetchRequest = NSFetchRequest<RemoteData>(entityName: "RemoteData")
                fetchRequest.predicate = NSPredicate(format: "id == %@ && storage == %@", newBaseId, baseStorage)
                fetchRequest.fetchLimit = 1
                if let results = try? viewContext.fetch(fetchRequest), let item = results.first {
                    let newid = "\(item.storage ?? "")\n\(item.id ?? "")"
                    let decryptedName = decryptName(item.name ?? "")
                    
                    let existingFetch = NSFetchRequest<RemoteData>(entityName: "RemoteData")
                    existingFetch.predicate = NSPredicate(format: "id == %@ && storage == %@", newid, storage)
                    existingFetch.fetchLimit = 1
                    let existing = (try? viewContext.fetch(existingFetch))?.first
                    
                    let targetItem = existing ?? RemoteData(context: viewContext)
                    targetItem.storage = storage
                    targetItem.id = newid
                    targetItem.name = decryptedName
                    
                    let comp = decryptedName.components(separatedBy: ".")
                    if comp.count >= 1 {
                        targetItem.ext = comp.last!.lowercased()
                    } else {
                        targetItem.ext = ""
                    }
                    
                    targetItem.cdate = item.cdate
                    targetItem.mdate = item.mdate
                    targetItem.folder = item.folder
                    targetItem.size = decryptSize(item.size)
                    targetItem.parent = parentId
                    
                    if parentId == "" {
                        targetItem.path = "\(storage):/\(decryptedName)"
                    } else {
                        targetItem.path = "\(parentPath)/\(decryptedName)"
                    }

                    targetItem.baseStorage = item.storage
                    targetItem.baseId = item.id
                    
                    ret = newid
                }
                try? viewContext.save()
                return ret
            }
        }
        return nil
    }
    
    func processFile(target: URL) -> URL? {
        return target
    }
    
    override func readFile(fileId: String, start: Int64?, length: Int64?) async throws -> Data? {
        let array = fileId.components(separatedBy: .newlines)
        let baseStorage = array[0]
        let baseFileId = array[1]
        if baseFileId == "" || baseStorage == "" {
            return nil
        }
        guard let s = await CloudFactory.shared.storageList.get(baseStorage) else {
            return nil
        }
        return try await s.read(fileId: baseFileId, start: start, length: length)
    }
    
    override public func targetIsMovable(srcFileId: String, dstFileId: String) async -> Bool {
        let sarray = srcFileId.components(separatedBy: .newlines)
        let sBaseStorage = sarray[0]
        let sBaseFileId = sarray[1]
        
        let darray = dstFileId.components(separatedBy: .newlines)
        let dBaseStorage = darray[0]
        let dBaseFileId = darray[1]

        if sBaseStorage == dBaseStorage {
            return await CloudFactory.shared.storageList.get(sBaseStorage)?.targetIsMovable(srcFileId: sBaseFileId, dstFileId: dBaseFileId) ?? false
        }
        return false
    }
}

extension InputStream {
    // Read until the buffer is full or the stream ends. read() may return fewer bytes than asked for
    // in the middle of a stream; the encryption loops take a short block as the last one, so a short
    // read there would end (or corrupt) the encrypted file early.
    // Returns the bytes read: less than maxLength only at the end of the stream, or -1 on an error.
    func readFully(_ buffer: UnsafeMutablePointer<UInt8>, maxLength: Int) -> Int {
        var total = 0
        while total < maxLength {
            let n = read(buffer + total, maxLength: maxLength - total)
            if n < 0 {
                return -1
            }
            if n == 0 {
                break
            }
            total += n
        }
        return total
    }
}
