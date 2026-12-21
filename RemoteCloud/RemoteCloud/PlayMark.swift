//
//  PlayMark.swift
//  RemoteCloud
//
//  Created by rei9 on 2025/11/17.
//  Copyright © 2025 lithium03. All rights reserved.
//

import Foundation
import CoreData
import CloudKit
import CommonCrypto

// mutable state (cloudWriteTail, cloudWriteQueued) is only touched inside backgroundContext.perform
public class PlayMark: @unchecked Sendable {
    // MARK: - Core Data stack
    public lazy var persistentContainer: NSPersistentContainer = {
        /*
         The persistent container for the application. This implementation
         creates and returns a container, having loaded the store for the
         application to it. This property is optional since there are legitimate
         error conditions that could cause the creation of the store to fail.
         */
        let modelURL = Bundle(for: CloudFactory.self).url(forResource: "playmark", withExtension: "momd")!
        let mom = NSManagedObjectModel(contentsOf: modelURL)!
        
        let container = NSPersistentContainer(name: "playmark", managedObjectModel: mom)
        let location = container.persistentStoreDescriptions.first!.url!
        let description = NSPersistentStoreDescription(url: location)
        description.shouldInferMappingModelAutomatically = true
        description.shouldMigrateStoreAutomatically = true
        container.persistentStoreDescriptions = [description]
        
        let semaphore = DispatchSemaphore(value: 0)
        container.loadPersistentStores(completionHandler: { (storeDescription, error) in
            defer {
                semaphore.signal()
            }
            if let error = error as NSError? {
                // Replace this implementation with code to handle the error appropriately.
                // fatalError() causes the application to generate a crash log and terminate. You should not use this function in a shipping application, although it may be useful during development.
                
                /*
                 Typical reasons for an error here include:
                 * The parent directory does not exist, cannot be created, or disallows writing.
                 * The persistent store is not accessible, due to permissions or data protection when the device is locked.
                 * The device is out of space.
                 * The store could not be migrated to the current model version.
                 Check the error message to determine what the actual problem was.
                 */
                fatalError("Unresolved error \(error), \(error.userInfo)")
            }
        })
        semaphore.wait()
        return container
    }()
    
    public lazy var backgroundContext: NSManagedObjectContext = {
        let context = persistentContainer.newBackgroundContext()
        context.mergePolicy = NSMergeByPropertyObjectTrumpMergePolicy
        return context
    }()
    
    // The cloud writes run one after another in the order they were queued, without the caller waiting:
    // a mark set and removed quickly must not reach the cloud in the reverse order.
    // Only touched inside backgroundContext.perform (serial).
    private var cloudWriteTail: Task<Void, Never>?
    // queued cloud writes per hashed target: a merge leaves those targets alone
    private var cloudWriteQueued: [String: Int] = [:]

    // Sync state of a local mark:
    //  - synced:  syncDate != nil && mdate == syncDate (both hold the time of the cloud record)
    //  - pending: changed here and not in the cloud yet (mdate is the local time of the change)
    //  - removed: position < 0, a removal not yet sent to the cloud. It stays until the cloud record
    //             is deleted, so a failed removal is sent again and the old cloud record does not come back.
    // A synced mark that is no longer in the cloud was removed on another device, and is removed here too.
    private static let removedPosition = -1.0
    private static let checkBatch = 100

    private enum CloudWriteResult {
        case saved(Date)
        case removed
        case failed
    }

    // MARK: - Helpers
    private func hashString(_ input: String) -> String {
        guard let data = input.cString(using: .utf8) else { return "" }
        var result = [UInt8](repeating: 0, count: Int(CC_SHA512_DIGEST_LENGTH))
        CC_SHA512(data, CC_LONG(data.count - 1), &result)
        return result.map { String(format: "%02hhx", $0) }.joined()
    }

    private var cloudSyncEnabled: Bool {
        UserDefaults.standard.bool(forKey: "cloudPlaypos")
    }

