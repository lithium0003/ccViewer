//
//  ProcessArchive.swift
//  RemoteCloud
//
//  Created by rei9 on 2025/11/15.
//  Copyright © 2025 lithium03. All rights reserved.
//

import Foundation
internal import UniformTypeIdentifiers
import CoreData

class ArchiveBridge: @unchecked Sendable {
    let item: RemoteItem
    var stream: RemoteStream?
    var offset: Int64 = 0
    var buffer: Data?
    var sendBuffer: UnsafeMutableRawBufferPointer?

    nonisolated var selfref: UnsafeMutableRawPointer! {
        Unmanaged<ArchiveBridge>.passUnretained(self).toOpaque()
    }
    
    init(item: RemoteItem) {
        self.item = item
    }
    
    deinit {
        self.stream?.isLive = false
        if self.sendBuffer != nil {
            self.sendBuffer?.deallocate()
            self.sendBuffer = nil
        }
    }
    
    func setStream(_ stream: RemoteStream) async {
        self.stream = stream
        self.offset = 0
    }
    
    func setBuffer(_ buffer: Data?) {
        self.buffer = buffer
    }
    
    let archive_open_callback: @convention(c) (OpaquePointer?, UnsafeMutableRawPointer?) -> Int32 = {
        (archive, ref) in
        if let ref_unwrapped = ref {
            let myself = Unmanaged<ArchiveBridge>.fromOpaque(ref_unwrapped).takeUnretainedValue()
            let semaphore = DispatchSemaphore(value: 0)
            Task.detached(priority: .userInitiated) {
                defer {
                    semaphore.signal()
                }
                await myself.setStream(myself.item.open())
            }
            if semaphore.wait(timeout: .now()+10) == .timedOut {
                return ARCHIVE_FATAL
            }
            return ARCHIVE_OK
        }
        return ARCHIVE_FATAL
    }
    
    let archive_read_callback: @convention(c) (OpaquePointer?, UnsafeMutableRawPointer?, UnsafeMutablePointer<UnsafeRawPointer?>?) -> la_ssize_t = {
        (archive, ref, buffer) in
        if let ref_unwrapped = ref {
            let myself = Unmanaged<ArchiveBridge>.fromOpaque(ref_unwrapped).takeUnretainedValue()
            if let stream = myself.stream {
                let semaphore = DispatchSemaphore(value: 0)
                Task.detached(priority: .userInitiated) {
                    defer {
                        semaphore.signal()
                    }
                    await myself.setBuffer(try? stream.read(position: myself.offset, length: 1*1024*1024))
                }
                if semaphore.wait(timeout: .now() + 30) == .timedOut {
                    return -1
                }
                if let buf = myself.buffer {
                    if myself.sendBuffer != nil {
                        myself.sendBuffer?.deallocate()
                        myself.sendBuffer = nil
                    }
                    if buf.isEmpty {
                        buffer?.pointee = nil
                        return 0
                    }
                    myself.offset += Int64(buf.count)
                    let rawBuf = UnsafeMutableRawBufferPointer.allocate(byteCount: buf.count, alignment: 32)
                    buf.copyBytes(to: rawBuf)
                    myself.sendBuffer = rawBuf
                    buffer?.pointee = UnsafeRawPointer(rawBuf.baseAddress)
                    return la_ssize_t(buf.count)
                }
            }
        }
        return -1
    }
    
    let archive_skip_callback: @convention(c) (OpaquePointer?, UnsafeMutableRawPointer?, la_int64_t) -> la_int64_t = {
        (archive, ref, request) in
        if let ref_unwrapped = ref {
            let myself = Unmanaged<ArchiveBridge>.fromOpaque(ref_unwrapped).takeUnretainedValue()
            let newoffset = min(myself.item.size, myself.offset + request)
            let skipcount = newoffset - myself.offset
            myself.offset = newoffset
            return skipcount
        }
        return 0
    }

