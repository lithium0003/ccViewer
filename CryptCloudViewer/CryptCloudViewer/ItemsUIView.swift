//
//  RootUIView.swift
//  CryptCloudViewer
//
//  Created by rei9 on 2025/10/19.
//

import SwiftUI
import Combine

import GoogleCast

import RemoteCloud
import ffconverter
internal import AuthenticationServices

struct CastButton: UIViewRepresentable {
    func updateUIView(_ uiView: UIButton, context: Context) {
    }
    
    func makeUIView(context: Context) -> UIButton {
        let button = GCKUICastButton()
        if #available(iOS 26.0, *) {
            button.configuration = .glass()
        }
        return button
    }
}

struct StorageTitleView: View {
    let storage: String
    @State private var icon: UIImage?

    var body: some View {
        HStack(spacing: 6) {
            if let icon {
                Image(uiImage: icon)
                    .resizable()
                    .scaledToFit()
                    .frame(width: 22, height: 22)
                    .accessibilityHidden(true)
            }
            Text(verbatim: storage)
                .font(.headline)
                .lineLimit(1)
        }
        .task(id: storage) {
            let service = await CloudFactory.shared.storageList.get(storage)?.getStorageType()
                ?? (storage == "Local" ? .Local : nil)
            icon = service.flatMap { CloudFactory.shared.getIcon(service: $0) }
        }
    }
}

struct PathBreadcrumbHeader: View {
    struct Segment: Identifiable, Equatable {
        let pathIndex: Int
        let label: String
        var id: Int { pathIndex }
    }

    let storage: String
    let fileid: String
    @Binding var env: UserEnvObject
    @State private var segments: [Segment] = []

    var body: some View {
        VStack(spacing: 0) {
            ScrollViewReader { proxy in
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 4) {
                        ForEach(Array(segments.enumerated()), id: \.element.id) { offset, segment in
                            if offset > 0 {
                                Text("/")
                                    .foregroundStyle(.secondary)
                                    .accessibilityHidden(true)
                            }
                            let text = offset == 0
                                ? (segments.count == 1 ? "\(segment.label):/" : "\(segment.label):")
                                : segment.label
                            if segment.pathIndex < env.path.count - 1 {
                                Button {
                                    if segment.pathIndex + 1 < env.path.count {
                                        env.path.removeLast(env.path.count - (segment.pathIndex + 1))
                                    }
                                } label: {
                                    Text(verbatim: text)
                                        .foregroundStyle(.tint)
                                        .padding(.vertical, 4)
                                        .contentShape(Rectangle())
                                }
                                .buttonStyle(.plain)
                                .id(segment.id)
                            } else {
                                Text(verbatim: text)
                                    .foregroundStyle(.secondary)
                                    .padding(.vertical, 4)
                                    .id(segment.id)
                            }
                        }
                    }
                    .font(.subheadline)
                    .padding(.horizontal)
                    .padding(.vertical, 4)
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
                .fixedSize(horizontal: false, vertical: true)
                .onChange(of: segments) {
                    if let last = segments.last {
                        proxy.scrollTo(last.id, anchor: .trailing)
                    }
                }
            }
            Divider()
        }
        .background(.bar)
        .task(id: fileid) {
            segments = await loadSegments()
        }
    }

    private func loadSegments() async -> [Segment] {
        var result: [Segment] = []
        for (idx, entry) in env.path.enumerated() {
            guard case let .items(s, fid) = entry, s == storage else { continue }
            let label: String
            if fid.isEmpty {
                label = storage
            } else if fid.contains("\t") {
                label = fid.components(separatedBy: "\t").last ?? fid
            } else if let item = await CloudFactory.shared.data.getData(storage: storage, fileId: fid) {
                label = (item.name?.isEmpty == false ? item.name : nil)
                    ?? item.path?.split(separator: "/").last.map(String.init)
                    ?? fid
            } else {
                label = fid
            }
            result.append(Segment(pathIndex: idx, label: label))
            if fid == fileid {
                break
            }
        }
        return result.isEmpty ? [Segment(pathIndex: 0, label: storage)] : result
    }
}

struct ItemsUIView: View {
    @Environment(\.scenePhase) var scenePhase
    @Environment(\.webAuthenticationSession) private var webAuthenticationSession
    // the saved sign-in of this storage was refused: the list below is what was cached before
    @State private var needsReauth = false
    @State private var reauthResult: ReauthResult?

