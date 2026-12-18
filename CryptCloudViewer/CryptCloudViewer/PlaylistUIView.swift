//
//  RootUIView.swift
//  CryptCloudViewer
//
//  Created by rei9 on 2025/10/19.
//

import SwiftUI
import Combine
internal import UniformTypeIdentifiers

import RemoteCloud
import ffconverter

struct PlayItem: Codable, Identifiable, Transferable {
    var id: String {
        "\(storage)\0\(fileid)\0\(path)"
    }
    var storage: String
    var fileid: String
    var path: String

    init(_ item: RemoteDataDTO) {
        self.storage = item.storage ?? ""
        self.fileid = item.id ?? ""
        self.path = item.path ?? ""
    }

    static var transferRepresentation: some TransferRepresentation {
        CodableRepresentation(for: PlayItem.self, contentType: .data)
    }
}

struct PlaylistUIView: View {
    let playlistName: String
    @Binding var env: UserEnvObject
    @State private var ids: [String] = []
    @State private var items: [String: RemoteDataDTO] = [:]
    // every entry of the playlist file (uuid order), also the ones not found on this device
    @State private var allIds: [String] = []
    // uuid -> (storage, fileid, path field) as saved in the playlist file
    @State private var entries: [String: (String, String, String)] = [:]
    private var searchedIds: [String] {
        searchText.isEmpty ? ids : ids.filter { items[$0]?.name?.localizedStandardContains(searchText) ?? false }
    }
    @State private var itemMark: [String: Double] = [:]
    @State private var searchText: String = ""
    @State var sortOrder = UserDefaults.standard.integer(forKey: "ItemSortOrder") {
        didSet {
            UserDefaults.standard.set(sortOrder, forKey: "ItemSortOrder")
        }
    }
    @State var isLoading = false
    // casting: the cast overlay shows the spinner, this only blocks double taps
    @State var isCastLoading = false
    @State var playlistFolder: [String] = []
    @State var newName = ""
    @State var isNewName = false
    @State var isDelete = false

    @State var downloading = false
    @State var uploading = false
    @State var cancellables = Set<AnyCancellable>()

    @State var isCasting = false
    @State var isLoopPlay = false
    @State var isShufflePlay = false

    let formatString = DateFormatter.dateFormat(fromTemplate: "yyyyMMdd", options: 0, locale: Locale.current)!
    var f: DateFormatter {
        let f = DateFormatter()
        f.dateFormat = formatString + " HH:mm:ss"
        return f
    }
    var formatter: NumberFormatter {
        let formatter = NumberFormatter()
        formatter.numberStyle = .decimal
        formatter.groupingSeparator = ","
        formatter.groupingSize = 3
        return formatter
    }
    var formatter2: ByteCountFormatter {
        let formatter2 = ByteCountFormatter()
        formatter2.allowedUnits = [.useAll]
        formatter2.countStyle = .file
        return formatter2
    }

    func reload() async {
        let playitems = await CloudFactory.shared.data.getPlaylist(playlistName: playlistName)
        var newItems: [String: RemoteDataDTO] = [:]
        var newIds: [String] = []
        var newAllIds: [String] = []
        var newEntries: [String: (String, String, String)] = [:]
        var upgraded = false
        for (storage, fileid, field, uuid) in playitems {
            var field = field
            if let item = await CloudFactory.shared.data.getPlaylistItem(storage: storage, fileId: fileid, field: field) {
                newItems[uuid] = item
                newIds.append(uuid)
                // an entry made before the folder chain was kept: this device can read it, so add the chain
                if CloudFactory.shared.data.playlistChain(field) == nil,
                   let chain = await CloudFactory.shared.data.folderChain(storage: storage, fileId: fileid) {
                    field = CloudFactory.shared.data.playlistField(path: field, chain: chain)
                    upgraded = true
                }
            }
            newAllIds.append(uuid)
            newEntries[uuid] = (storage, fileid, field)
        }
        items = newItems
        ids = newIds
        allIds = newAllIds
        entries = newEntries
        if upgraded {
            await CloudFactory.shared.data.setPlaylist(playlistName: playlistName, items: playlistEntries())
        }
        playlistFolder = await CloudFactory.shared.data.getPlaylists()
    }