    let archive_seek_callback: @convention(c) (OpaquePointer?, UnsafeMutableRawPointer?, la_int64_t, Int32) -> la_int64_t = {
        (archive, ref, offset, whence) in
        if let ref_unwrapped = ref {
            let myself = Unmanaged<ArchiveBridge>.fromOpaque(ref_unwrapped).takeUnretainedValue()
            switch (whence) {
            case SEEK_CUR:
                let newoffset = min(myself.item.size, max(0, myself.offset + offset))
                myself.offset = newoffset
                return newoffset
            case SEEK_SET:
                let newoffset = min(myself.item.size, max(0, offset))
                myself.offset = newoffset
                return newoffset
            case SEEK_END:
                let newoffset = min(myself.item.size, max(0, myself.item.size + offset))
                myself.offset = newoffset
                return newoffset
            default:
                return la_int64_t(ARCHIVE_FATAL)
            }
        }
        return la_int64_t(ARCHIVE_FATAL)
    }

    let archive_close_callback: @convention(c) (OpaquePointer?, UnsafeMutableRawPointer?) -> Int32 = {
        (archive, ref) in
        if let ref_unwrapped = ref {
            let myself = Unmanaged<ArchiveBridge>.fromOpaque(ref_unwrapped).takeUnretainedValue()
            myself.stream?.isLive = false
            myself.stream = nil
            myself.buffer = nil
            if myself.sendBuffer != nil {
                myself.sendBuffer?.deallocate()
                myself.sendBuffer = nil
            }
            return ARCHIVE_OK
        }
        return ARCHIVE_FATAL
    }
}

final class CancellationFlag: @unchecked Sendable {
    private let lock = NSLock()
    private var _isCancelled = false
    
    var isCancelled: Bool {
        get {
            lock.lock()
            defer { lock.unlock() }
            return _isCancelled
        }
        set {
            lock.lock()
            _isCancelled = newValue
            lock.unlock()
        }
    }
}

func processArchive(item: RemoteItem) async -> [String: (size: Int64, mdate: Date, cdata: Date)] {
    let bridge = ArchiveBridge(item: item)
    let flag = CancellationFlag()
    return await withTaskCancellationHandler {
        return await withCheckedContinuation { continuation in
            DispatchQueue.global(qos: .userInitiated).async {
                withExtendedLifetime(bridge) {
                    var filelist: [String: (size: Int64, mdate: Date, cdata: Date)] = [:]
                    guard let a = archive_read_new() else {
                        continuation.resume(returning: filelist)
                        return
                    }
                    defer {
                        if let s = archive_error_string(a) {
                            print(String(cString: s))
                        }
                        archive_read_free(a)
                    }
                    archive_read_support_format_all(a)
                    archive_read_support_filter_all(a)
                    archive_read_set_callback_data(a, bridge.selfref)
                    archive_read_set_open_callback(a, bridge.archive_open_callback)
                    archive_read_set_read_callback(a, bridge.archive_read_callback)
                    archive_read_set_skip_callback(a, bridge.archive_skip_callback)
                    archive_read_set_seek_callback(a, bridge.archive_seek_callback)
                    archive_read_set_close_callback(a, bridge.archive_close_callback)
                    if archive_read_open1(a) == ARCHIVE_OK {
                        var entry: OpaquePointer?
                        while (ARCHIVE_WARN...ARCHIVE_OK ~= archive_read_next_header(a, &entry)) {
                            if flag.isCancelled {
                                continuation.resume(returning: filelist)
                                return
                            }
                            guard let name = archive_entry_pathname(entry) else {
                                continue
                            }
                            var pathname = ""
                            if let utf8name = String(cString: name, encoding: .utf8) {
                                pathname = utf8name
                            }
                            else if let sjisname = String(cString: name, encoding: .shiftJIS) {
                                pathname = sjisname
                            }
                            else if let eucname = String(cString: name, encoding: .japaneseEUC) {
                                pathname = eucname
                            }
                            if archive_entry_filetype(entry) & S_IFDIR > 0 {
                                let mdate_t = Double(archive_entry_mtime(entry)) + Double(archive_entry_mtime_nsec(entry)) / 1_000_000_000.0
                                let cdate_t = Double(archive_entry_birthtime(entry)) + Double(archive_entry_birthtime_nsec(entry)) / 1_000_000_000.0
                                filelist[pathname] = (0, Date(timeIntervalSince1970: mdate_t), Date(timeIntervalSince1970: cdate_t))
                            }
                            else if archive_entry_filetype(entry) & S_IFREG > 0 {
                                let size = archive_entry_size(entry)
                                let mdate_t = Double(archive_entry_mtime(entry)) + Double(archive_entry_mtime_nsec(entry)) / 1_000_000_000.0
                                let cdate_t = Double(archive_entry_birthtime(entry)) + Double(archive_entry_birthtime_nsec(entry)) / 1_000_000_000.0
                                filelist[pathname] = (size, Date(timeIntervalSince1970: mdate_t), Date(timeIntervalSince1970: cdate_t))
                            }
                        }
                    }
                    for key in filelist.keys {
                        let comp = key.components(separatedBy: "/").filter({ !$0.isEmpty })
                        if comp.count > 1 {
                            for i in 1..<comp.count {
                                let parentDir = comp.dropLast(i).joined(separator: "/") + "/"
                                if filelist[parentDir] == nil {
                                    filelist[parentDir] = (0, Date(timeIntervalSince1970: 0), Date(timeIntervalSince1970: 0))
                                }
                            }
                        }
                    }
                    continuation.resume(returning: filelist)
                }
            }
        }
    } onCancel: {
        flag.isCancelled = true
    }
}

