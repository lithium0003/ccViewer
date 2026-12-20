//
//  Thumbnail.swift
//  CryptCloudViewer
//
//  Thumbnails of the item list: making, encrypted cache on the disk, and the tile view.
//

import SwiftUI
import CryptoKit
import ImageIO
import PDFKit
internal import UniformTypeIdentifiers

import RemoteCloud
import ffplayer

/// "thumbnailMode" of UserDefaults
nonisolated enum ThumbnailMode: Int {
    /// plain list
    case list = 0
    /// grid, thumbnails of pictures only
    case images = 1
    /// grid, thumbnails of pictures, videos and PDFs
    case imagesAndVideos = 2

    static var current: ThumbnailMode {
        ThumbnailMode(rawValue: UserDefaults.standard.integer(forKey: "thumbnailMode")) ?? .list
    }
}

nonisolated enum ThumbnailKind {
    case image
    case video
    case audio
    case pdf
    case other

    static let videoExt: Set<String> = [
        "mp4", "mkv", "webm", "avi", "mov", "wmv", "flv", "m4v", "3gp", "m2ts", "mts", "mpg", "mpeg", "vob", "asf", "rmvb", "ogv",
    ]
    static let audioExt: Set<String> = [
        "mp3", "m4a", "aac", "flac", "wav", "ogg", "opus", "wma", "alac",
    ]

    static func of(_ item: RemoteDataDTO) -> ThumbnailKind {
        let ext = (item.ext ?? "").lowercased()
        if ext.isEmpty {
            return .other
        }
        if videoExt.contains(ext) {
            return .video
        }
        if audioExt.contains(ext) {
            return .audio
        }
        if ext == "ts" {
            // MPEG-TS or TypeScript: the same rule as opening the file
            return item.size >= 5 * 1024 * 1024 ? .video : .other
        }
        if let uti = UTType(filenameExtension: ext) {
            if uti.conforms(to: .image) {
                return .image
            }
            if uti.conforms(to: .pdf) {
                return .pdf
            }
            if uti.conforms(to: .movie) || uti.conforms(to: .video) {
                return .video
            }
            if uti.conforms(to: .audio) {
                return .audio
            }
        }
        return .other
    }
}

// MARK: - cache

