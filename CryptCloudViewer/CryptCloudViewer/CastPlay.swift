//
//  CastPlay.swift
//  CryptCloudViewer
//
//  Created by rei9 on 2025/11/10.
//

import Foundation
import RemoteCloud
import ffconverter
import GoogleCast
import SwiftUI
internal import UniformTypeIdentifiers

class CastConverter: NSObject, GCKRemoteMediaClientListener {
    static let shared = CastConverter()
    private override init() {
        super.init()
    }

    actor Items {
        var loop: Bool {
            UserDefaults.standard.bool(forKey: "loop")
        }
        var shuffle: Bool {
            UserDefaults.standard.bool(forKey: "shuffle")
        }

        var orgItems: [(String, String)] = []
        var itemMap: [Int: RemoteItem] = [:]
        var durations: [String: (Double, String, String, String)] = [:]
        // index of orgItems to be played next
        var currentIdx = 0
        // true while the next item is being converted / loaded on the receiver
        var loading = false
        // the content URL that was loaded last on the receiver
        var playingURL: URL?
        var currentItemID: Int = -1 {
            didSet {
                print("currentItemID change", currentItemID, oldValue)
                if currentItemID == oldValue || currentItemID < 0 {
                    return
                }
                // the receiver moved to a new item: release the other conversions
                for (i, item) in itemMap where i != currentItemID {
                    itemMap[i] = nil
                    Task {
                        print("Convert done", i, item.path)
                        await Converter.Done(targetPath: item.path)
                        await item.cancel()
                    }
                }
            }
        }
        
        func setCurrentItemID(_ id: Int) {
            print("setCurrentItemID", id)
            currentItemID = id
        }

        func playDone(url: URL, sec: Double) async {
            let randID = url.deletingLastPathComponent().lastPathComponent
            let duration: Double
            let storage: String
            let id: String
            let parent: String
            if let (duration1, storage1, id1, parent1) = durations[randID] {
                duration = duration1
                storage = storage1
                id = id1
                parent = parent1
            }
            else if let item = await Converter.baseItem(randID: randID) {
                let duration1 = await Converter.duration(randID: randID)
                duration = duration1
                storage = item.storage
                id = item.id
                parent = item.parent
                if duration > 0 {
                    durations[randID] = (duration, storage, id, parent)
                }
            }
            else {
                return
            }
            if duration > 0, await !CastConverter.shared.playlist {
                await CloudFactory.shared.mark.setMark(storage: storage, targetID: id, parentID: parent, position: sec / duration)
            }
        }
        
        func finish() async {
            for item in itemMap.values {
                await Converter.Done(targetPath: item.path)
            }
            itemMap.removeAll()
        }
        
        var itemCount: Int {
            orgItems.count
        }

        var waitItemCount: Int {
            if orgItems.isEmpty {
                0
            }
            else if loop {
                Int.max
            }
            else {
                max(0, orgItems.count - currentIdx)
            }
        }
        
        // same order as the FFmpeg player: start from the tapped item,
        // shuffle when (re)starting from the top of the list
        func nextItem() async -> (Int, RemoteItem)? {
            var tries = 0
            while tries < orgItems.count {
                if currentIdx >= orgItems.count {
                    if loop {
                        currentIdx = 0
                    }
                    else {
                        return nil
                    }
                }
                if currentIdx == 0, shuffle {
                    orgItems.shuffle()
                }
                let cur = currentIdx
                currentIdx += 1
                tries += 1
                let (storage, fileid) = orgItems[cur]
                if let remoteItem = await CloudFactory.shared.data.getData(storage: storage, fileId: fileid)?.getItem() {
                    // the same index comes again (looping a single item, etc.):
                    // the didSet of currentItemID does not release it, so release the old one here,
                    // before the new conversion starts (cancel() stops the storage work in the background)
                    if let old = itemMap[cur] {
                        itemMap[cur] = nil
                        await Converter.Done(targetPath: old.path)
                        await old.cancel()
                    }
                    itemMap[cur] = remoteItem
                    return (cur, remoteItem)
                }
            }
            return nil
        }
        
        func setItems(_ items: [(String, String)], initIdx: Int = 0) async {
            await finish()
            orgItems = items
            currentIdx = min(max(initIdx, 0), items.count)
            currentItemID = -1
            loading = false
            playingURL = nil
        }

        func setLoading(_ value: Bool) {
            loading = value
        }

        func setPlayingURL(_ url: URL?) {
            playingURL = url
        }

        // Called on each media status update.
        // Returns true when the item we loaded has ended and the next one should be played.
        func handleStatus(url: URL?, state: GCKMediaPlayerState, reason: GCKMediaPlayerIdleReason) -> Bool {
            guard let playingURL else {
                return false
            }
            if let url, url != playingURL {
                // status of an older item
                return false
            }
            switch state {
            case .playing, .paused, .buffering, .loading:
                if url == playingURL {
                    // the receiver has started our item
                    loading = false
                }
                return false
            case .idle:
                if reason == .error || (reason == .finished && !loading) {
                    self.playingURL = nil
                    loading = false
                    return true
                }
                return false
            default:
                return false
            }
        }
    }
    var prop = Items()