    private var cloudAvailable: Bool {
        cloudSyncEnabled && FileManager.default.ubiquityIdentityToken != nil
    }

    private func isSynced(_ mark: Mark) -> Bool {
        mark.syncDate != nil && mark.mdate == mark.syncDate
    }

    // the newest local mark of a target (call inside backgroundContext.perform)
    private func fetchMark(_ id: String, storage: String, context: NSManagedObjectContext) -> Mark? {
        let fetchRequest = NSFetchRequest<Mark>(entityName: "Mark")
        fetchRequest.predicate = NSPredicate(format: "id == %@ && storage == %@", id, storage)
        fetchRequest.sortDescriptors = [NSSortDescriptor(key: "mdate", ascending: false)]
        fetchRequest.fetchLimit = 1
        return (try? context.fetch(fetchRequest))?.first
    }

    // MARK: - Public Methods
    public func getMark(storage: String, targetIDs: [String], parentID: String) async -> [String: Double] {
        guard UserDefaults.standard.bool(forKey: "savePlaypos") else { return [:] }

        let hashedParent = hashString("storage=\(storage),target=\(parentID)")
        guard !hashedParent.isEmpty else { return [:] }

        if cloudAvailable {
            await mergeCloudMark(storage: storage,
                                 query: NSPredicate(format: "parentId == %@", argumentArray: [hashedParent]),
                                 localKey: "parent", localValue: hashedParent)
        }
        
        var targets: [String: String] = [:]
        for targetId in targetIDs {
            let hashedTarget = hashString("storage=\(storage),target=\(targetId)")
            if !hashedTarget.isEmpty {
                targets[hashedTarget] = targetId
            }
        }
        
        let context = backgroundContext
        return await context.perform {
            let fetchRequest = NSFetchRequest<Mark>(entityName: "Mark")
            fetchRequest.predicate = NSPredicate(format: "parent == %@ && storage == %@ && position >= 0", hashedParent, storage)
            fetchRequest.sortDescriptors = [NSSortDescriptor(key: "mdate", ascending: false)]
            
            var results: [String: Double] = [:]
            if let marks = try? context.fetch(fetchRequest) {
                for item in marks {
                    if let hashedId = item.id, let orgId = targets[hashedId] {
                        if results[orgId] == nil {
                            results[orgId] = item.position
                        }
                    }
                }
            }
            return results
        }
    }
    
    public func getMark(storage: String, targetID: String) async -> Double? {
        guard UserDefaults.standard.bool(forKey: "savePlaypos") else { return nil }
        
        let hashedTarget = hashString("storage=\(storage),target=\(targetID)")
        guard !hashedTarget.isEmpty else { return nil }

        if cloudAvailable {
            await mergeCloudMark(storage: storage,
                                 query: NSPredicate(format: "targetId == %@", argumentArray: [hashedTarget]),
                                 localKey: "id", localValue: hashedTarget)
        }
        
        let context = backgroundContext
        return await context.perform {
            guard let mark = self.fetchMark(hashedTarget, storage: storage, context: context), mark.position >= 0 else { return nil }
            return mark.position
        }
    }
    