/// Thumbnails on the disk. Each file is sealed with AES-GCM and named by a hash,
/// so neither the pictures nor the file names can be read from the cache folder alone.
/// The key is made at random on the first use and kept in the Keychain of this device.
actor ThumbnailCache {
    static let shared = ThumbnailCache()

    enum Entry {
        case image(Data)
        /// a thumbnail could not be made from this file: do not download it again
        case none
    }

    /// raised when the way of making thumbnails gets better: files recorded as "none" before are tried again
    private static let noneVersion: UInt8 = 2

    private static let maxSize = 300 * 1024 * 1024
    private static let trimmedSize = 200 * 1024 * 1024

    private let dir: URL
    private var key: SymmetricKey?
    /// size of the folder: measured once, then kept up to date by save()
    private var knownSize: Int?

    private init() {
        let base = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
        dir = base.appendingPathComponent("thumbnails", isDirectory: true)
    }

    /// file name of the cache: changes when the file is replaced
    nonisolated static func name(of item: RemoteDataDTO) -> String {
        let src = "\(item.storage ?? "")\n\(item.id ?? "")\n\(item.size)\n\(item.mdate?.timeIntervalSince1970 ?? 0)"
        return SHA256.hash(data: Data(src.utf8)).map { String(format: "%02x", $0) }.joined()
    }

    private func loadKey() -> SymmetricKey? {
        if let key {
            return key
        }
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: "thumbnail",
            kSecAttrAccount as String: "thumbnail.key",
        ]
        var read = query
        read[kSecReturnData as String] = true
        var result: AnyObject?
        let status = SecItemCopyMatching(read as CFDictionary, &result)
        switch status {
        case errSecSuccess:
            if let data = result as? Data, data.count == 32 {
                key = SymmetricKey(data: data)
                return key
            }
            // an item exists but it is not a valid key: it is replaced below
        case errSecItemNotFound:
            // first use, or the Keychain was reset: a new key is made below
            break
        default:
            // the Keychain cannot be read now (device locked after a restart, etc.):
            // the key may still be there, so nothing is deleted or replaced. Try again at the next call
            return nil
        }
        // the old files cannot be opened any more
        try? FileManager.default.removeItem(at: dir)
        knownSize = nil
        let newKey = SymmetricKey(size: .bits256)
        var add = query
        add[kSecValueData as String] = newKey.withUnsafeBytes { Data($0) }
        add[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
        SecItemDelete(query as CFDictionary)
        guard SecItemAdd(add as CFDictionary, nil) == errSecSuccess else {
            // without a stored key nothing is written to the disk
            return nil
        }
        key = newKey
        return key
    }

    func load(_ name: String) -> Entry? {
        guard let key = loadKey() else {
            return nil
        }
        let url = dir.appendingPathComponent(name)
        guard let sealed = try? Data(contentsOf: url) else {
            return nil
        }
        guard let box = try? AES.GCM.SealedBox(combined: sealed),
              let plain = try? AES.GCM.open(box, using: key, authenticating: Data(name.utf8)),
              let tag = plain.first else {
            try? FileManager.default.removeItem(at: url)
            return nil
        }
        if tag == 1 {
            return .image(plain.dropFirst())
        }
        guard plain.count == 2, plain.last == ThumbnailCache.noneVersion else {
            try? FileManager.default.removeItem(at: url)
            return nil
        }
        return Entry.none
    }

    func save(_ name: String, entry: Entry) {
        guard let key = loadKey() else {
            return
        }
        var plain = Data()
        switch entry {
        case .image(let data):
            plain.append(1)
            plain.append(data)
        case .none:
            plain.append(0)
            plain.append(ThumbnailCache.noneVersion)
        }
        // the name is authenticated too: a file cannot be swapped for another one
        guard let sealed = try? AES.GCM.seal(plain, using: key, authenticating: Data(name.utf8)).combined else {
            return
        }
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        try? sealed.write(to: dir.appendingPathComponent(name), options: .atomic)
        trimIfNeeded(added: sealed.count)
    }

    func deleteAll() {
        try? FileManager.default.removeItem(at: dir)
        knownSize = nil
    }

    func size() -> Int {
        files().reduce(0) { $0 + $1.size }
    }

    private func files() -> [(url: URL, size: Int, date: Date)] {
        let keys: [URLResourceKey] = [.fileSizeKey, .contentModificationDateKey]
        guard let urls = try? FileManager.default.contentsOfDirectory(at: dir, includingPropertiesForKeys: keys) else {
            return []
        }
        return urls.map {
            let v = try? $0.resourceValues(forKeys: Set(keys))
            return ($0, v?.fileSize ?? 0, v?.contentModificationDate ?? .distantPast)
        }
    }

    /// drop the oldest files when the folder has grown too large
    private func trimIfNeeded(added: Int) {
        // the size is known and still under the limit: nothing to scan
        if let known = knownSize, known + added <= ThumbnailCache.maxSize {
            knownSize = known + added
            return
        }
        // first call, or the estimate says the folder is too large: measure it for real
        var list = files()
        var total = list.reduce(0) { $0 + $1.size }
        guard total > ThumbnailCache.maxSize else {
            knownSize = total
            return
        }
        list.sort { $0.date < $1.date }
        for f in list {
            if total <= ThumbnailCache.trimmedSize {
                break
            }
            try? FileManager.default.removeItem(at: f.url)
            total -= f.size
        }
        knownSize = total
    }
}

// MARK: - reading a video through ffmpeg