    var timer: Timer?
    var playlist = false
    
    func remoteMediaClient(_ client: GCKRemoteMediaClient, didUpdate mediaMetadata: GCKMediaMetadata?) {
        if let mediaMetadata, mediaMetadata.containsKey(kGCKMetadataKeyQueueItemID) {
            let itemID = mediaMetadata.integer(forKey: kGCKMetadataKeyQueueItemID)
            print("itemID", itemID)
            Task {
                await prop.setCurrentItemID(itemID)
            }
        }
    }
    
    func remoteMediaClient(_ client: GCKRemoteMediaClient, didUpdate mediaStatus: GCKMediaStatus?) {
        guard let mediaStatus else {
            return
        }
        let url = mediaStatus.mediaInformation?.contentURL
        let state = mediaStatus.playerState
        let reason = mediaStatus.idleReason
        let sec = mediaStatus.streamPosition
        Task {
            if let url, sec > 0 {
                await prop.playDone(url: url, sec: sec)
            }
            if await prop.handleStatus(url: url, state: state, reason: reason) {
                if await prop.waitItemCount > 0 {
                    await playNext()
                }
            }
            let hasNext = await prop.waitItemCount > 0
            let loading = await prop.loading
            let enabled = hasNext && !loading
            await MainActor.run {
                myButton.isEnabled = enabled
                if !loading {
                    showLoadingIndicator(false)
                }
            }
        }
    }
    
    @objc
    func didTapMyButton() {
        let castContext = GCKCastContext.sharedInstance()
        if castContext.castState == .connected || castContext.castState == .connecting {
            myButton.isEnabled = false
            Task {
                if await prop.waitItemCount > 0, await !prop.loading {
                    if let client = castContext.sessionManager.currentCastSession?.remoteMediaClient {
                        // mark as loading first, so that status changes of the current item do not advance again
                        await prop.setLoading(true)
                        // forget the current URL, so that its paused status does not end the loading state
                        await prop.setPlayingURL(nil)
                        await MainActor.run {
                            showLoadingIndicator(true)
                        }
                        // pause (not stop) the current item, so that the expanded controller stays open
                        // until the next item replaces it by loadMedia
                        client.pause()
                        await playNext()
                    }
                }
            }
        }
    }
    