func getDataFromArchive(item: RemoteItem, file: String) async -> Data? {
    let bridge = ArchiveBridge(item: item)
    let flag = CancellationFlag()
    return await withTaskCancellationHandler {
        return await withCheckedContinuation { continuation in
            DispatchQueue.global(qos: .userInitiated).async {
                withExtendedLifetime(bridge) {
                    guard let a = archive_read_new() else {
                        continuation.resume(returning: nil)
                        return
                    }
                    defer {
                        archive_read_free(a)
                    }
                    archive_read_support_format_all(a)
                    archive_read_support_filter_all(a)
                    archive_read_set_callback_data(a, bridge.selfref)
                    archive_read_set_open_callback(a, bridge.archive_open_callback)
                    archive_read_set_read_callback(a, bridge.archive_read_callback)
                    archive_read_set_skip_callback(a, bridge.archive_skip_callback)
                    archive_read_set_seek_callback(a, bridge.archive_seek_callback)
                    archive_read_set_close_callback(a, bridge.archive_close_callback)
                    if archive_read_open1(a) == ARCHIVE_OK {
                        var entry: OpaquePointer?
                        while (ARCHIVE_WARN...ARCHIVE_OK ~= archive_read_next_header(a, &entry)) {
                            if flag.isCancelled {
                                continuation.resume(returning: nil)
                                return
                            }
                            guard let name = archive_entry_pathname(entry) else {
                                continue
                            }
                            var pathname = ""
                            if let utf8name = String(cString: name, encoding: .utf8) {
                                pathname = utf8name
                            }
                            else if let sjisname = String(cString: name, encoding: .shiftJIS) {
                                pathname = sjisname
                            }
                            else if let eucname = String(cString: name, encoding: .japaneseEUC) {
                                pathname = eucname
                            }
                            if file == pathname {
                                var data = Data()
                                var buf = [UInt8](repeating: 0, count: 16384)
                                while true {
                                    if flag.isCancelled {
                                        continuation.resume(returning: nil)
                                        return
                                    }
                                    let readLength = archive_read_data(a, &buf, buf.count)
                                    if readLength == 0 {
                                        break
                                    }
                                    if readLength < 0 {
                                        continuation.resume(returning: nil)
                                        return
                                    }
                                    data.append(&buf, count: readLength)
                                }
                                continuation.resume(returning: data)
                                return
                            }
                        }
                    }
                    continuation.resume(returning: nil)
                }
            }
        }
    } onCancel: {
        flag.isCancelled = true
    }
}