/// Feeds a remote file to ffmpeg (blocking callbacks) for make_thumbnail().
nonisolated final class ThumbnailVideoReader: @unchecked Sendable {
    /// stop when a file needs more than this: a thumbnail is not worth the traffic
    private var readLimit = 0

    private let stream: RemoteStream
    private let size: Int64
    private var position: Int64 = 0
    private var total = 0

    private let lock = NSLock()
    private var cancelled = false
    private var ioFailed = false

    /// the input could not be read (network, cancel): the result says nothing about the file itself
    var isInputFailed: Bool {
        lock.withLock { cancelled || ioFailed }
    }

    init(stream: RemoteStream, size: Int64) {
        self.stream = stream
        self.size = size
    }

    func cancel() {
        lock.withLock { cancelled = true }
        // not close(): see ThumbnailLoader.release(). The read waiting now ends at once
        stream.isLive = false
    }

    private final class Box: @unchecked Sendable {
        var data: Data?
    }

    private func read(_ buf: UnsafeMutablePointer<UInt8>, _ bufSize: Int32) -> Int32 {
        if lock.withLock({ cancelled }) {
            return averror_exit
        }
        if position >= size {
            return averror_eof
        }
        if total >= readLimit {
            return averror_exit
        }
        let box = Box()
        let semaphore = DispatchSemaphore(value: 0)
        let pos = position
        let len = Int(bufSize)
        let stream = stream
        Task.detached(priority: .utility) {
            box.data = try? await stream.read(position: pos, length: len)
            semaphore.signal()
        }
        semaphore.wait()
        guard let data = box.data, !data.isEmpty else {
            lock.withLock { ioFailed = true }
            return averror_exit
        }
        let count = min(data.count, len)
        data.copyBytes(to: buf, count: count)
        position += Int64(count)
        total += count
        return Int32(count)
    }

    private func seek(_ offset: Int64, _ whence: Int32) -> Int64 {
        let target: Int64
        // without AVSEEK_FORCE
        switch whence & ~0x20000 {
        case 0x10000:
            // AVSEEK_SIZE
            return size
        case SEEK_SET:
            target = offset
        case SEEK_CUR:
            target = position + offset
        case SEEK_END:
            target = size + offset
        default:
            return -1
        }
        guard target >= 0, target <= size else {
            return -1
        }
        position = target
        return target
    }

    /// Blocks the calling thread. JPEG of one frame, or nil.
    /// The fast way first; when the file itself is the reason of the failure, once more the careful way
    /// (transport streams of high bit rate need more to be read before the video is found).
    func makeJPEG(maxPixel: Int) -> Data? {
        if let jpeg = makeJPEG(maxPixel: maxPixel, probeSize: 2 * 1024 * 1024, robust: false, readLimit: 24 * 1024 * 1024) {
            return jpeg
        }
        if isInputFailed {
            return nil
        }
        return makeJPEG(maxPixel: maxPixel, probeSize: 20 * 1024 * 1024, robust: true, readLimit: 64 * 1024 * 1024)
    }

    private func makeJPEG(maxPixel: Int, probeSize: Int64, robust: Bool, readLimit: Int) -> Data? {
        position = 0
        total = 0
        self.readLimit = readLimit
        var out: UnsafeMutablePointer<UInt8>?
        var width: Int32 = 0
        var height: Int32 = 0
        var linesize: Int32 = 0
        var rotation: Int32 = 0
        let ret = make_thumbnail(
            Unmanaged.passUnretained(self).toOpaque(),
            { opaque, buf, bufSize in
                guard let opaque, let buf else { return averror_exit }
                return Unmanaged<ThumbnailVideoReader>.fromOpaque(opaque).takeUnretainedValue().read(buf, bufSize)
            },
            { opaque, offset, whence in
                guard let opaque else { return -1 }
                return Unmanaged<ThumbnailVideoReader>.fromOpaque(opaque).takeUnretainedValue().seek(offset, whence)
            },
            0.1,
            Int32(maxPixel),
            probeSize,
            robust ? 1 : 0,
            &out, &width, &height, &linesize, &rotation)
        guard ret == 0, let out else {
            return nil
        }
        defer {
            free_thumbnail(out)
        }
        let pixels = Data(bytes: out, count: Int(linesize) * Int(height))
        guard let provider = CGDataProvider(data: pixels as CFData),
              let cgImage = CGImage(width: Int(width), height: Int(height),
                                    bitsPerComponent: 8, bitsPerPixel: 32, bytesPerRow: Int(linesize),
                                    space: CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB(),
                                    bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.noneSkipLast.rawValue),
                                    provider: provider, decode: nil, shouldInterpolate: true, intent: .defaultIntent) else {
            return nil
        }
        let orientation: UIImage.Orientation
        switch rotation {
        case 90: orientation = .right
        case 180: orientation = .down
        case 270: orientation = .left
        default: orientation = .up
        }
        return UIImage(cgImage: cgImage, scale: 1, orientation: orientation).jpegData(compressionQuality: 0.75)
    }
}

// MARK: - loader