    public func setMark(storage: String, targetID: String, parentID: String, position: Double?) async {
        guard UserDefaults.standard.bool(forKey: "savePlaypos") else { return }
        
        let hashedTarget = hashString("storage=\(storage),target=\(targetID)")
        let hashedParent = hashString("storage=\(storage),target=\(parentID)")
        guard !hashedTarget.isEmpty, !hashedParent.isEmpty else { return }

        let syncEnabled = cloudSyncEnabled
        let canSyncNow = cloudAvailable
        let context = backgroundContext
        await context.perform {
            let fetchRequest = NSFetchRequest<Mark>(entityName: "Mark")
            fetchRequest.predicate = NSPredicate(format: "id == %@ && storage == %@", hashedTarget, storage)
            fetchRequest.sortDescriptors = [NSSortDescriptor(key: "mdate", ascending: false)]
            // older versions could leave several marks for one target: keep only one
            let existingMarks = (try? context.fetch(fetchRequest)) ?? []
            for extra in existingMarks.dropFirst() {
                context.delete(extra)
            }
            let now = Date()

            if let pos = position {
                let markToSave = existingMarks.first ?? Mark(context: context)
                markToSave.id = hashedTarget
                markToSave.parent = hashedParent
                markToSave.storage = storage
                markToSave.position = pos
                markToSave.mdate = now
            } else if syncEnabled, let mark = existingMarks.first {
                // keep it as a pending removal until the cloud record is deleted
                mark.position = Self.removedPosition
                mark.mdate = now
            } else if let mark = existingMarks.first {
                context.delete(mark)
            }
            try? context.save()

            // The local mark is saved: the caller (for example the player between two items) does not wait for the cloud.
            if canSyncNow {
                self.queueCloudWrite(storage: storage, hashedTarget: hashedTarget, hashedParent: hashedParent, position: position, mdate: now)
            }
        }
    }

    // Check a part of the local marks against the cloud: send the pending ones again, and remove the ones
    // removed on another device. Each call goes on from where the previous one stopped, so a few launches go round.
    public func checkCloudMarks() async {
        guard UserDefaults.standard.bool(forKey: "savePlaypos"), cloudAvailable else { return }
        let cursorKey = "playMarkCheckCursor"
        let cursor = UserDefaults.standard.string(forKey: cursorKey) ?? ""

        let context = backgroundContext
        let toVerify: [(id: String, storage: String)] = await context.perform {
            func fetch(after: String) -> [Mark] {
                let fetchRequest = NSFetchRequest<Mark>(entityName: "Mark")
                fetchRequest.predicate = NSPredicate(format: "id > %@", after)
                fetchRequest.sortDescriptors = [NSSortDescriptor(key: "id", ascending: true)]
                fetchRequest.fetchLimit = Self.checkBatch
                return (try? context.fetch(fetchRequest)) ?? []
            }
            var marks = fetch(after: cursor)
            if marks.isEmpty, !cursor.isEmpty {
                marks = fetch(after: "")
            }
            UserDefaults.standard.set(marks.count < Self.checkBatch ? "" : (marks.last?.id ?? ""), forKey: cursorKey)

            var toVerify: [(id: String, storage: String)] = []
            for mark in marks {
                guard let id = mark.id, let storage = mark.storage, self.cloudWriteQueued[id] == nil else { continue }
                if self.isSynced(mark) {
                    toVerify.append((id, storage))
                } else {
                    self.queueLocalMark(mark)
                }
            }
            return toVerify
        }
        await verifyCloudMarks(toVerify)
    }
    
    // MARK: - CloudKit Sync Methods

    // Cloud records are named by the hashed target (recordName == targetId), so a record is
    // saved and deleted by its ID without a query. A CloudKit query can lag behind recent saves,
    // which made the old query-then-save flow create duplicates and miss deletions.
    // Records made by older versions have a random recordName; they are moved to the hashed name
    // when a query finds them (see migrateLegacyCloudMark).
    private func cloudRecordID(_ hashedTarget: String) -> CKRecord.ID {
        CKRecord.ID(recordName: hashedTarget)
    }

    private func isLegacy(_ record: CKRecord) -> Bool {
        record.recordID.recordName != (record["targetId"] as? String)
    }

    // queue the cloud write of a pending local mark (call inside backgroundContext.perform)
    private func queueLocalMark(_ mark: Mark) {
        guard let id = mark.id, let parent = mark.parent, let storage = mark.storage else { return }
        queueCloudWrite(storage: storage, hashedTarget: id, hashedParent: parent, position: mark.position < 0 ? nil : mark.position, mdate: mark.mdate)
    }

    // call inside backgroundContext.perform
    private func queueCloudWrite(storage: String, hashedTarget: String, hashedParent: String, position: Double?, mdate: Date?) {
        cloudWriteQueued[hashedTarget, default: 0] += 1
        let previous = cloudWriteTail
        cloudWriteTail = Task {
            await previous?.value
            let result = await self.writeCloudMark(hashedTarget: hashedTarget, hashedParent: hashedParent, position: position)
            await self.finishCloudWrite(storage: storage, hashedTarget: hashedTarget, mdate: mdate, result: result)
        }
    }