public class ArchiveRemoteItem: RemoteSubItem {
    let baseItem: RemoteItem
    let filepath: String

    override init?(storage: String, id: String) async {
        let section = id.components(separatedBy: "\t")
        guard section.count > 1, let path = section.last else {
            return nil
        }
        filepath = path
        guard let item = await CloudFactory.shared.data.getData(storage: storage, fileId: section.dropLast().joined(separator: "\t"))?.getItem() else {
            return nil
        }
        baseItem = item
        await super.init(storage: storage, id: id)
    }

    class func Create(from item: RemoteItem) async -> RemoteItem? {
        let itemid = item.id
        let storage = item.storage
        let mDate = item.mDate
        let path = item.path
        let context = CloudFactory.shared.data.backgroundContext
        
        guard await CloudFactory.shared.data.listData(storage: storage, parentID: itemid).isEmpty else {
            return item
        }
        
        let content = await processArchive(item: item)
        
        await context.perform {
            for (subItem, subInfo) in content {
                let id = "\(itemid)\t\(subItem)"
                let comp = subItem.components(separatedBy: "/").filter({ !$0.isEmpty })
                let name = comp.last ?? ""
                let parent: String
                if comp.count > 1 {
                    parent = "\(itemid)\t\(comp.dropLast().joined(separator: "/"))/"
                } else {
                    parent = itemid
                }
                
                let newitem = RemoteData(context: context)
                newitem.storage = storage
                newitem.id = id
                newitem.name = name
                newitem.ext = name.components(separatedBy: ".").last ?? ""
                newitem.cdate = subInfo.cdata
                newitem.mdate = subInfo.mdate
                newitem.folder = subItem.hasSuffix("/")
                newitem.size = subInfo.size
                newitem.parent = parent
                newitem.parentDate = mDate
                newitem.path = path + "/\(subItem)"
                newitem.subid = "CAB" + itemid
                
                newitem.baseStorage = storage
                newitem.baseId = itemid
            }
            try? context.save()
        }
        
        return item
    }
    
    public override func open() async -> RemoteStream {
        return await ArchiveStream(remote: self)
    }
    
    override public func mkdir(newname: String) async -> String? {
        return nil
    }
    
    override public func delete() async -> Bool{
        return false
    }
    
    override public func rename(newname: String) async -> String? {
        return nil
    }
    
    override public func changetime(newdate: Date) async -> String?{
        return nil
    }
    
    override public func move(toParentId: String) async -> String? {
        return nil
    }
    
    override public func read(start: Int64?, length: Int64?) async throws -> Data? {
        return nil
    }
}

public class ArchiveStream: SlotStream {
    let remote: ArchiveRemoteItem
    var itemData: Data?
    
    init(remote: ArchiveRemoteItem) async {
        self.remote = remote
        await super.init(size: remote.size)
    }
    
    override func fillHeader() async {
        itemData = await getDataFromArchive(item: remote.baseItem, file: remote.filepath)
        if itemData == nil {
            await setError()
        }
        await super.fillHeader()
    }
    
    override func firstFill() async {
    }
    
    override func subFillBuffer(pos: ClosedRange<Int64>) async {
    }

    override public func read(position : Int64 = 0, length: Int = -1, onProgress: ((Int) async throws ->Void)? = nil) async throws -> Data? {
        if error {
            return nil
        }
        guard await initialized.wait(timeout: .seconds(30)) == .success else {
            return nil
        }
        guard let itemData = itemData else {
            return nil
        }
        if position >= itemData.count {
            return Data()
        }
        let length = length < 0 ? itemData.count - Int(position) : length
        let uppper = min(itemData.count, Int(position) + length)
        return itemData[Data.Index(position)..<uppper]
    }
}