    let storage: String
    let fileid: String
    @Binding var env: UserEnvObject
    @State private var items: [RemoteDataDTO] = []
    private var searchedItems: [RemoteDataDTO] {
        searchText.isEmpty ? items : items.filter { $0.name?.localizedStandardContains(searchText) ?? false }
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

    @State var downloading = false
    @State var uploading = false
    @State var cancellables = Set<AnyCancellable>()

    @State var isCasting = false
    @State var isLoopPlay = false
    @State var isShufflePlay = false
    @State var thumbnailMode = ThumbnailMode.current
    // pull to refresh in progress: cancelled when this folder is left
    @State var refreshTask: Task<Void, Never>?

    let formatString = DateFormatter.dateFormat(fromTemplate: "yyyyMMdd", options: 0, locale: Locale.current)!
    var f: DateFormatter {
        let f = DateFormatter()
        f.dateFormat = formatString + " HH:mm:ss"
        return f
    }
    var formatter2: ByteCountFormatter {
        let formatter2 = ByteCountFormatter()
        formatter2.allowedUnits = [.useAll]
        formatter2.countStyle = .file
        return formatter2
    }

    func doSort() {
        switch sortOrder {
        case 0:
            items = items.sorted(by: { in1, in2 in (in1.name ?? "").lowercased() < (in2.name  ?? "").lowercased() } )
        case 1:
            items = items.sorted(by: { in1, in2 in (in1.name ?? "").lowercased() > (in2.name  ?? "").lowercased() } )
        case 2:
            items = items.sorted(by: { in1, in2 in in1.size < in2.size } )
        case 3:
            items = items.sorted(by: { in1, in2 in in1.size > in2.size } )
        case 4:
            items = items.sorted(by: { in1, in2 in (in1.mdate ?? Date(timeIntervalSince1970: 0)) < (in2.mdate ?? Date(timeIntervalSince1970: 0)) } )
        case 5:
            items = items.sorted(by: { in1, in2 in (in1.mdate ?? Date(timeIntervalSince1970: 0)) > (in2.mdate ?? Date(timeIntervalSince1970: 0)) } )
        case 6:
            items = items.sorted(by: { in1, in2 in (in1.ext ?? "") < (in2.ext ?? "") } )
        case 7:
            items = items.sorted(by: { in1, in2 in (in1.ext ?? "") > (in2.ext ?? "") } )
        default:
            items = items.sorted(by: { in1, in2 in (in1.name ?? "").lowercased() < (in2.name  ?? "").lowercased() } )
        }
        let folders = items.filter({ $0.folder })
        let files = items.filter({ !$0.folder })
        items = folders + files
    }

    func getMarks() async {
        itemMark.removeAll()
        await Task.yield()
        itemMark = await CloudFactory.shared.mark.getMark(storage: storage, targetIDs: items.map({ $0.id ?? "" }), parentID: fileid)
    }
    
    func reload(_ force: Bool = false) async {
        items = await CloudFactory.shared.data.list(storage: storage, targetID: fileid, force: force)
        needsReauth = await CloudFactory.shared.storageList.get(storage)?.needsReauth() ?? false
        doSort()
        await getMarks()
    }
    
    func sortButton(key: LocalizedStringKey, idx: Int) -> some View {
        Button {
            sortOrder = idx
            doSort()
        } label: {
            HStack {
                if sortOrder == idx {
                    Image(systemName: "checkmark")
                }
                Text(key)
            }
        }
    }
    
    @ViewBuilder
    func backgroundColor(_ item: RemoteDataDTO) -> some View {
        if let id = item.id, let p = itemMark[id], p.isFinite, p >= 0 {
            GeometryReader { geometry in
                Color("DidPlayColor")
                Color.blue.opacity(0.25)
                    .frame(width: (geometry.size.width * p))
            }
        }
    }
    
    /// open a file of the list: plays it (with the others, unless single play is set) or shows it
    func openFile(_ item: RemoteDataDTO) {
        var passStorages: [String] = []
        var passFileids: [String] = []
        if UserDefaults.standard.bool(forKey: "tapPlaySingle") {
            passStorages.append(item.storage ?? "")
            passFileids.append(item.id ?? "")
        }
        else {
            for item in searchedItems {
                if !item.folder, !item.hasSubitems {
                    passStorages.append(item.storage ?? "")
                    passFileids.append(item.id ?? "")
                }
            }
        }
        let idx = Array(zip(passStorages, passFileids)).firstIndex(where: { $0 == (item.storage ?? "") && $1 == (item.id ?? "") }) ?? 0
        if Converter.IsCasting() {
            if isLoading || isCastLoading { return }
            isCastLoading = true
            Task {
                defer {
                    isCastLoading = false
                }
                await playConverter(storages: passStorages, fileids: passFileids, initIdx: idx)
            }
        }
        else {
            env.path.append(HomePath.open(storages: passStorages, fileids: passFileids, idx: idx, playlist: false))
        }
    }

    func toggleMark(_ item: RemoteDataDTO) {
        Task {
            isLoading = true
            if itemMark[item.id ?? ""] != nil  {
                await CloudFactory.shared.mark.setMark(storage: storage, targetID: item.id ?? "", parentID: fileid, position: nil)
            }
            else {
                await CloudFactory.shared.mark.setMark(storage: storage, targetID: item.id ?? "", parentID: fileid, position: 1.0)
            }
            await getMarks()
            isLoading = false
        }
    }

    @ViewBuilder
    var reauthContent: some View {
        Label("Sign-in is required. The saved sign-in is no longer valid.", systemImage: "exclamationmark.triangle.fill")
            .foregroundStyle(.orange)
        Button("Sign in again") {
            if isLoading { return }
            Task {
                reauthResult = await signInAgain(storage: storage, env: env, webAuthenticationSession: webAuthenticationSession)
                if case .success = reauthResult {
                    isLoading = true
                    await reload(true)
                    isLoading = false
                }
            }
        }
    }

    /// the items as tiles with thumbnails (instead of the list)
    var gridView: some View {
        ScrollView {
            if needsReauth {
                VStack(alignment: .leading, spacing: 12) {
                    reauthContent
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding()
            }
            LazyVGrid(columns: [GridItem(.adaptive(minimum: 104, maximum: 200), spacing: 10, alignment: .top)], spacing: 12) {
                ForEach(searchedItems, id: \.self) { item in
                    if item.id != nil {
                        ThumbnailTile(item: item, mode: thumbnailMode, mark: item.folder || item.hasSubitems ? nil : itemMark[item.id ?? ""])
                            .onTapGesture {
                                if item.folder || item.hasSubitems {
                                    env.path.append(HomePath.items(storage: storage, fileid: item.id ?? ""))
                                }
                                else {
                                    openFile(item)
                                }
                            }
                            .contextMenu {
                                if !item.folder {
                                    // the list uses a long press and a swipe for these
                                    Button {
                                        env.path.append(HomePath.rawopen(storage: storage, fileid: item.id ?? ""))
                                    } label: {
                                        Label("Open as raw data", systemImage: "doc.text.magnifyingglass")
                                    }
                                    if !item.hasSubitems, UserDefaults.standard.bool(forKey: "savePlaypos") {
                                        Button {
                                            toggleMark(item)
                                        } label: {
                                            if itemMark[item.id ?? ""] != nil {
                                                Label("Unmark", systemImage: "eraser")
                                            }
                                            else {
                                                Label("Mark", systemImage: "checkmark.circle")
                                            }
                                        }
                                    }
                                }
                            }
                    }
                }
            }
            .padding(.horizontal, 10)
            .padding(.top, 8)
            // room for the buttons floating at the bottom
            .padding(.bottom, 80)
        }
    }

    var body: some View {
        ZStack {
            VStack(spacing: 0) {
                PathBreadcrumbHeader(storage: storage, fileid: fileid, env: $env)
                Group {
                    if thumbnailMode != .list {
                        gridView
                    }
                    else {
                        List {
                            if needsReauth {
                                Section {
                                    reauthContent
                                }
                            }
                            Section {
                                ForEach(searchedItems, id: \.self) { item in
                                    if item.id != nil {
                                        if item.folder {
                                            NavigationLink(value: HomePath.items(storage: storage, fileid: item.id ?? "")) {
                                                ItemRowView(item: item, dateFormatter: f, byteFormatter: formatter2)
                                            }
                                            .listRowBackground(Color("FolderColor"))
                                        }
                                        else if item.hasSubitems {
                                            HStack {
                                                ItemRowView(item: item, dateFormatter: f, byteFormatter: formatter2)
                                                Spacer()
                                            }
                                            .contentShape(Rectangle())
                                            .onTapGesture {
                                                env.path.append(HomePath.items(storage: storage, fileid: item.id ?? ""))
                                            }
                                            .onLongPressGesture(minimumDuration: 1.0) {
                                                env.path.append(HomePath.rawopen(storage: storage, fileid: item.id ?? ""))
                                            }
                                            .listRowBackground(Color("CueColor"))
                                        }
                                        else {
                                            HStack {
                                                ItemRowView(item: item, dateFormatter: f, byteFormatter: formatter2)
                                                Spacer()
                                            }
                                            .contentShape(Rectangle())
                                            .onTapGesture {
                                                openFile(item)
                                            }
                                            .onLongPressGesture(minimumDuration: 1.0) {
                                                env.path.append(HomePath.rawopen(storage: storage, fileid: item.id ?? ""))
                                            }
                                            .listRowBackground(itemMark[item.id ?? ""] != nil ? backgroundColor(item) : nil)
                                            .swipeActions {
                                                if UserDefaults.standard.bool(forKey: "savePlaypos") {
                                                    Button {
                                                        toggleMark(item)
                                                    } label: {
                                                        if itemMark[item.id ?? ""] != nil {
                                                            Label("Unmark", systemImage: "eraser")
                                                        }
                                                        else {
                                                            Label("Mark", systemImage: "checkmark.circle")
                                                                .tint(.green)
                                                        }
                                                    }
                                                }
                                            }
                                        }
                                    }
                                }
                            }
                        }
                    }
                }
                .searchable(text: $searchText)
                .refreshable {
                    // in a task of its own: the task of a pull to refresh is cancelled when the view changes
                    // during it (a ScrollView does so, as the grid), and a cancelled request ends as "no change"
                    let task = Task {
                        isLoading = true
                        await reload(true)
                        isLoading = false
                    }
                    refreshTask = task
                    await task.value
                }
                .reauthAlert($reauthResult)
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
                        }
                        else {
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
                        }
                        else {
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
                        }
                        else {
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
                        }
                        else {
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
                        }
                        else {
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
                            for item in searchedItems {
                                if !item.folder, !item.hasSubitems {
                                    storages.append(item.storage ?? "")
                                    fileids.append(item.id ?? "")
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
                                    await playConverter(storages: storages, fileids: fileids, initIdx: 0)
                                }
                            }
                            else {
                                env.path.append(.open(storages: storages, fileids: fileids, idx: -1, playlist: false))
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
                            for item in searchedItems {
                                if !item.folder, !item.hasSubitems {
                                    storages.append(item.storage ?? "")
                                    fileids.append(item.id ?? "")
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
                                    await playConverter(storages: storages, fileids: fileids, initIdx: 0)
                                }
                            }
                            else {
                                env.path.append(.open(storages: storages, fileids: fileids, idx: -1, playlist: false))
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
        .onChange(of: scenePhase) { oldPhase, newPhase in
            print(newPhase)
            isCasting = Converter.IsCasting()
        }
        .onChange(of: isCasting) {
            if !isCasting {
                Task {
                    await reload()
                }
            }
        }
        .onAppear() {
            isCasting = Converter.IsCasting()
            isLoopPlay = UserDefaults.standard.bool(forKey: "loop")
            isShufflePlay = UserDefaults.standard.bool(forKey: "shuffle")
            thumbnailMode = ThumbnailMode.current
        }
        .onDisappear {
            isCasting = false
            refreshTask?.cancel()
            refreshTask = nil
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
            defer {
                isLoading = false
            }
            try? await Task.sleep(for: .milliseconds(300))
            await reload()
        }
        .navigationTitle(storage)
        .toolbar {
            ToolbarItem(placement: .principal) {
                StorageTitleView(storage: storage)
            }
            ToolbarItem() {
                NavigationLink(value: HomePath.edit(storage: storage, fileid: fileid)) {
                    Image(systemName: "square.and.pencil")
                }
            }
            ToolbarItem() {
                Menu {
                    sortButton(key: "Name A → Z", idx: 0)
                    sortButton(key: "Name Z → A", idx: 1)
                    sortButton(key: "Size 0 → 9", idx: 2)
                    sortButton(key: "Size 9 → 0", idx: 3)
                    sortButton(key: "Time old → new", idx: 4)
                    sortButton(key: "Time new → old", idx: 5)
                    sortButton(key: "Extension A → Z", idx: 6)
                    sortButton(key: "Extension Z → A", idx: 7)
                } label: {
                    Image(systemName: "arrow.up.arrow.down")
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
    ItemsUIView(storage: "Local", fileid: "", env: $env)
}