    // The playlist to save: the entries shown here in the order of ids, put back into the places they had;
    // the entries not found on this device stay where they were, so editing here does not drop them.
    func playlistEntries() -> [(String, String, String, String)] {
        var shown = ids.makeIterator()
        var newAllIds: [String] = []
        for uuid in allIds {
            if items[uuid] != nil {
                if let next = shown.next() {
                    newAllIds.append(next)
                }
            }
            else {
                newAllIds.append(uuid)
            }
        }
        allIds = newAllIds
        return newAllIds.compactMap { uuid in
            guard let (storage, fileid, field) = entries[uuid] else { return nil }
            return (storage, fileid, field, uuid)
        }
    }
    
    func rowReplace(_ from: IndexSet, _ to: Int) {
        var fixFrom: IndexSet = []
        for f in from {
            fixFrom.insert(ids.firstIndex(of: searchedIds[f])!)
        }
        let fixTo = ids.firstIndex(of: searchedIds[to])!
        ids.move(fromOffsets: fixFrom, toOffset: fixTo)
        let playList = playlistEntries()
        Task {
            await CloudFactory.shared.data.setPlaylist(playlistName: playlistName, items: playList)
        }
    }
    
    func rowRemove(from source: IndexSet) {
        var fixSource: IndexSet = []
        for s in source {
            fixSource.insert(ids.firstIndex(of: searchedIds[s])!)
        }
        ids.remove(atOffsets: fixSource)
        let playList = playlistEntries()
        Task {
            await CloudFactory.shared.data.setPlaylist(playlistName: playlistName, items: playList)
        }
    }

