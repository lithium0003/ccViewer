//
//  FilesStorage.swift
//  RemoteCloud
//
//  Created by rei8 on 2019/12/02.
//  Copyright © 2019 lithium03. All rights reserved.
//

import Foundation
import CoreData
import os.log
import UIKit
import CoreServices
internal import UniformTypeIdentifiers
import SwiftUI
import AuthenticationServices

private enum FilePickerPhase {
    case pickingRoot
    case browsing(rootURL: URL, subpath: [String], subfolders: [String])
    case finished
}

struct FileStorageSelectUIView: View {
    let authContinuation: CheckedContinuation<Bool, Never>
    /// bookmark of the picked root and the chosen subfolder path below it ("" for the root itself)
    let save: (Data, String) async -> Void
    @State private var phase = FilePickerPhase.pickingRoot
    @State private var showFileImporter = false

    var body: some View {
        content
            .navigationTitle("Choose Folder")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { finish(false) }
                }
                if case let .browsing(rootURL, subpath, _) = phase {
                    ToolbarItem(placement: .confirmationAction) {
                        Button("Use this folder") { useFolder(rootURL: rootURL, subpath: subpath) }
                    }
                }
            }
            .fileImporter(
                isPresented: $showFileImporter,
                allowedContentTypes: [.folder],
                allowsMultipleSelection: false,
                onCompletion: { result in
                    guard case .pickingRoot = phase else { return }
                    switch result {
                    case .success(let urls):
                        guard let url = urls.first, url.startAccessingSecurityScopedResource() else {
                            finish(false)
                            return
                        }
                        phase = .browsing(rootURL: url, subpath: [], subfolders: Self.subfolders(of: url))
                    case .failure(let error):
                        print(error)
                        finish(false)
                    }
                },
                onCancellation: {
                    if case .pickingRoot = phase {
                        finish(false)
                    }
                }
            )
            .task {
                try? await Task.sleep(for: .milliseconds(200))
                showFileImporter = true
            }
            .onDisappear { finish(false) }
    }

    @ViewBuilder
    private var content: some View {
        if case let .browsing(rootURL, subpath, subfolders) = phase {
            List {
                Section {
                    Label(([rootURL.lastPathComponent] + subpath).joined(separator: "/"), systemImage: "folder")
                    Button("Choose a different folder") {
                        rootURL.stopAccessingSecurityScopedResource()
                        phase = .pickingRoot
                        showFileImporter = true
                    }
                } header: {
                    Text("Current folder")
                }
                Section {
                    if !subpath.isEmpty {
                        Button {
                            browse(rootURL: rootURL, subpath: Array(subpath.dropLast()))
                        } label: {
                            Label("Parent folder", systemImage: "arrow.up")
                        }
                    }
                    ForEach(subfolders, id: \.self) { folder in
                        Button {
                            browse(rootURL: rootURL, subpath: subpath + [folder])
                        } label: {
                            Label {
                                Text(folder).foregroundStyle(.primary)
                            } icon: {
                                Image(systemName: "folder.fill").foregroundStyle(.blue)
                            }
                        }
                    }
                    if subfolders.isEmpty {
                        Text("No subfolders").foregroundStyle(.secondary)
                    }
                } header: {
                    Text("Subfolders")
                }
                Section {
                    Button("Use this folder") { useFolder(rootURL: rootURL, subpath: subpath) }
                        .frame(maxWidth: .infinity)
                        .bold()
                }
            }
        } else {
            ProgressView("Connecting...")
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
    }

    private func browse(rootURL: URL, subpath: [String]) {
        let folder = FilesStorage.effectiveRoot(from: rootURL, subpath: subpath.joined(separator: "/"))
        phase = .browsing(rootURL: rootURL, subpath: subpath, subfolders: Self.subfolders(of: folder))
    }

    // shortcut: lists on the main thread, move off it if slow file providers make the picker stutter
    private static func subfolders(of url: URL) -> [String] {
        let children = (try? FileManager.default.contentsOfDirectory(at: url, includingPropertiesForKeys: [.isDirectoryKey], options: .skipsHiddenFiles)) ?? []
        return children
            .filter { (try? $0.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true }
            .map(\.lastPathComponent)
            .sorted { $0.localizedCaseInsensitiveCompare($1) == .orderedAscending }
    }

    private func useFolder(rootURL: URL, subpath: [String]) {
        guard case .browsing = phase else { return }
        phase = .finished
        // the picker grants access to the root only: bookmark it, the subfolder is resolved below it on each use
        let bookmark = try? rootURL.bookmarkData(options: .suitableForBookmarkFile, includingResourceValuesForKeys: nil, relativeTo: nil)
        rootURL.stopAccessingSecurityScopedResource()
        guard let bookmark else {
            authContinuation.resume(returning: false)
            return
        }
        Task {
            await save(bookmark, subpath.joined(separator: "/"))
            authContinuation.resume(returning: true)
        }
    }

    private func finish(_ result: Bool) {
        switch phase {
        case .finished:
            return
        case let .browsing(rootURL, _, _):
            rootURL.stopAccessingSecurityScopedResource()
        case .pickingRoot:
            break
        }
        phase = .finished
        authContinuation.resume(returning: result)
    }
}

public class FilesStorage: RemoteStorageBase {
    
    public override func getStorageType() -> CloudStorages {
        return .Files
    }
    
    public convenience init(name: String) {
        self.init()
        service = CloudFactory.getServiceName(service: .Files)
        storageName = name
    }
    
    var cache_bookmarkData = Data()
    func bookmarkData() async -> Data {
        if let name = storageName {
            if let base64 = await getKeyChain(key: "\(name)_bookmarkData"), let bookmark = Data(base64Encoded: base64) {
                cache_bookmarkData = bookmark
            }
            return cache_bookmarkData
        }
        else {
            return Data()
        }
    }
    
    var cache_rootSubpath = ""
    /// subfolder below the bookmarked root used as this storage's root, "" for the bookmarked folder itself
    func rootSubpath() async -> String {
        if let name = storageName, let subpath: String = await getKeyChain(key: "\(name)_rootSubpath") {
            cache_rootSubpath = subpath
        }
        return cache_rootSubpath
    }
    
    func effectiveRoot(from baseUrl: URL) async -> URL {
        FilesStorage.effectiveRoot(from: baseUrl, subpath: await rootSubpath())
    }
    
    class func effectiveRoot(from baseUrl: URL, subpath: String) -> URL {
        subpath.split(separator: "/").reduce(baseUrl) { $0.appendingPathComponent(String($1), isDirectory: true) }
    }
    
    public override func connectionSummary() async -> LocationConnectionSummary {
        var isStale = false
        guard let url = try? await URL(resolvingBookmarkData: bookmarkData(), bookmarkDataIsStale: &isStale) else {
            return LocationConnectionSummary()
        }
        let subpath = await rootSubpath()
        let folderPath = subpath.isEmpty ? url.lastPathComponent : "\(url.lastPathComponent)/\(subpath)"
        let source: String
        if url.path.contains("Mobile Documents") || FileManager.default.isUbiquitousItem(at: url) {
            source = "iCloud Drive"
        } else {
            source = await MainActor.run { UIDevice.current.model }
        }
        return LocationConnectionSummary(path: "\(source) - /\(folderPath)")
    }
    
    public override func auth(callback: @escaping (any View, CheckedContinuation<Bool, Never>) -> Void,  webAuthenticationSession: WebAuthenticationSession, selectItem: @escaping () async -> (String, String)?) async -> Bool {
        os_log("%{public}@", log: log, type: .debug, "auth(files:\(storageName ?? ""))")
        
        let authRet = await withCheckedContinuation { authContinuation in
            Task {
                let presentRet = await withCheckedContinuation { continuation in
                    callback(FileStorageSelectUIView(authContinuation: authContinuation) { bookmarkData, subpath in
                        let name = self.storageName ?? ""
                        let _ = await self.setKeyChain(key: "\(name)_bookmarkData", value: bookmarkData.base64EncodedString())
                        if subpath.isEmpty {
                            let _ = await self.delKeyChain(key: "\(name)_rootSubpath")
                        } else {
                            let _ = await self.setKeyChain(key: "\(name)_rootSubpath", value: subpath)
                        }
                        self.cache_bookmarkData = bookmarkData
                        self.cache_rootSubpath = subpath
                    }, continuation)
                }
                guard presentRet else {
                    authContinuation.resume(returning: false)
                    return
                }
            }
        }
        return authRet
    }
    
    public override var canReauth: Bool {
        get async { true }
    }
    
    /// Picks another folder. The bookmark is written only when the user confirms one, so a cancel keeps the current folder.
    public override func reauth(callback: @escaping (any View, CheckedContinuation<Bool, Never>) -> Void, webAuthenticationSession: WebAuthenticationSession) async -> ReauthResult {
        guard await auth(callback: callback, webAuthenticationSession: webAuthenticationSession, selectItem: { nil }) else {
            return .cancelled
        }
        // the listing belongs to the previous folder
        if let name = storageName {
            await deleteItems(name: name)
        }
        return .success
    }
    
    public override func logout() async {
        if let name = storageName {
            let _ = await delKeyChain(key: "\(name)_bookmarkData")
            let _ = await delKeyChain(key: "\(name)_rootSubpath")
        }
        await super.logout()
    }
    
    override func listChildren(fileId: String = "", path: String = "") async {
        do {
            var isStale = false
            let url = try await URL(resolvingBookmarkData: bookmarkData(), bookmarkDataIsStale: &isStale)
            
            if isStale {
                print("url is Stale", url)
                let bookmarkData = try url.bookmarkData(options: .suitableForBookmarkFile, includingResourceValuesForKeys: nil, relativeTo: nil)
                let _ = await self.setKeyChain(key: "\(self.storageName ?? "")_bookmarkData", value: bookmarkData.base64EncodedString())
            }
            
            guard url.startAccessingSecurityScopedResource() else { return }
            defer { url.stopAccessingSecurityScopedResource() }
            
            var error: NSError? = nil
            let storage = storageName ?? ""
            
            let subpath = await rootSubpath()
            return await withCheckedContinuation { continuation in
                NSFileCoordinator().coordinate(readingItemAt: url, error: &error) { (baseUrl) in
                    let effectiveBase = FilesStorage.effectiveRoot(from: baseUrl, subpath: subpath)
                    var targetURL = effectiveBase
                    if fileId != "" {
                        targetURL.appendPathComponent(fileId, conformingTo: .data)
                    }
                    
                    // the attributes come with the listing: no separate query per item (a network round trip
                    // for a server or a file provider), and read while the coordinated access lasts
                    let keys: [URLResourceKey] = [.isRegularFileKey, .isDirectoryKey, .fileSizeKey, .creationDateKey, .contentModificationDateKey]
                    guard let fileURLs = try? FileManager.default.contentsOfDirectory(at: targetURL, includingPropertiesForKeys: keys) else {
                        continuation.resume()
                        return
                    }
                    let entries: [(id: String, name: String, folder: Bool, size: Int64, cdate: Date?, mdate: Date?)] = fileURLs.compactMap { fileURL in
                        // an item whose attributes cannot be read is treated as gone
                        guard let values = try? fileURL.resourceValues(forKeys: Set(keys)),
                              values.isRegularFile == true || values.isDirectory == true,
                              let id = FilesStorage.getIdFromURL(url: fileURL, baseUrl: effectiveBase) else {
                            return nil
                        }
                        let folder = values.isDirectory == true
                        return (id: id, name: fileURL.lastPathComponent.precomposedStringWithCanonicalMapping, folder: folder,
                                size: folder ? 0 : Int64(values.fileSize ?? 0), cdate: values.creationDate, mdate: values.contentModificationDate)
                    }
                    
                    let viewContext = CloudFactory.shared.data.backgroundContext
                    Task {
                        await viewContext.perform {
                            let fetchRequest = NSFetchRequest<RemoteData>(entityName: "RemoteData")
                            fetchRequest.predicate = NSPredicate(format: "parent == %@ && storage == %@", fileId, storage)
                            let existingResults = (try? viewContext.fetch(fetchRequest)) ?? []
                            
                            var existingDict = existingResults.reduce(into: [String: RemoteData]()) { dict, item in
                                if let id = item.id { dict[id] = item }
                            }
                            
                            for entry in entries {
                                let id = entry.id
                                let name = entry.name
                                let targetItem: RemoteData
                                
                                if let existing = existingDict.removeValue(forKey: id) {
                                    targetItem = existing
                                    targetItem.baseId = nil
                                    targetItem.baseStorage = nil
                                    targetItem.hashstr = nil
                                    targetItem.subinfo = nil
                                    targetItem.subid = nil
                                    targetItem.substart = 0
                                    targetItem.subend = 0
                                } else {
                                    targetItem = RemoteData(context: viewContext)
                                }
                                
                                targetItem.storage = storage
                                targetItem.id = id
                                targetItem.name = name
                                
                                let comp = name.components(separatedBy: ".")
                                if comp.count > 1 && !entry.folder {
                                    targetItem.ext = comp.last!.lowercased()
                                } else {
                                    targetItem.ext = ""
                                }
                                
                                targetItem.cdate = entry.cdate
                                targetItem.mdate = entry.mdate
                                targetItem.folder = entry.folder
                                targetItem.size = entry.size
                                targetItem.parent = fileId
                                
                                if fileId == "" {
                                    targetItem.path = "\(storage):/\(name)"
                                } else {
                                    targetItem.path = "\(path)/\(name)"
                                }
                            }
                            
                            for staleItem in existingDict.values {
                                RemoteStorageBase.cascadeDelete(item: staleItem, in: viewContext)
                            }
                            
                            try? viewContext.save()
                        }
                        continuation.resume()
                    }
                }
                // the accessor is not called when coordination fails: resume here or the caller waits forever
                if error != nil {
                    continuation.resume()
                }
            }
        }
        catch let error {
            print(error)
        }
    }
    
    class func getIdFromURL(url: URL, baseUrl: URL) -> String? {
        let base = baseUrl.pathComponents
        let target = url.pathComponents
        guard base.count <= target.count else { return nil }
        for i in 0..<base.count {
            guard base[i] == target[i] else { return nil }
        }
        return target.dropFirst(base.count).joined(separator: "/")
    }
    
    class func storeItem(item: URL, baseUrl: URL, parentFileId: String? = nil, parentPath: String? = nil, storageName: String, context: NSManagedObjectContext) {
        guard let attr = try? FileManager.default.attributesOfItem(atPath: item.path(percentEncoded: false)) else { return }
        guard let t = attr[.type] as? FileAttributeType, (t == .typeRegular || t == .typeDirectory) else { return }
        guard let id = FilesStorage.getIdFromURL(url: item, baseUrl: baseUrl) else { return }
        
        let name = item.lastPathComponent.precomposedStringWithCanonicalMapping
        
        let fetchRequest = NSFetchRequest<RemoteData>(entityName: "RemoteData")
        fetchRequest.predicate = NSPredicate(format: "id == %@ && storage == %@", id, storageName)
        fetchRequest.fetchLimit = 1
        
        let existingItem = try? context.fetch(fetchRequest).first
        let targetItem = existingItem ?? RemoteData(context: context)
        
        let prevParent = targetItem.parent
        let prevPath = targetItem.path
        
        if existingItem != nil {
            targetItem.baseId = nil
            targetItem.baseStorage = nil
            targetItem.hashstr = nil
            targetItem.subinfo = nil
            targetItem.subid = nil
            targetItem.substart = 0
            targetItem.subend = 0
        }
        
        targetItem.storage = storageName
        targetItem.id = id
        targetItem.name = name
        let comp = name.components(separatedBy: ".")
        if comp.count > 1 && t != .typeDirectory {
            targetItem.ext = comp.last!.lowercased()
        } else {
            targetItem.ext = ""
        }
        targetItem.cdate = attr[.creationDate] as? Date
        targetItem.mdate = attr[.modificationDate] as? Date
        targetItem.folder = (t == .typeDirectory)
        targetItem.size = attr[.size] as? NSNumber as? Int64 ?? 0
        
        targetItem.parent = (parentFileId == nil) ? prevParent : parentFileId
        if parentFileId == "" {
            targetItem.path = "\(storageName):/\(name)"
        } else if let path = (parentPath == nil) ? prevPath : parentPath {
            targetItem.path = "\(path)/\(name)"
        }
    }
    
    override func readFile(fileId: String, start: Int64? = nil, length: Int64? = nil) async -> Data? {
        if let cache = await CloudFactory.shared.cache.getCache(storage: storageName!, id: fileId, offset: start ?? 0, size: length ?? -1) {
            if let data = try? Data(contentsOf: cache) {
                os_log("%{public}@", log: log, type: .debug, "hit cache(File:\(storageName ?? "") \(fileId) \(start ?? -1) \(length ?? -1) \((start ?? 0) + (length ?? 0))")
                return data
            }
        }
        
        os_log("%{public}@", log: log, type: .debug, "readFile(File:\(storageName ?? "") \(fileId) \(start ?? -1) \(length ?? -1) \((start ?? 0) + (length ?? 0))")
        
        do {
            var isStale = false
            let url = try await URL(resolvingBookmarkData: bookmarkData(), bookmarkDataIsStale: &isStale)
            
            if isStale {
                print("url is Stale", url)
                // Handle stale data here.
                let bookmarkData = try url.bookmarkData(options: .suitableForBookmarkFile, includingResourceValuesForKeys: nil, relativeTo: nil)
                
                let _ = await self.setKeyChain(key: "\(self.storageName ?? "")_bookmarkData", value: bookmarkData.base64EncodedString())
            }
            
            // Use the URL here.
            
            // Start accessing a security-scoped resource.
            guard url.startAccessingSecurityScopedResource() else {
                // Handle the failure here.
                return nil
            }
            
            // Make sure you release the security-scoped resource when you are done.
            defer { url.stopAccessingSecurityScopedResource() }
            
            // Use file coordination for reading and writing any of the URL’s content.
            var error: NSError? = nil
            let subpath = await rootSubpath()
            return await withCheckedContinuation { continuation in
                NSFileCoordinator().coordinate(readingItemAt: url, error: &error) { (url) in
                    let effectiveBase = FilesStorage.effectiveRoot(from: url, subpath: subpath)
                    var targetURL = effectiveBase
                    if fileId != "" {
                        targetURL.appendPathComponent(fileId, conformingTo: .data)
                    }
                    
                    // Start accessing a security-scoped resource.
                    guard url.startAccessingSecurityScopedResource() else {
                        // Handle the failure here.
                        continuation.resume(returning: nil)
                        return
                    }
                    
                    // Make sure you release the security-scoped resource when you are done.
                    defer { url.stopAccessingSecurityScopedResource() }
                    
                    var ret: Data?
                    let reqOffset = Int(start ?? 0)
                    do {
                        let hFile = try FileHandle(forReadingFrom: targetURL)
                        defer {
                            do {
                                try hFile.close()
                            }
                            catch {
                                print(error)
                            }
                        }
                        try hFile.seek(toOffset: UInt64(reqOffset))
                        if let size = length {
                            ret = hFile.readData(ofLength: Int(size))
                        }
                        else {
                            ret = hFile.readDataToEndOfFile()
                        }
                    }
                    catch {
                        print(error)
                    }
                    if let d = ret {
                        Task {
                            await CloudFactory.shared.cache.saveCache(storage: self.storageName!, id: fileId, offset: start ?? 0, data: d)
                        }
                    }
                    continuation.resume(returning: ret)
                }
                // the accessor is not called when coordination fails: resume here or the caller waits forever
                if error != nil {
                    continuation.resume(returning: nil)
                }
            }
        }
        catch let error {
            // Handle the error here.
            print(error)
            return nil
        }
    }
    
    public override func getRaw(fileId: String) async -> RemoteItem? {
        return await NetworkRemoteItem(storage: storageName ?? "", id: fileId)
    }
    
    public override func getRaw(path: String) async -> RemoteItem? {
        return await NetworkRemoteItem(path: path)
    }
    
    public override func makeFolder(parentId: String, parentPath: String, newname: String) async -> String? {
        os_log("%{public}@", log: log, type: .debug, "makeFolder(File:\(storageName ?? "") \(parentId) \(newname)")
        do {
            var isStale = false
            let url = try await URL(resolvingBookmarkData: bookmarkData(), bookmarkDataIsStale: &isStale)
            
            if isStale {
                let bookmarkData = try url.bookmarkData(options: .suitableForBookmarkFile, includingResourceValuesForKeys: nil, relativeTo: nil)
                let _ = await self.setKeyChain(key: "\(self.storageName ?? "")_bookmarkData", value: bookmarkData.base64EncodedString())
            }
            
            guard url.startAccessingSecurityScopedResource() else { return nil }
            defer { url.stopAccessingSecurityScopedResource() }
            
            var error: NSError? = nil
            let storage = storageName ?? ""
            let subpath = await rootSubpath()
            return await withCheckedContinuation { continuation in
                NSFileCoordinator().coordinate(writingItemAt: url, error: &error) { (baseUrl) in
                    let effectiveBase = FilesStorage.effectiveRoot(from: baseUrl, subpath: subpath)
                    var targetURL = effectiveBase
                    if parentId != "" {
                        targetURL = targetURL.appendingPathComponent(parentId, isDirectory: true)
                    }
                    targetURL = targetURL.appendingPathComponent(newname, isDirectory: true)
                    
                    do {
                        guard baseUrl.startAccessingSecurityScopedResource() else {
                            continuation.resume(returning: nil)
                            return
                        }
                        defer { baseUrl.stopAccessingSecurityScopedResource() }
                        
                        try FileManager.default.createDirectory(at: targetURL, withIntermediateDirectories: false)
                        let viewContext = CloudFactory.shared.data.backgroundContext
                        Task {
                            await viewContext.perform {
                                FilesStorage.storeItem(item: targetURL, baseUrl: effectiveBase, parentFileId: parentId, parentPath: parentPath, storageName: storage, context: viewContext)
                                try? viewContext.save()
                            }
                            let id = FilesStorage.getIdFromURL(url: targetURL, baseUrl: effectiveBase)
                            continuation.resume(returning: id)
                        }
                    }
                    catch {
                        continuation.resume(returning: nil)
                    }
                }
                // the accessor is not called when coordination fails: resume here or the caller waits forever
                if error != nil {
                    continuation.resume(returning: nil)
                }
            }
        }
        catch let error {
            print(error)
            return nil
        }
    }
    
    override func moveItem(fileId: String, fromParentId: String, toParentId: String) async -> String? {
        do {
            if fromParentId == toParentId { return nil }
            var isStale = false
            let url = try await URL(resolvingBookmarkData: bookmarkData(), bookmarkDataIsStale: &isStale)
            
            if isStale {
                let bookmarkData = try url.bookmarkData(options: .suitableForBookmarkFile, includingResourceValuesForKeys: nil, relativeTo: nil)
                let _ = await self.setKeyChain(key: "\(self.storageName ?? "")_bookmarkData", value: bookmarkData.base64EncodedString())
            }
            
            let effectiveURL = await effectiveRoot(from: url)
            var targetURL = effectiveURL
            var parentPath = ""
            if toParentId != "" {
                targetURL = effectiveURL.appending(path: toParentId)
                parentPath = await getParentPath(parentId: toParentId) ?? ""
            }
            let fromURL = effectiveURL.appending(path: fileId)
            let name = fromURL.lastPathComponent
            
            guard url.startAccessingSecurityScopedResource() else { return nil }
            defer { url.stopAccessingSecurityScopedResource() }
            
            var error: NSError? = nil
            let storage = storageName ?? ""
            let subpath = await rootSubpath()
            return await withCheckedContinuation { continuation in
                NSFileCoordinator().coordinate(writingItemAt: url, error: &error) { (baseUrl) in
                    let effectiveBase = FilesStorage.effectiveRoot(from: baseUrl, subpath: subpath)
                    guard baseUrl.startAccessingSecurityScopedResource() else {
                        continuation.resume(returning: nil)
                        return
                    }
                    defer { baseUrl.stopAccessingSecurityScopedResource() }
                    
                    targetURL = targetURL.appendingPathComponent(name)
                    os_log("%{public}@", log: self.log, type: .debug, "moveItem(File:\(storage) \(fromParentId)->\(toParentId)")
                    
                    do {
                        try FileManager.default.moveItem(at: fromURL, to: targetURL)
                        let viewContext = CloudFactory.shared.data.backgroundContext
                        Task {
                            await viewContext.perform {
                                let fetchRequest2 = NSFetchRequest<RemoteData>(entityName: "RemoteData")
                                fetchRequest2.predicate = NSPredicate(format: "id == %@ && storage == %@", fileId, storage)
                                if let results = try? viewContext.fetch(fetchRequest2) {
                                    for object in results {
                                        RemoteStorageBase.cascadeDelete(item: object, in: viewContext)
                                    }
                                }
                                FilesStorage.storeItem(item: targetURL, baseUrl: effectiveBase, parentFileId: toParentId, parentPath: parentPath, storageName: storage, context: viewContext)
                                try? viewContext.save()
                            }
                            let id = FilesStorage.getIdFromURL(url: targetURL, baseUrl: effectiveBase)
                            await CloudFactory.shared.cache.remove(storage: storage, id: fileId)
                            continuation.resume(returning: id)
                        }
                    }
                    catch {
                        continuation.resume(returning: nil)
                    }
                }
                // the accessor is not called when coordination fails: resume here or the caller waits forever
                if error != nil {
                    continuation.resume(returning: nil)
                }
            }
        }
        catch let error {
            print(error)
            return nil
        }
    }
    
    override func deleteItem(fileId: String) async -> Bool {
        os_log("%{public}@", log: log, type: .debug, "deleteItem(File:\(storageName ?? "") \(fileId)")
        do {
            var isStale = false
            let url = try await URL(resolvingBookmarkData: bookmarkData(), bookmarkDataIsStale: &isStale)
            
            if isStale {
                let bookmarkData = try url.bookmarkData(options: .suitableForBookmarkFile, includingResourceValuesForKeys: nil, relativeTo: nil)
                let _ = await self.setKeyChain(key: "\(self.storageName ?? "")_bookmarkData", value: bookmarkData.base64EncodedString())
            }
            
            guard url.startAccessingSecurityScopedResource() else { return false }
            defer { url.stopAccessingSecurityScopedResource() }
            
            var error: NSError? = nil
            let storage = storageName ?? ""
            let subpath = await rootSubpath()
            return await withCheckedContinuation { continuation in
                NSFileCoordinator().coordinate(writingItemAt: url, error: &error) { (baseUrl) in
                    let effectiveBase = FilesStorage.effectiveRoot(from: baseUrl, subpath: subpath)
                    var targetURL = effectiveBase
                    targetURL.appendPathComponent(fileId, conformingTo: .data)
                    
                    guard baseUrl.startAccessingSecurityScopedResource() else {
                        continuation.resume(returning: false)
                        return
                    }
                    defer { baseUrl.stopAccessingSecurityScopedResource() }
                    
                    do {
                        try FileManager.default.removeItem(at: targetURL)
                        let viewContext = CloudFactory.shared.data.backgroundContext
                        Task {
                            await viewContext.perform {
                                let fetchRequest = NSFetchRequest<RemoteData>(entityName: "RemoteData")
                                fetchRequest.predicate = NSPredicate(format: "id == %@ && storage == %@", fileId, storage)
                                if let results = try? viewContext.fetch(fetchRequest) {
                                    for object in results {
                                        RemoteStorageBase.cascadeDelete(item: object, in: viewContext)
                                    }
                                }
                                try? viewContext.save()
                            }
                            await CloudFactory.shared.cache.remove(storage: storage, id: fileId)
                            continuation.resume(returning: true)
                        }
                    }
                    catch {
                        continuation.resume(returning: false)
                    }
                }
                // the accessor is not called when coordination fails: resume here or the caller waits forever
                if error != nil {
                    continuation.resume(returning: false)
                }
            }
        }
        catch let error {
            print(error)
            return false
        }
    }
    
    override func renameItem(fileId: String, newname: String) async -> String? {
        os_log("%{public}@", log: log, type: .debug, "renameItem(File:\(storageName ?? "") \(fileId)")
        do {
            var isStale = false
            let url = try await URL(resolvingBookmarkData: bookmarkData(), bookmarkDataIsStale: &isStale)
            
            if isStale {
                let bookmarkData = try url.bookmarkData(options: .suitableForBookmarkFile, includingResourceValuesForKeys: nil, relativeTo: nil)
                let _ = await self.setKeyChain(key: "\(self.storageName ?? "")_bookmarkData", value: bookmarkData.base64EncodedString())
            }
            
            guard url.startAccessingSecurityScopedResource() else { return nil }
            defer { url.stopAccessingSecurityScopedResource() }
            
            var error: NSError? = nil
            let storage = storageName ?? ""
            let subpath = await rootSubpath()
            return await withCheckedContinuation { continuation in
                NSFileCoordinator().coordinate(writingItemAt: url, error: &error) { (baseUrl) in
                    let effectiveBase = FilesStorage.effectiveRoot(from: baseUrl, subpath: subpath)
                    let fromURL = effectiveBase.appendingPathComponent(fileId)
                    let newURL = fromURL.deletingLastPathComponent().appendingPathComponent(newname)
                    
                    guard baseUrl.startAccessingSecurityScopedResource() else {
                        continuation.resume(returning: nil)
                        return
                    }
                    defer { baseUrl.stopAccessingSecurityScopedResource() }
                    
                    do {
                        try FileManager.default.moveItem(at: fromURL, to: newURL)
                        let viewContext = CloudFactory.shared.data.backgroundContext
                        Task {
                            var parentPath: String?
                            var parentId: String?
                            await viewContext.perform {
                                let fetchRequest2 = NSFetchRequest<RemoteData>(entityName: "RemoteData")
                                fetchRequest2.predicate = NSPredicate(format: "id == %@ && storage == %@", fileId, storage)
                                if let results = try? viewContext.fetch(fetchRequest2) {
                                    for object in results {
                                        parentPath = object.path
                                        let component = parentPath?.components(separatedBy: "/")
                                        parentPath = component?.dropLast().joined(separator: "/")
                                        parentId = object.parent
                                        RemoteStorageBase.cascadeDelete(item: object, in: viewContext)
                                    }
                                }
                                FilesStorage.storeItem(item: newURL, baseUrl: effectiveBase, parentFileId: parentId, parentPath: parentPath, storageName: storage, context: viewContext)
                                try? viewContext.save()
                            }
                            let id = FilesStorage.getIdFromURL(url: newURL, baseUrl: effectiveBase)
                            await CloudFactory.shared.cache.remove(storage: storage, id: fileId)
                            continuation.resume(returning: id)
                        }
                    }
                    catch {
                        print(error)
                        continuation.resume(returning: nil)
                    }
                }
                // the accessor is not called when coordination fails: resume here or the caller waits forever
                if error != nil {
                    continuation.resume(returning: nil)
                }
            }
        }
        catch let error {
            print(error)
            return nil
        }
    }
    
    override func changeTime(fileId: String, newdate: Date) async -> String? {
        os_log("%{public}@", log: log, type: .debug, "changeTime(File:\(storageName ?? "") \(fileId) \(newdate)")
        do {
            var isStale = false
            let url = try await URL(resolvingBookmarkData: bookmarkData(), bookmarkDataIsStale: &isStale)
            
            if isStale {
                let bookmarkData = try url.bookmarkData(options: .suitableForBookmarkFile, includingResourceValuesForKeys: nil, relativeTo: nil)
                let _ = await self.setKeyChain(key: "\(self.storageName ?? "")_bookmarkData", value: bookmarkData.base64EncodedString())
            }
            
            guard url.startAccessingSecurityScopedResource() else { return nil }
            defer { url.stopAccessingSecurityScopedResource() }
            
            var error: NSError? = nil
            let storage = storageName ?? ""
            let subpath = await rootSubpath()
            return await withCheckedContinuation { continuation in
                NSFileCoordinator().coordinate(writingItemAt: url, error: &error) { (baseUrl) in
                    let effectiveBase = FilesStorage.effectiveRoot(from: baseUrl, subpath: subpath)
                    let targetURL = effectiveBase.appendingPathComponent(fileId)
                    
                    guard baseUrl.startAccessingSecurityScopedResource() else {
                        continuation.resume(returning: nil)
                        return
                    }
                    defer { baseUrl.stopAccessingSecurityScopedResource() }
                    
                    do {
                        try FileManager.default.setAttributes([FileAttributeKey.modificationDate: newdate], ofItemAtPath: targetURL.path(percentEncoded: false))
                        let viewContext = CloudFactory.shared.data.backgroundContext
                        Task {
                            await viewContext.perform {
                                FilesStorage.storeItem(item: targetURL, baseUrl: effectiveBase, storageName: storage, context: viewContext)
                                try? viewContext.save()
                            }
                            let id = FilesStorage.getIdFromURL(url: targetURL, baseUrl: effectiveBase)
                            continuation.resume(returning: id)
                        }
                    }
                    catch {
                        print(error)
                        continuation.resume(returning: nil)
                    }
                }
                // the accessor is not called when coordination fails: resume here or the caller waits forever
                if error != nil {
                    continuation.resume(returning: nil)
                }
            }
        }
        catch let error {
            print(error)
            return nil
        }
    }
    
    override func uploadFile(parentId: String, uploadname: String, target: URL, progress: ((Int64, Int64) async throws -> Void)? = nil) async throws -> String? {
        var parentPath = ""
        if parentId != "" {
            parentPath = await getParentPath(parentId: parentId) ?? ""
        }
        
        os_log("%{public}@", log: log, type: .debug, "uploadFile(File:\(storageName ?? "") \(uploadname)->\(parentId) \(target)")
        
        var isStale = false
        let url = try await URL(resolvingBookmarkData: bookmarkData(), bookmarkDataIsStale: &isStale)
        
        if isStale {
            let bookmarkData = try url.bookmarkData(options: .suitableForBookmarkFile, includingResourceValuesForKeys: nil, relativeTo: nil)
            let _ = await self.setKeyChain(key: "\(self.storageName ?? "")_bookmarkData", value: bookmarkData.base64EncodedString())
        }
        
        guard url.startAccessingSecurityScopedResource() else { return nil }
        defer { url.stopAccessingSecurityScopedResource() }
        
        var error: NSError? = nil
        let storage = storageName ?? ""
        let subpath = await rootSubpath()
        return await withCheckedContinuation { continuation in
            NSFileCoordinator().coordinate(writingItemAt: url, error: &error) { (baseUrl) in
                let effectiveBase = FilesStorage.effectiveRoot(from: baseUrl, subpath: subpath)
                var newURL = effectiveBase
                if parentId != "" {
                    newURL = effectiveBase.appendingPathComponent(parentId)
                }
                newURL = newURL.appendingPathComponent(uploadname)
                
                guard baseUrl.startAccessingSecurityScopedResource() else {
                    continuation.resume(returning: nil)
                    return
                }
                defer { baseUrl.stopAccessingSecurityScopedResource() }
                
                do {
                    let attr = try FileManager.default.attributesOfItem(atPath: target.path(percentEncoded: false))
                    let fileSize = attr[.size] as! UInt64
                    Task {
                        do {
                            try await progress?(0, Int64(fileSize))
                        }
                        catch {
                            print(error)
                            continuation.resume(returning: nil)
                            return
                        }
                    }
                    
                    try FileManager.default.moveItem(at: target, to: newURL)
                    
                    let viewContext = CloudFactory.shared.data.backgroundContext
                    Task {
                        await viewContext.perform {
                            FilesStorage.storeItem(item: newURL, baseUrl: effectiveBase, parentFileId: parentId, parentPath: parentPath, storageName: storage, context: viewContext)
                            try? viewContext.save()
                        }
                        let id = FilesStorage.getIdFromURL(url: newURL, baseUrl: effectiveBase)
                        continuation.resume(returning: id)
                        try? await progress?(Int64(fileSize), Int64(fileSize))
                    }
                }
                catch {
                    print(error)
                    continuation.resume(returning: nil)
                }
            }
            // the accessor is not called when coordination fails: resume here or the caller waits forever
            if error != nil {
                continuation.resume(returning: nil)
            }
        }
    }
}
