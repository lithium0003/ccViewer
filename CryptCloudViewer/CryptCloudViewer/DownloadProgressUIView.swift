//
//  DownloadUIView.swift
//  CryptCloudViewer
//
//  Created by rei9 on 2025/10/24.
//

import SwiftUI
import RemoteCloud
import Combine
import BackgroundTasks

struct DownloadProgressUIView: View {
    @State var urls: [URL] = []
    @State var names: [URL: String] = [:]
    @State var progress: [URL: Double] = [:]

    @State var cancellables = Set<AnyCancellable>()
    
    @State var isPresented = false
    
    var body: some View {
        Button {
            isPresented.toggle()
        } label: {
            Text("\(Image("import").renderingMode(.template)) \(urls.count)")
        }
        .sheet(isPresented: $isPresented) {
            ScrollView {
                LazyVStack(pinnedViews: .sectionHeaders) {
                    Section {
                        ForEach(urls, id: \.self) { url in
                            if let name = names[url], let p = progress[url] {
                                HStack {
                                    VStack(alignment: .leading) {
                                        Text(verbatim: name)
                                        ProgressView(value: p)
                                    }
                                    Button(role: .cancel) {
                                        Task {
                                            await DownloadProgressManeger.shared.progressManeger.cancel(url: url)
                                        }
                                    } label: {
                                        Image(systemName: "stop.circle")
                                    }
                                }
                                .listRowBackground(Color.clear)
                                .padding()
                            }
                        }
                    } header: {
                        Text("\(urls.count) files are downloading...")
                            .font(.title)
                            .padding()
                    }
                }
            }
            .presentationDetents([.medium])
        }
        .task {
            DownloadProgressManeger.shared.subject
                .sink { _ in
                    Task {
                        (urls, names, progress) = await DownloadProgressManeger.shared.progressManeger.get()
                    }
                }
                .store(in: &cancellables)
        }
    }
}

@Observable
class DownloadProgressManeger {
    private static let _shared = DownloadProgressManeger()
    public static var shared: DownloadProgressManeger { return _shared }

    let bundleId = Bundle.main.bundleIdentifier!

    private init() {
    }
    
    let subject = PassthroughSubject<Int, Never>()

    actor ProgressManeger {
        private var urls: [URL] = []
        private var names: [URL: String] = [:]
        private var progress: [URL: Double] = [:]
        private var cancelList = Set<URL>()

        var count: Int {
            urls.count
        }

        func isPresent() -> Bool {
            count > 0
        }

        func get() -> ([URL], [URL:String], [URL:Double]) {
            return (urls, names, progress)
        }
        
        func isCenceled(url: URL) -> Bool {
            cancelList.contains(url)
        }
        
        func add(url: URL, name: String) {
            cancelList.remove(url)
            if !urls.contains(url) {
                urls.append(url)
            }
            names[url] = name
            progress[url] = 0
        }
        
        func delete(url: URL) {
            progress.removeValue(forKey: url)
            names.removeValue(forKey: url)
            if let index = urls.firstIndex(of: url) {
                urls.remove(at: index)
            }
            cancelList.remove(url)
        }
        
        func setProgress(url: URL, p: Double) {
            progress[url] = p
        }
        
        func cancel(url: URL) {
            cancelList.insert(url)
        }
    }
    public let progressManeger = ProgressManeger()

    private nonisolated static func writeAll(to stream: OutputStream, data: Data) -> Bool {
        if data.isEmpty {
            return true
        }
        return data.withUnsafeBytes { rawBuffer in
            guard let base = rawBuffer.baseAddress?.assumingMemoryBound(to: UInt8.self) else {
                return false
            }
            var written = 0
            while written < rawBuffer.count {
                let n = stream.write(base.advanced(by: written), maxLength: rawBuffer.count - written)
                if n <= 0 {
                    return false
                }
                written += n
            }
            return true
        }
    }