nonisolated final class ThumbnailLoader: @unchecked Sendable {
    static let shared = ThumbnailLoader()

    /// longer side of a thumbnail in pixels
    static let maxPixel = 400
    /// a picture larger than this is not downloaded for a thumbnail
    static let maxImageFileSize: Int64 = 64 * 1024 * 1024
    /// a PDF is downloaded whole too, for its first page only: a lower limit
    static let maxPDFFileSize: Int64 = 20 * 1024 * 1024

    private let memory = NSCache<NSString, UIImage>()

    /// downloads at the same time
    private actor Gate {
        private var running = 0
        private let limit = 2

        func tryEnter() -> Bool {
            if running < limit {
                running += 1
                return true
            }
            return false
        }

        func leave() {
            running -= 1
        }
    }
    private let gate = Gate()

    private enum Outcome {
        case image(Data)
        /// this file has no thumbnail
        case none
        /// could not read now (network, cancel): try again later
        case failed
    }

    private init() {
        memory.countLimit = 600
    }

    /// true when the list should try to load a thumbnail of this item
    static func isTarget(_ item: RemoteDataDTO, mode: ThumbnailMode) -> Bool {
        guard !item.folder, !item.hasSubitems, item.id != nil, item.storage != nil, item.size > 0 else {
            return false
        }
        switch ThumbnailKind.of(item) {
        case .image:
            return mode != .list && item.size <= maxImageFileSize
        case .video:
            return mode == .imagesAndVideos
        case .pdf:
            return mode == .imagesAndVideos && item.size <= maxPDFFileSize
        default:
            return false
        }
    }

    func cached(_ item: RemoteDataDTO) -> UIImage? {
        memory.object(forKey: ThumbnailCache.name(of: item) as NSString)
    }

    func purge() async {
        memory.removeAllObjects()
        await ThumbnailCache.shared.deleteAll()
    }

    @concurrent
    func thumbnail(for item: RemoteDataDTO, mode: ThumbnailMode) async -> UIImage? {
        guard ThumbnailLoader.isTarget(item, mode: mode) else {
            return nil
        }
        let name = ThumbnailCache.name(of: item)
        if let image = memory.object(forKey: name as NSString) {
            return image
        }
        switch await ThumbnailCache.shared.load(name) {
        case .image(let data):
            if let image = UIImage(data: data) {
                memory.setObject(image, forKey: name as NSString)
                return image
            }
        case .some(.none):
            return nil
        case nil:
            break
        }

        // wait for a free slot; a tile scrolled away cancels its task and leaves the line
        while await !gate.tryEnter() {
            do {
                try await Task.sleep(for: .milliseconds(100))
            }
            catch {
                return nil
            }
        }
        var outcome = Outcome.failed
        // a read that failed for the moment (line busy etc.) is tried again while the tile is still shown
        for attempt in 0..<3 {
            if attempt > 0 {
                try? await Task.sleep(for: .seconds(attempt))
            }
            if Task.isCancelled {
                break
            }
            switch ThumbnailKind.of(item) {
            case .image:
                outcome = await makeFromImage(item)
            case .pdf:
                outcome = await makeFromPDF(item)
            default:
                outcome = await makeFromVideo(item)
            }
            if case .failed = outcome {
                continue
            }
            break
        }
        await gate.leave()

        switch outcome {
        case .image(let data):
            await ThumbnailCache.shared.save(name, entry: .image(data))
            guard let image = UIImage(data: data) else {
                return nil
            }
            memory.setObject(image, forKey: name as NSString)
            return image
        case .none:
            await ThumbnailCache.shared.save(name, entry: .none)
            return nil
        case .failed:
            return nil
        }
    }

    /// Ends a stream opened for a thumbnail.
    /// close() cancels every request of the storage for a moment, which breaks the thumbnail read
    /// next to this one (and anything else running on that storage): only stop this stream.
    private func release(_ stream: RemoteStream) async {
        await stream.release()
    }

    private func makeFromImage(_ item: RemoteDataDTO) async -> Outcome {
        guard let remote = await item.getItem() else {
            return .failed
        }
        let stream = await remote.open()
        let data = try? await stream.read()
        await release(stream)
        guard !Task.isCancelled, let data, !data.isEmpty else {
            return .failed
        }
        let options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: ThumbnailLoader.maxPixel,
            kCGImageSourceShouldCacheImmediately: true,
        ]
        guard let source = CGImageSourceCreateWithData(data as CFData, nil),
              let cgImage = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary) else {
            return .none
        }
        return .image(jpegOnWhite(UIImage(cgImage: cgImage)))
    }

    /// on white: JPEG has no transparency
    private func jpegOnWhite(_ image: UIImage) -> Data {
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        format.opaque = true
        let size = CGSize(width: image.size.width * image.scale, height: image.size.height * image.scale)
        return UIGraphicsImageRenderer(size: size, format: format).jpegData(withCompressionQuality: 0.75) { context in
            UIColor.white.setFill()
            context.fill(CGRect(origin: .zero, size: size))
            image.draw(in: CGRect(origin: .zero, size: size))
        }
    }

    /// the first page of a PDF
    private func makeFromPDF(_ item: RemoteDataDTO) async -> Outcome {
        guard let remote = await item.getItem() else {
            return .failed
        }
        let stream = await remote.open()
        let data = try? await stream.read()
        await release(stream)
        guard !Task.isCancelled, let data, !data.isEmpty else {
            return .failed
        }
        // a PDF with a password stays without a thumbnail
        guard let document = PDFDocument(data: data), !document.isLocked, let page = document.page(at: 0) else {
            return .none
        }
        let bounds = page.bounds(for: .cropBox)
        guard bounds.width > 0, bounds.height > 0 else {
            return .none
        }
        let side = CGFloat(ThumbnailLoader.maxPixel)
        let image = page.thumbnail(of: CGSize(width: side, height: side), for: .cropBox)
        guard image.size.width > 0, image.size.height > 0 else {
            return .none
        }
        return .image(jpegOnWhite(image))
    }

    private func makeFromVideo(_ item: RemoteDataDTO) async -> Outcome {
        guard let remote = await item.getItem() else {
            return .failed
        }
        let stream = await remote.open()
        // only the parts ffmpeg asks for: no read ahead as in playing
        (stream as? SlotStream)?.readAhead = 0
        let reader = ThumbnailVideoReader(stream: stream, size: remote.size)
        let jpeg: Data? = await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                DispatchQueue.global(qos: .utility).async {
                    continuation.resume(returning: reader.makeJPEG(maxPixel: ThumbnailLoader.maxPixel))
                }
            }
        } onCancel: {
            reader.cancel()
        }
        await release(stream)
        if let jpeg {
            return .image(jpeg)
        }
        return reader.isInputFailed || Task.isCancelled ? .failed : .none
    }
}