    lazy var myButton = {
        let myButton = UIButton()
        let symbolConfiguration = UIImage.SymbolConfiguration(pointSize: 24.0, weight: .regular, scale: .default)
        myButton.setImage(UIImage(systemName: "forward.end.fill", withConfiguration: symbolConfiguration), for: .normal)
        myButton.addTarget(self, action: #selector(didTapMyButton), for: .touchUpInside)
        return myButton
    }()
    
    @MainActor
    func addNextButton() async {
        let castContext = GCKCastContext.sharedInstance()
        let expandedController = castContext.defaultExpandedMediaControlsViewController
        expandedController.setButtonType(.custom, at: 3)
        expandedController.setCustomButton(myButton, at: 3)
    }
    
    // overlay window above everything (the expanded controller and the parent screens),
    // so the spinner stays visible even when the expanded controller closes by itself
    var loadingWindow: UIWindow?

    // spinner while the next item is converted
    @MainActor
    func showLoadingIndicator(_ show: Bool) {
        if show {
            if loadingWindow == nil {
                let scenes = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
                guard let scene = scenes.first(where: { $0.activationState == .foregroundActive }) ?? scenes.first else {
                    return
                }
                let window = UIWindow(windowScene: scene)
                window.windowLevel = .alert + 1
                window.backgroundColor = .clear
                // let touches pass through to the controller / screens below
                window.isUserInteractionEnabled = false
                let root = UIHostingController(rootView: CastLoadingView())
                root.view.backgroundColor = .clear
                root.view.isUserInteractionEnabled = false
                window.rootViewController = root
                loadingWindow = window
            }
            loadingWindow?.isHidden = false
        }
        else {
            loadingWindow?.isHidden = true
            loadingWindow = nil
        }
    }

    @MainActor
    func showController() async {
        let castContext = GCKCastContext.sharedInstance()
        castContext.presentDefaultExpandedMediaControls()
    }
    
    @concurrent
    func playNext(failCount: Int = 0) async {
        await addNextButton()
        Task { @MainActor [weak self] in
            if self?.timer == nil {
                self?.timer = Timer.scheduledTimer(withTimeInterval: 10, repeats: true) { [weak self] _ in
                    let castContext = GCKCastContext.sharedInstance()
                    if castContext.castState == .connected || castContext.castState == .connecting {
                        return
                    }
                    Task {
                        await self?.prop.finish()
                    }
                    // the session ended: do not leave the overlay spinner on screen
                    MainActor.assumeIsolated {
                        self?.showLoadingIndicator(false)
                    }
                    self?.timer?.invalidate()
                    self?.timer = nil
                }
            }
        }
        await prop.setLoading(true)
        await prop.setPlayingURL(nil)
        await MainActor.run {
            showLoadingIndicator(true)
        }
        guard let (index, item) = await prop.nextItem() else {
            await prop.setLoading(false)
            await MainActor.run {
                showLoadingIndicator(false)
            }
            return
        }
        let info = ConvertIteminfo(item: item)
        let skip = UserDefaults.standard.integer(forKey: "playStartSkipSec")
        let stop = UserDefaults.standard.integer(forKey: "playStopAfterSec")
        if skip > 0 {
            info.startpos = Double(skip)
        }
        if stop > 0 {
            info.playduration = Double(stop)
        }
        var sound_only = false
        if let session = GCKCastContext.sharedInstance().sessionManager.currentCastSession {
            let supportsVideo = session.device.hasCapabilities(.videoOut)
            sound_only = !supportsVideo
        }
        if let url = await Converter.Play(item: info, sound_only: sound_only) {
            let randID = url.deletingLastPathComponent().lastPathComponent
            if await Converter.start_encode(randID: randID) {
                var sleepCount = 0
                while Converter.IsCasting(), await !Converter.fileReady(randID: randID), await Converter.runState(randID: randID) {
                    try? await Task.sleep(for: .milliseconds(100))
                    sleepCount += 1
                    print("sleep \(sleepCount)")
                }
            }
            if await !Converter.runState(randID: randID) {
                print("Convert failed.")
                await prop.setLoading(false)
                await MainActor.run {
                    showLoadingIndicator(false)
                }
                // skip to the next item, but give up after trying the whole list
                if await prop.waitItemCount > 0, await failCount + 1 < prop.itemCount {
                    await playNext(failCount: failCount + 1)
                }
                return
            }

            let metadata = GCKMediaMetadata()
            metadata.setString(item.name, forKey: kGCKMetadataKeyTitle)
            metadata.setInteger(index, forKey: kGCKMetadataKeyQueueItemID)
            let mediaInfoBuilder = GCKMediaInformationBuilder(contentURL: url)
            mediaInfoBuilder.hlsSegmentFormat = .TS
            mediaInfoBuilder.contentType = "application/vnd.apple.mpegurl"
            mediaInfoBuilder.metadata = metadata
            let itemBuilder = GCKMediaQueueItemBuilder()
            itemBuilder.mediaInformation = mediaInfoBuilder.build()
            itemBuilder.autoplay = true
            let newItem = itemBuilder.build()
            let castContext = GCKCastContext.sharedInstance()
            if let client = castContext.sessionManager.currentCastSession?.remoteMediaClient {
                // loading stays true until the receiver reports this URL as started
                await prop.setPlayingURL(url)
                let request = GCKMediaLoadRequestDataBuilder()
                let queue = GCKMediaQueueDataBuilder(queueType: .generic)
                queue.items = [newItem]
                request.queueData = queue.build()
                client.loadMedia(with: request.build())
            }
            else {
                await prop.setLoading(false)
                await MainActor.run {
                    showLoadingIndicator(false)
                }
            }
            if Converter.IsCasting(), castContext.castState == .connected || castContext.castState == .connecting {
                await showController()
            }
        }
        else {
            print("Convert start failed.")
            await prop.setLoading(false)
            await MainActor.run {
                showLoadingIndicator(false)
            }
            if await prop.waitItemCount > 0, await failCount + 1 < prop.itemCount {
                await playNext(failCount: failCount + 1)
            }
        }
    }
}

func playConverter(storages: [String], fileids: [String], initIdx: Int, playlist: Bool = false) async {
    let mediaExt: Set<String> = [
        // movie
        "mp4", "mkv", "webm", "avi", "mov", "wmv", "flv", "m4v", "3gp", "ts", "m2ts",
        // sound
        "mp3", "m4a", "aac", "flac", "wav", "ogg", "opus", "wma", "alac",
    ]

    // show the spinner from the start: checking the file types can take a while
    await MainActor.run {
        CastConverter.shared.showLoadingIndicator(true)
    }
    var items: [(Int, String, String)] = []
    await withTaskGroup { group in
        for (i, (storage, fileid)) in zip(storages, fileids).enumerated() {
            group.addTask { () -> (Int, String, String)? in
                if let remoteItem = await CloudFactory.shared.data.getData(storage: storage, fileId: fileid)?.getItem() {
                    if let uti = UTType(filenameExtension: remoteItem.ext), (uti.conforms(to: .movie) || uti.conforms(to: .video) || uti.conforms(to: .audio) || mediaExt.contains(remoteItem.ext.lowercased())) {
                        return (i, storage, fileid)
                    }
                }
                return nil
            }
        }
        for await item in group {
            if let item {
                items.append(item)
            }
        }
    }
    items.sort(by: { $0.0 < $1.0 })
    let idx = items.firstIndex(where: { $1 == storages[initIdx] && $2 == fileids[initIdx] }) ?? 0
    let castContext = GCKCastContext.sharedInstance()
    if castContext.castState == .connected || castContext.castState == .connecting {
        if let remoteClient = castContext.sessionManager.currentSession?.remoteMediaClient {
            CastConverter.shared.playlist = playlist
            await CastConverter.shared.prop.setItems(items.map({ ($1, $2) }), initIdx: idx)
            remoteClient.add(CastConverter.shared)
            // playNext keeps the spinner until the receiver starts playing
            await CastConverter.shared.playNext()
            return
        }
    }
    await MainActor.run {
        CastConverter.shared.showLoadingIndicator(false)
    }
}

// same look as the spinner of the item list views
struct CastLoadingView: View {
    var body: some View {
        ZStack {
            Color.clear
            ProgressView()
                .padding(30)
                .background {
                    Color(uiColor: .systemBackground)
                        .opacity(0.9)
                }
                .scaleEffect(3)
                .cornerRadius(10)
        }
    }
}
