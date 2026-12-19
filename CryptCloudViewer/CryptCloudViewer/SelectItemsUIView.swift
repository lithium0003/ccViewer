//
//  RootUIView.swift
//  CryptCloudViewer
//
//  Created by rei9 on 2025/10/19.
//

import SwiftUI

import RemoteCloud
import Combine

struct SelectItemsUIView: View {
    let storage: String
    let fileid: String
    @Binding var env: UserEnvObject
    @State private var title = "Root"
    @State private var items: [RemoteDataDTO] = []
    private var searchedItems: [RemoteDataDTO] {
        searchText.isEmpty ? items : items.filter { $0.name?.localizedStandardContains(searchText) ?? false }
    }
    @State private var searchText: String = ""
    @State var sortOrder = UserDefaults.standard.integer(forKey: "ItemSortOrder") {
        didSet {
            UserDefaults.standard.set(sortOrder, forKey: "ItemSortOrder")
        }
    }
    @State var isLoading = false
    @State private var currentPath: String?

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

    func reload() async {
        items = await CloudFactory.shared.data.list(storage: storage, targetID: fileid)
        doSort()
        if fileid.contains("\t") {
            title = fileid.components(separatedBy: "\t").last ?? ""
        }
        else if let item = await CloudFactory.shared.data.getData(storage: storage, fileId: fileid) {
            title = item.path ?? ""
        }
        currentPath = fileid == "" ? nil : await CloudFactory.shared.data.getData(storage: storage, fileId: fileid)?.path
    }

    func loadStorages() async {
        let s = await CloudFactory.shared.selectableStorages()
        storagasList = s.keys.sorted()
        storageImage = Dictionary(s.map({ ($0.key, CloudFactory.shared.getIcon(service: $0.value.getStorageType())) }).filter({ ($0.1 != nil) }).map({ ($0.0, $0.1!) }), uniquingKeysWith: { $1 })
    }

    func confirm() {
        env.storage = storage
        env.fileid = fileid
        while let last = env.path.last, case .select(_, _) = last {
            env.path.removeLast()
        }
        if let continuation = env.continuation {
            env.continuation = nil
            continuation.resume(returning: true)
        }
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

    @State var storagasList: [String] = []
    @State var storageImage: [String: UIImage] = [:]
    @State var cancellables = Set<AnyCancellable>()

    var body: some View {
        ZStack {
            if storage == "" {
                List {
                    ForEach(storagasList, id: \.self) { name in
                        NavigationLink(value: HomePath.select(storage: name, fileid: "")) {
                            HStack {
                                if let image = storageImage[name] {
                                    Image(uiImage: image)
                                }
                                Text(verbatim: name)
                                    .font(.headline)
                            }
                        }
                    }
                }
                .scrollContentBackground(.hidden)
                .background(Color("RootSelectColor"))
                .task {
                    CloudFactory.shared.subject
                        .sink { _ in
                            Task {
                                await loadStorages()
                            }
                        }
                        .store(in: &cancellables)
                    await loadStorages()
                }
            }
            else {
                List {
                    ForEach(searchedItems, id: \.self) { item in
                        if item.folder {
                            NavigationLink(value: HomePath.select(storage: storage, fileid: item.id ?? "")) {
                                VStack(alignment: .leading) {
                                    Text(verbatim: item.name ?? "")
                                        .font(.headline)
                                    if let mdate = item.mdate {
                                        Text(verbatim: "\(f.string(from: mdate))\tfolder")
                                            .font(.footnote)
                                    }
                                    else {
                                        Text(verbatim: "\tfolder")
                                            .font(.footnote)
                                    }
                                }
                            }
                            .listRowBackground(Color("FolderColor"))
                        }
                        else {
                            VStack(alignment: .leading) {
                                Text(verbatim: item.name ?? "")
                                    .font(.headline)
                                if let mdate = item.mdate {
                                    Text(verbatim: "\(f.string(from: mdate))\t\(formatter2.string(fromByteCount: Int64(item.size))) (\(formatter.string(from: item.size as NSNumber) ?? "0") bytes) \t\(item.subinfo ?? "")")
                                        .font(.footnote)
                                }
                                else {
                                    Text(verbatim: "\t\(formatter2.string(fromByteCount: Int64(item.size))) (\(formatter.string(from: item.size as NSNumber) ?? "0") bytes) \t\(item.subinfo ?? "")")
                                        .font(.footnote)
                                }
                            }
                        }
                    }
                }
                .scrollContentBackground(.hidden)
                .background(Color("RootSelectColor"))
                .safeAreaInset(edge: .top, spacing: 0) {
                    currentFolderBanner
                }
                .searchable(text: $searchText)
                .refreshable {
                    await reload()
                }
                .task {
                    isLoading = true
                    defer {
                        isLoading = false
                    }
                    await Task.yield()
                    await reload()
                }
                .toolbar {
                    ToolbarItem(placement: .cancellationAction) {
                        Button("Cancel", role: .cancel) {
                            let continuation = env.continuation
                            env.continuation = nil
                            while let last = env.path.last, case .select(_, _) = last {
                                env.path.removeLast()
                            }
                            continuation?.resume(returning: false)
                        }
                    }

                    ToolbarItem(placement: .confirmationAction) {
                        if #available(iOS 26.0, *) {
                            Button("Use this folder", role: .confirm) {
                                confirm()
                            }
                            .disabled(isLoading)
                        } else {
                            Button("Use this folder") {
                                confirm()
                            }
                            .disabled(isLoading)
                        }
                    }
                }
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
        .navigationTitle(title)
    }

    private var currentFolderBanner: some View {
        let location = formatFolderDisplayPath(storage: storage, path: currentPath)
        return VStack(alignment: .leading, spacing: 4) {
            VStack(alignment: .leading, spacing: 2) {
                Text("Current folder")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                Text(verbatim: location)
                    .font(.subheadline.weight(.semibold))
                    .lineLimit(3)
                    .truncationMode(.middle)
            }
            .accessibilityElement(children: .combine)
            .accessibilityLabel(Text("Current folder: \(location)"))
            Text("**Use this folder** selects the folder that is open now.")
                .font(.caption)
                .foregroundStyle(.secondary)
        }
        .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
        .padding(.horizontal)
        .padding(.vertical, 8)
        .background(.bar)
    }
}

#Preview {
    @Previewable @State var env = UserEnvObject()
    SelectItemsUIView(storage: "Local", fileid: "", env: $env)
}