    var body: some View {
        ZStack {
            VStack(alignment: .leading) {
                HStack {
                    FlowLayout(alignment: .leading) {
                        ForEach(playlistFolder, id: \.self) { item in
                            if item == playlistName {
                                if #available(iOS 26.0, *) {
                                    Button {
                                    } label: {
                                        Text(verbatim: item)
                                    }
                                    .buttonStyle(.glassProminent)
                                    .dropDestination(for: PlayItem.self) { (dropItems, dropSession) in
                                        Task {
                                            var newItems = await CloudFactory.shared.data.getPlaylist(playlistName: item)
                                            for drop in dropItems {
                                                newItems.append((drop.storage, drop.fileid, drop.path, UUID().uuidString))
                                            }
                                            await CloudFactory.shared.data.setPlaylist(playlistName: item, items: newItems)
                                            await reload()
                                        }
                                    }
                                } else {
                                    Button {
                                    } label: {
                                        Text(verbatim: item)
                                    }
                                    .dropDestination(for: PlayItem.self) { dropItems, location in 
                                        Task {
                                            var newItems = await CloudFactory.shared.data.getPlaylist(playlistName: item)
                                            for drop in dropItems {
                                                newItems.append((drop.storage, drop.fileid, drop.path, UUID().uuidString))
                                            }
                                            await CloudFactory.shared.data.setPlaylist(playlistName: item, items: newItems)
                                            await reload()
                                        }
                                        return true
                                    }
                                }
                            }
                            else {
                                if #available(iOS 26.0, *) {
                                    Button {
                                        env.path.append(.playlist(name: item))
                                    } label: {
                                        Text(verbatim: item)
                                    }
                                    .buttonStyle(.glass)
                                    .dropDestination(for: PlayItem.self) { (dropItems, dropSession) in
                                        Task {
                                            var newItems = await CloudFactory.shared.data.getPlaylist(playlistName: item)
                                            for drop in dropItems {
                                                newItems.append((drop.storage, drop.fileid, drop.path, UUID().uuidString))
                                            }
                                            await CloudFactory.shared.data.setPlaylist(playlistName: item, items: newItems)
                                        }
                                    }
                                } else {
                                    Button {
                                        env.path.append(.playlist(name: item))
                                    } label: {
                                        Text(verbatim: item)
                                    }
                                    .dropDestination(for: PlayItem.self) { dropItems, location in
                                        Task {
                                            var newItems = await CloudFactory.shared.data.getPlaylist(playlistName: item)
                                            for drop in dropItems {
                                                newItems.append((drop.storage, drop.fileid, drop.path, UUID().uuidString))
                                            }
                                            await CloudFactory.shared.data.setPlaylist(playlistName: item, items: newItems)
                                        }
                                        return true
                                    }
                                }
                            }
                        }
                    }
                    Spacer()
                    if #available(iOS 26.0, *) {
                        Button(role: .destructive) {
                            isDelete.toggle()
                        } label: {
                            Image(systemName: "trash")
                        }
                        .buttonStyle(.glassProminent)
                    } else {
                        Button(role: .destructive) {
                            isDelete.toggle()
                        } label: {
                            Image(systemName: "trash")
                        }
                    }
                }
                .padding()
                List {
                    Section {
                        ForEach(searchedIds, id: \.self) { id in
                            VStack(alignment: .leading) {
                                Text(verbatim: items[id]?.name ?? "")
                                    .font(.headline)
                                if let mdate = items[id]?.mdate {
                                    Text(verbatim: "\(f.string(from: mdate))\t\(formatter2.string(fromByteCount: Int64(items[id]!.size))) (\(formatter.string(from: items[id]!.size as NSNumber) ?? "0") bytes) \t\(items[id]?.subinfo ?? "")")
                                        .font(.footnote)
                                }
                                else {
                                    Text(verbatim: "\t\(formatter2.string(fromByteCount: Int64(items[id]!.size))) (\(formatter.string(from: items[id]!.size as NSNumber) ?? "0") bytes) \t\(items[id]?.subinfo ?? "")")
                                        .font(.footnote)
                                }
                            }
                            .draggable(PlayItem(items[id]!)) {
                                Image(systemName: "music.note")
                                    .font(.largeTitle)
                            }
                            .onTapGesture {
                                var passStorages: [String] = []
                                var passFileids: [String] = []
                                if UserDefaults.standard.bool(forKey: "tapPlaySingle") {
                                    passStorages.append(items[id]?.storage ?? "")
                                    passFileids.append(items[id]?.id ?? "")
                                }
                                else {
                                    for id in searchedIds {
                                        if !items[id]!.folder, !items[id]!.hasSubitems {
                                            passStorages.append(items[id]!.storage ?? "")
                                            passFileids.append(items[id]!.id ?? "")
                                        }
                                    }
                                }
                                let idx = Array(zip(passStorages, passFileids)).firstIndex(where: { $0 == (items[id]?.storage ?? "") && $1 == (items[id]?.id ?? "") }) ?? 0
                                if Converter.IsCasting() {
                                    if isLoading || isCastLoading { return }
                                    isCastLoading = true
                                    Task {
                                        defer {
                                            isCastLoading = false
                                        }
                                        await playConverter(storages: passStorages, fileids: passFileids, initIdx: idx, playlist: true)
                                    }
                                }
                                else {
                                    env.path.append(HomePath.open(storages: passStorages, fileids: passFileids, idx: idx, playlist: true))
                                }
                            }
                        }
                        .onMove(perform: rowReplace)
                        .onDelete(perform: rowRemove)
                    }
                }
                .searchable(text: $searchText)
                .refreshable {
                    isLoading = true
                    await reload()
                    isLoading = false
                }
            }

            VStack {
                Spacer()
                HStack {
                    if isLoopPlay {
                        if #available(iOS 26.0, *) {
                            Button {
                                isLoopPlay.toggle()
                                UserDefaults.standard.set(isLoopPlay, forKey: "loop")
                            } label: {
                                Image("loop").renderingMode(.template)
                            }
                            .buttonStyle(.glassProminent)
                        } else {
                            Button {
                                isLoopPlay.toggle()
                                UserDefaults.standard.set(isLoopPlay, forKey: "loop")
                            } label: {
                                Image("loop").renderingMode(.template)
                            }
                        }
                    }
                    else {
                        if #available(iOS 26.0, *) {
                            Button {
                                isLoopPlay.toggle()
                                UserDefaults.standard.set(isLoopPlay, forKey: "loop")
                            } label: {
                                Image("loop").renderingMode(.template)
                            }
                            .buttonStyle(.glass)
                        } else {
                            Button {
                                isLoopPlay.toggle()
                                UserDefaults.standard.set(isLoopPlay, forKey: "loop")
                            } label: {
                                Image("loop").renderingMode(.template)
                            }
                        }
                    }
                    if isShufflePlay {
                        if #available(iOS 26.0, *) {
                            Button {
                                isShufflePlay.toggle()
                                UserDefaults.standard.set(isShufflePlay, forKey: "shuffle")
                            } label: {
                                Image("shuffle").renderingMode(.template)
                            }
                            .buttonStyle(.glassProminent)
                        } else {
                            Button {
                                isShufflePlay.toggle()
                                UserDefaults.standard.set(isShufflePlay, forKey: "shuffle")
                            } label: {
                                Image("shuffle").renderingMode(.template)
                            }
                        }
                    }
                    else {
                        if #available(iOS 26.0, *) {
                            Button {
                                isShufflePlay.toggle()
                                UserDefaults.standard.set(isShufflePlay, forKey: "shuffle")
                            } label: {
                                Image("shuffle").renderingMode(.template)
                            }
                            .buttonStyle(.glass)
                        }
                        else {
                            Button {
                                isShufflePlay.toggle()
                                UserDefaults.standard.set(isShufflePlay, forKey: "shuffle")
                            } label: {
                                Image("shuffle").renderingMode(.template)
                            }
                        }
                    }
                    Spacer()
                    if isCasting {
                        if #available(iOS 26.0, *) {
                            CastButton()
                                .frame(width: 20, height: 20)
                                .buttonStyle(.glass)
                        } else {
                            CastButton()
                                .frame(width: 20, height: 20)
                        }
                        Spacer()
                            .frame(width: 20)
                        if #available(iOS 26.0, *) {
                            Button {
                                Task {
                                    await Converter.Stop()
                                    isCasting = Converter.IsCasting()
                                }
                            } label: {
                                Image("cast_on").renderingMode(.template)
                            }
                            .buttonStyle(.glassProminent)
                        } else {
                            Button {
                                Task {
                                    await Converter.Stop()
                                    isCasting = Converter.IsCasting()
                                }
                            } label: {
                                Image("cast_on").renderingMode(.template)
                            }
                        }
                    }
                    else {
                        if #available(iOS 26.0, *) {
                            Button {
                                Converter.Start()
                                isCasting = Converter.IsCasting()
                            } label: {
                                Image("cast").renderingMode(.template)
                            }
                            .buttonStyle(.glass)
                        } else {
                            Button {
                                Converter.Start()
                                isCasting = Converter.IsCasting()
                            } label: {
                                Image("cast").renderingMode(.template)
                            }
                        }
                    }
                    if #available(iOS 26.0, *) {
                        Button {
                            var storages: [String] = []
                            var fileids: [String] = []
                            for id in searchedIds {
                                if !items[id]!.folder, !items[id]!.hasSubitems {
                                    storages.append(items[id]!.storage ?? "")
                                    fileids.append(items[id]!.id ?? "")
                                }
                            }
                            if storages.isEmpty { return }
                            if Converter.IsCasting() {
                                if isLoading || isCastLoading { return }
                                isCastLoading = true
                                Task {
                                    defer {
                                        isCastLoading = false
                                    }
                                    await playConverter(storages: storages, fileids: fileids, initIdx: 0, playlist: true)
                                }
                            }
                            else {
                                env.path.append(.open(storages: storages, fileids: fileids, idx: -1, playlist: true))
                            }
                        } label: {
                            Image("playall").renderingMode(.template)
                        }
                        .buttonStyle(.glass)
                    }
                    else {
                        Button {
                            var storages: [String] = []
                            var fileids: [String] = []
                            for id in searchedIds {
                                if !items[id]!.folder, !items[id]!.hasSubitems {
                                    storages.append(items[id]!.storage ?? "")
                                    fileids.append(items[id]!.id ?? "")
                                }
                            }
                            if storages.isEmpty { return }
                            if Converter.IsCasting() {
                                if isLoading || isCastLoading { return }
                                isCastLoading = true
                                Task {
                                    defer {
                                        isCastLoading = false
                                    }
                                    await playConverter(storages: storages, fileids: fileids, initIdx: 0, playlist: true)
                                }
                            }
                            else {
                                env.path.append(.open(storages: storages, fileids: fileids, idx: -1, playlist: true))
                            }
                        } label: {
                            Image("playall").renderingMode(.template)
                        }
                    }
                }
                .padding()
            }
            
            if isLoading {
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
        .alert("New folder", isPresented: $isNewName) {
            TextField("", text: $newName)
            
            if #available(iOS 26.0, *) {
                Button(role: .confirm) {
                    if newName.isEmpty { return }
                    if playlistFolder.contains(newName) { return }
                    Task {
                        await CloudFactory.shared.data.setPlaylist(playlistName: newName, items: [])
                        await reload()
                    }
                }
                Button(role: .cancel) {
                }
            }
            else {
                Button("OK") {
                    if newName.isEmpty { return }
                    if playlistFolder.contains(newName) { return }
                    Task {
                        await CloudFactory.shared.data.setPlaylist(playlistName: newName, items: [])
                        await reload()
                    }
                }
                Button("Cancel", role: .cancel) {
                }
            }
        }
        .alert("Delete playlist", isPresented: $isDelete) {
            if #available(iOS 26.0, *) {
                Button(role: .destructive) {
                    Task {
                        await CloudFactory.shared.data.deletePlaylist(playlistName: playlistName)
                        env.path.removeLast()
                    }
                }
                Button(role: .cancel) {
                }
            } else {
                Button("Delete", role: .destructive) {
                    Task {
                        await CloudFactory.shared.data.deletePlaylist(playlistName: playlistName)
                        env.path.removeLast()
                    }
                }
                Button("Cancel", role: .cancel) {
                }
            }
        } message: {
            Text("Remove this playlist?")
        }
        .onAppear {
            isCasting = Converter.IsCasting()
            isLoopPlay = UserDefaults.standard.bool(forKey: "loop")
            isShufflePlay = UserDefaults.standard.bool(forKey: "shuffle")
        }
        .onDisappear {
            isCasting = false
        }
        .task {
            DownloadProgressManeger.shared.subject
                .sink { _ in
                    Task {
                        downloading = await DownloadProgressManeger.shared.progressManeger.isPresent()
                    }
                }
                .store(in: &cancellables)
            UploadProgressManeger.shared.subject
                .sink { _ in
                    Task {
                        uploading = await UploadProgressManeger.shared.progressManeger.isPresent()
                    }
                }
                .store(in: &cancellables)

            isLoading = true
            Task {
                defer {
                    isLoading = false
                }
                try? await Task.sleep(for: .milliseconds(300))
                await reload()
            }
        }
        .navigationTitle("")
        .toolbar {
            ToolbarItem() {
                Button {
                    isNewName.toggle()
                } label: {
                    Image(systemName: "folder.badge.plus")
                }
            }
            ToolbarItem() {
                NavigationLink(value: HomePath.setting) {
                    Image(systemName: "gear")
                }
            }

            ToolbarItem(placement: .cancellationAction) {
                Button {
                    Task {
                        while !env.path.isEmpty {
                            env.path.removeLast()
                            await Task.yield()
                        }
                    }
                } label: {
                    Image(systemName: "house")
                }
            }

            if downloading {
                ToolbarItem(placement: .status) {
                    DownloadProgressUIView()
                }
            }
            if uploading {
                ToolbarItem(placement: .status) {
                    UploadProgressUIView()
                }
            }
        }
    }
}

#Preview {
    @Previewable @State var env = UserEnvObject()
    PlaylistUIView(playlistName: "", env: $env)
}