    // Record the result on the local mark, unless it was changed again meanwhile (the later write handles that).
    // A failed write leaves the mark pending; it is sent again by the next merge or check.
    private func finishCloudWrite(storage: String, hashedTarget: String, mdate: Date?, result: CloudWriteResult) async {
        let context = backgroundContext
        await context.perform {
            if let n = self.cloudWriteQueued[hashedTarget], n > 1 {
                self.cloudWriteQueued[hashedTarget] = n - 1
            } else {
                self.cloudWriteQueued[hashedTarget] = nil
            }
            guard let mark = self.fetchMark(hashedTarget, storage: storage, context: context), mark.mdate == mdate else { return }
            switch result {
            case .saved(let date):
                guard mark.position >= 0 else { return }
                mark.mdate = date
                mark.syncDate = date
            case .removed:
                guard mark.position < 0 else { return }
                context.delete(mark)
            case .failed:
                return
            }
            try? context.save()
        }
    }

    private func writeCloudMark(hashedTarget: String, hashedParent: String, position: Double?) async -> CloudWriteResult {
        let ckDatabase = CKContainer.default().privateCloudDatabase
        let recordID = cloudRecordID(hashedTarget)
        var result = CloudWriteResult.failed
        
        if let position {
            let ckRecord = CKRecord(recordType: "PlayTime", recordID: recordID)
            ckRecord["lastPosition"] = position
            ckRecord["targetId"] = hashedTarget
            ckRecord["parentId"] = hashedParent
            do {
                // creates the record, or overwrites these keys of an existing one, without reading it first
                let (saveResults, _) = try await ckDatabase.modifyRecords(saving: [ckRecord], deleting: [], savePolicy: .changedKeys)
                switch saveResults[recordID] {
                case .success(let saved):
                    result = .saved(saved.modificationDate ?? Date())
                case .failure(let error):
                    print("CloudKit save error: \(error)")
                case nil:
                    break
                }
            } catch {
                print("CloudKit save error: \(error)")
            }
        } else {
            do {
                try await ckDatabase.deleteRecord(withID: recordID)
                result = .removed
            } catch let error as CKError where error.code == .unknownItem {
                // nothing saved under the hashed name
                result = .removed
            } catch {
                print("CloudKit delete error: \(error)")
            }
        }

        // drop records of this target made by older versions; they are old, so the query sees them.
        // A removal is done only when they are gone too, or they would bring the mark back.
        do {
            let ckQuery = CKQuery(recordType: "PlayTime", predicate: NSPredicate(format: "targetId == %@", argumentArray: [hashedTarget]))
            let queryResult = try await ckDatabase.records(matching: ckQuery)
            let legacy = queryResult.matchResults.compactMap { (_, r) -> CKRecord? in try? r.get() }.filter { isLegacy($0) }
            if !legacy.isEmpty {
                let (_, deleteResults) = try await ckDatabase.modifyRecords(saving: [], deleting: legacy.map(\.recordID))
                for case (_, .failure(let error)) in deleteResults where (error as? CKError)?.code != .unknownItem {
                    print("CloudKit delete error: \(error)")
                    if position == nil { result = .failed }
                }
            }
        } catch {
            print("CloudKit query error: \(error)")
            if position == nil { result = .failed }
        }
        return result
    }