// MARK: - view

/// One cell of the grid: a square picture (or an icon) and the name below.
struct ThumbnailTile: View {
    let item: RemoteDataDTO
    let mode: ThumbnailMode
    /// play position (0...1) when the item has a mark
    let mark: Double?

    @State private var image: UIImage?
    @State private var loading = false

    private var iconName: String {
        if item.folder {
            return "folder.fill"
        }
        if item.hasSubitems {
            return "square.stack.3d.up.fill"
        }
        switch ThumbnailKind.of(item) {
        case .image: return "photo"
        case .video: return "film"
        case .audio: return "music.note"
        case .pdf: return "doc.richtext"
        case .other: return "doc"
        }
    }

    private var background: Color {
        if item.folder {
            return Color("FolderColor")
        }
        if item.hasSubitems {
            return Color("CueColor")
        }
        return Color(uiColor: .secondarySystemBackground)
    }

    var body: some View {
        VStack(spacing: 4) {
            Color.clear
                .aspectRatio(1, contentMode: .fit)
                .overlay {
                    if let image {
                        Image(uiImage: image)
                            .resizable()
                            .scaledToFill()
                    }
                    else {
                        ZStack {
                            background
                            Image(systemName: iconName)
                                .font(.largeTitle)
                                .foregroundStyle(.secondary)
                            if loading {
                                ProgressView()
                                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .bottomTrailing)
                                    .padding(6)
                            }
                        }
                    }
                }
                .overlay(alignment: .bottomLeading) {
                    if let mark, mark.isFinite, mark >= 0 {
                        GeometryReader { geometry in
                            VStack(spacing: 0) {
                                Spacer(minLength: 0)
                                ZStack(alignment: .leading) {
                                    Color.black.opacity(0.35)
                                    Color.blue
                                        .frame(width: geometry.size.width * min(mark, 1))
                                }
                                .frame(height: 5)
                            }
                        }
                    }
                }
                .clipShape(RoundedRectangle(cornerRadius: 8))
            Text(verbatim: item.name ?? "")
                .font(.caption)
                .lineLimit(2, reservesSpace: true)
                .multilineTextAlignment(.center)
                .frame(maxWidth: .infinity)
        }
        .contentShape(Rectangle())
        .task(id: item) {
            guard ThumbnailLoader.isTarget(item, mode: mode) else {
                image = nil
                return
            }
            if let cached = ThumbnailLoader.shared.cached(item) {
                image = cached
                return
            }
            image = nil
            loading = true
            let loaded = await ThumbnailLoader.shared.thumbnail(for: item, mode: mode)
            loading = false
            if !Task.isCancelled {
                image = loaded
            }
        }
    }
}