    @concurrent
    public func download_mac(outUrl: URL, item: RemoteItem) async {
        await progressManeger.add(url: outUrl, name: item.name)
        await subject.send(progressManeger.count)
        defer {
            Task {
                await progressManeger.delete(url: outUrl)
                await subject.send(progressManeger.count)
            }
        }
        let stream = await item.open()
        defer {
            stream.isLive = false
        }
        do {
            try? FileManager.default.removeItem(at: outUrl)
            var succeeded = false
            do {
                guard let outfile = OutputStream(url: outUrl, append: true) else {
                    return
                }
                outfile.open()
                defer {
                    outfile.close()
                }
                var offset = 0
                while offset < Int(item.size) {
                    let len = min(32*1024*1024, Int(item.size) - offset)
                    guard let data = try await stream.read(position: Int64(offset), length: len, onProgress: { [self] pos in
                        if await progressManeger.isCenceled(url: outUrl) {
                            throw CancellationError()
                        }
                    }), !data.isEmpty else {
                        break
                    }
                    guard Self.writeAll(to: outfile, data: data) else {
                        break
                    }
                    offset += data.count
                    let p = min(1, Double(offset) / Double(item.size))
                    await progressManeger.setProgress(url: outUrl, p: p)
                    await subject.send(progressManeger.count)
                }
                if offset == Int(item.size), await !progressManeger.isCenceled(url: outUrl) {
                    succeeded = true
                }
            }
            if !succeeded {
                try? FileManager.default.removeItem(at: outUrl)
                return
            }
            await progressManeger.setProgress(url: outUrl, p: 1)
            await subject.send(progressManeger.count)
        }
        catch {
            print(error)
            try? FileManager.default.removeItem(at: outUrl)
        }
    }
    
    @concurrent
    public func download(outUrl: URL, item: RemoteItem) async {
        if #available(iOS 26.0, *) {
            if ProcessInfo.processInfo.isiOSAppOnMac || !UserDefaults.standard.bool(forKey: "downloadInBackground") {
                await download_mac(outUrl: outUrl, item: item)
                return
            }

            let taskName = UUID().uuidString
            let taskIdentifier = "\(bundleId).export.\(taskName)"

            let request = BGContinuedProcessingTaskRequest(
                identifier: taskIdentifier,
                title: item.name,
                subtitle: "About to start...",
            )
            request.strategy = .fail
            let semaphore = Semaphore(value: 0)

            let success = BGTaskScheduler.shared.register(forTaskWithIdentifier: taskIdentifier, using: nil) { [self] task in
                guard let task = task as? BGContinuedProcessingTask else {
                    Task { await semaphore.signal() }
                    return
                }
                
                Task {
                    var wasExpired = false
                    task.expirationHandler = {
                        wasExpired = true
                    }
                    
                    let progress = task.progress
                    progress.totalUnitCount = item.size
                    
                    await progressManeger.add(url: outUrl, name: item.name)
                    await subject.send(progressManeger.count)
                    
                    let stream = await item.open()
                    
                    do {
                        try? FileManager.default.removeItem(at: outUrl)
                        do {
                            guard let outfile = OutputStream(url: outUrl, append: true) else {
                                wasExpired = true
                                throw CancellationError()
                            }
                            outfile.open()
                            defer {
                                outfile.close()
                            }
                            
                            var offset = 0
                            while !wasExpired, offset < Int(item.size) {
                                let len = min(1*1024*1024, Int(item.size) - offset)
                                guard let data = try await stream.read(position: Int64(offset), length: len, onProgress: { [self] pos in
                                    if await progressManeger.isCenceled(url: outUrl) || wasExpired {
                                        throw CancellationError()
                                    }
                                }), !data.isEmpty else {
                                    wasExpired = true
                                    throw CancellationError()
                                }
                                
                                guard Self.writeAll(to: outfile, data: data) else {
                                    wasExpired = true
                                    throw CancellationError()
                                }
                                offset += data.count
                                
                                let p = min(1, Double(offset) / Double(item.size))
                                await progressManeger.setProgress(url: outUrl, p: p)
                                await subject.send(progressManeger.count)
                                progress.completedUnitCount = Int64(offset)
                                let formattedProgress = String(format: "%.2f", progress.fractionCompleted * 100)
                                task.updateTitle(task.title, subtitle: "Downloaded \(formattedProgress)%")
                            }
                            
                            let isCanceled = await progressManeger.isCenceled(url: outUrl)
                            if offset < Int(item.size) || isCanceled {
                                wasExpired = true
                                throw CancellationError()
                            }
                        }
                        
                        await progressManeger.setProgress(url: outUrl, p: 1)
                        await subject.send(progressManeger.count)
                        task.updateTitle(task.title, subtitle: "Done")
                        
                    } catch {
                        print("Task failed or cancelled: \(error)")
                        try? FileManager.default.removeItem(at: outUrl)
                    }
                    
                    stream.isLive = false
                    
                    await progressManeger.delete(url: outUrl)
                    await subject.send(progressManeger.count)

                    task.setTaskCompleted(success: !wasExpired)
                    await semaphore.signal()
                }
            }
            
            guard success else {
                try? FileManager.default.removeItem(at: outUrl)
                return
            }
            
            do {
                try BGTaskScheduler.shared.submit(request)
            } catch {
                print("Failed to submit request: \(error)")
                try? FileManager.default.removeItem(at: outUrl)
                return
            }
            await semaphore.wait()
        }
        else {
            await download_mac(outUrl: outUrl, item: item)
        }
    }
}

#Preview {
    DownloadProgressUIView()
}