    // Query the cloud, then fetch the found records by ID: a query can still list records deleted a while ago
    // (its index lags behind), while a fetch by ID is up to date. nil when the cloud cannot be reached.
    private func fetchCloudRecords(_ predicate: NSPredicate) async -> [CKRecord]? {
        let ckDatabase = CKContainer.default().privateCloudDatabase
        let ckQuery = CKQuery(recordType: "PlayTime", predicate: predicate)
        var records: [CKRecord] = []
        do {
            let result = try await ckDatabase.records(matching: ckQuery)
            let ids = result.matchResults.map(\.0)
            for start in stride(from: 0, to: ids.count, by: 200) {
                let chunk = Array(ids[start..<min(start + 200, ids.count)])
                let fetched = try await ckDatabase.records(for: chunk)
                for (_, r) in fetched {
                    switch r {
                    case .success(let record):
                        records.append(record)
                    case .failure(let error):
                        if (error as? CKError)?.code != .unknownItem {
                            print("CloudKit fetch error: \(error)")
                        }
                    }
                }
            }
        } catch {
            print("CloudKit query error: \(error)")
            return nil
        }
        return records
    }

    // Take the cloud record into a local mark (call inside backgroundContext.perform).
    private func takeCloudRecord(_ record: CKRecord, into mark: Mark?, id: String, storage: String, context: NSManagedObjectContext) {
        guard let pos = record["lastPosition"] as? Double,
              let parent = record["parentId"] as? String else { return }
        let cloudDate = record.modificationDate ?? Date()
        let markToSave = mark ?? Mark(context: context)
        markToSave.id = id
        markToSave.parent = parent
        markToSave.storage = storage
        markToSave.position = pos
        markToSave.mdate = cloudDate
        markToSave.syncDate = cloudDate
    }

    // Bring the cloud and the local marks of one scope (a folder, or a target) together:
    // newer cloud records come in, pending local changes go out, and synced local marks that are
    // no longer in the cloud (removed on another device) are removed here after a check by ID.
    private func mergeCloudMark(storage: String, query: NSPredicate, localKey: String, localValue: String) async {
        guard let records = await fetchCloudRecords(query) else { return }

        var byTarget: [String: [CKRecord]] = [:]
        for record in records {
            guard let id = record["targetId"] as? String else { continue }
            byTarget[id, default: []].append(record)
        }

        let context = backgroundContext
        let (toVerify, toMigrate) = await context.perform { () -> ([(id: String, storage: String)], [(record: CKRecord?, legacy: [CKRecord])]) in
            // the local marks of the same scope, one per target (older duplicates are removed)
            let fetchRequest = NSFetchRequest<Mark>(entityName: "Mark")
            fetchRequest.predicate = NSPredicate(format: "%K == %@ && storage == %@", localKey, localValue, storage)
            fetchRequest.sortDescriptors = [NSSortDescriptor(key: "mdate", ascending: false)]
            var locals: [String: Mark] = [:]
            for mark in (try? context.fetch(fetchRequest)) ?? [] {
                guard let id = mark.id else { continue }
                if locals[id] == nil {
                    locals[id] = mark
                } else {
                    context.delete(mark)
                }
            }

            var toMigrate: [(record: CKRecord?, legacy: [CKRecord])] = []
            for (id, group) in byTarget {
                let mark = locals.removeValue(forKey: id) ?? self.fetchMark(id, storage: storage, context: context)
                // a write of this target is on its way: it decides the cloud record
                if self.cloudWriteQueued[id] != nil { continue }

                // one record per target: the one with the hashed name, else the newest legacy one
                let legacy = group.filter { self.isLegacy($0) }
                let hasHashed = group.contains { !self.isLegacy($0) }
                let current = group.first { !self.isLegacy($0) }
                    ?? legacy.max { ($0.modificationDate ?? .distantPast) < ($1.modificationDate ?? .distantPast) }
                guard let record = current else { continue }
                let cloudDate = record.modificationDate ?? .distantPast

                if let mark {
                    if self.isSynced(mark) {
                        if let syncDate = mark.syncDate, cloudDate > syncDate {
                            // changed on another device
                            self.takeCloudRecord(record, into: mark, id: id, storage: storage, context: context)
                        }
                    } else if cloudDate <= (mark.mdate ?? .distantPast) {
                        // changed (or removed) here after the cloud record: send it again.
                        // The write also drops the legacy records.
                        self.queueLocalMark(mark)
                        continue
                    } else {
                        // changed on another device after the change here
                        self.takeCloudRecord(record, into: mark, id: id, storage: storage, context: context)
                    }
                } else {
                    self.takeCloudRecord(record, into: nil, id: id, storage: storage, context: context)
                }
                if !legacy.isEmpty {
                    toMigrate.append((hasHashed ? nil : record, legacy))
                }
            }

            // local marks the cloud did not list
            var toVerify: [(id: String, storage: String)] = []
            for (id, mark) in locals {
                if self.cloudWriteQueued[id] != nil { continue }
                if self.isSynced(mark) {
                    toVerify.append((id, storage))
                } else {
                    self.queueLocalMark(mark)
                }
            }
            try? context.save()
            return (toVerify, toMigrate)
        }

        await verifyCloudMarks(toVerify)
        for item in toMigrate {
            await migrateLegacyCloudMark(copyFrom: item.record, legacy: item.legacy)
        }
    }

    // Synced local marks the cloud did not list: fetch them by ID (up to date) and remove the ones
    // removed on another device. Marks that cannot be checked now are left as they are.
    private func verifyCloudMarks(_ items: [(id: String, storage: String)]) async {
        guard !items.isEmpty else { return }
        let ckDatabase = CKContainer.default().privateCloudDatabase
        var found: [String: CKRecord] = [:]
        var gone: Set<String> = []
        for start in stride(from: 0, to: items.count, by: 200) {
            let chunk = items[start..<min(start + 200, items.count)]
            do {
                let fetched = try await ckDatabase.records(for: chunk.map { cloudRecordID($0.id) })
                for (recordID, r) in fetched {
                    switch r {
                    case .success(let record):
                        found[recordID.recordName] = record
                    case .failure(let error):
                        if (error as? CKError)?.code == .unknownItem {
                            gone.insert(recordID.recordName)
                        } else {
                            print("CloudKit fetch error: \(error)")
                        }
                    }
                }
            } catch {
                print("CloudKit fetch error: \(error)")
                return
            }
        }

        let context = backgroundContext
        await context.perform {
            for (id, storage) in items {
                guard self.cloudWriteQueued[id] == nil,
                      let mark = self.fetchMark(id, storage: storage, context: context),
                      self.isSynced(mark) else { continue }
                if gone.contains(id) {
                    context.delete(mark)
                } else if let record = found[id], let syncDate = mark.syncDate, (record.modificationDate ?? .distantPast) > syncDate {
                    self.takeCloudRecord(record, into: mark, id: id, storage: storage, context: context)
                }
            }
            try? context.save()
        }
    }

    // Move a legacy record to the hashed name: copy it (only when no hashed record exists yet),
    // then delete the legacy ones. The legacy ones are kept if the copy failed.
    private func migrateLegacyCloudMark(copyFrom record: CKRecord?, legacy: [CKRecord]) async {
        let ckDatabase = CKContainer.default().privateCloudDatabase
        if let record, let id = record["targetId"] as? String {
            let newRecord = CKRecord(recordType: "PlayTime", recordID: cloudRecordID(id))
            newRecord["lastPosition"] = record["lastPosition"]
            newRecord["targetId"] = record["targetId"]
            newRecord["parentId"] = record["parentId"]
            do {
                // create only: if a hashed record already exists, it is newer and stays
                let (saveResults, _) = try await ckDatabase.modifyRecords(saving: [newRecord], deleting: [], savePolicy: .ifServerRecordUnchanged)
                if case .failure(let error) = saveResults[newRecord.recordID] {
                    if (error as? CKError)?.code != .serverRecordChanged {
                        print("CloudKit migrate error: \(error)")
                        return
                    }
                }
            } catch {
                print("CloudKit migrate error: \(error)")
                return
            }
        }
        do {
            _ = try await ckDatabase.modifyRecords(saving: [], deleting: legacy.map(\.recordID))
        } catch {
            print("CloudKit migrate delete error: \(error)")
        }
    }
}
