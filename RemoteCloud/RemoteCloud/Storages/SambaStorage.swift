//
//  SambaStorage.swift
//  RemoteCloud
//
//  Created by rei8 on 2019/11/22.
//  Copyright © 2019 lithium03. All rights reserved.
//

import Foundation
import os.log
import CoreData
import SwiftUI
import AuthenticationServices

import Network
import SMBClient

struct SambaLoginView: View {
    typealias SessionManager = SambaStorage.SessionManager

    private enum SambaSetupPhase {
        case credentials
        case connecting
        case browsing(session: SessionManager, path: [String], folders: [String], loading: Bool, error: String?)
        case finished
    }

    let authContinuation: CheckedContinuation<Bool, Never>
    /// connects with these credentials (host, user, password): a session, or why not
    let validateAndConnect: (String, String, String) async -> (session: SessionManager?, error: String?)
    /// keeps the credentials and the chosen folder (host, user, password, root path), and takes over the session
    let save: (String, String, String, String, SessionManager) async -> Bool
    /// signing in again: the server and the user stay as they are
    var presetHost: String? = nil
    var presetUser = ""
    var presetPass = ""
    var presetRootPath = ""

    @State private var phase = SambaSetupPhase.credentials
    @State private var credentialError: String?
    @State var textHost = ""
    @State var textUser = ""
    @State var textPass = ""
    @State var showPassword = false

    var body: some View {
        Group {
            if case let .browsing(session, path, folders, loading, error) = phase {
                browser(session: session, path: path, folders: folders, loading: loading, error: error)
            }
            else {
                credentials
            }
        }
        .onAppear {
            if let presetHost, textHost.isEmpty {
                textHost = presetHost
                textUser = presetUser
                textPass = presetPass
            }
        }
        .onDisappear {
            finish(false)
        }
    }

    private var credentials: some View {
        ZStack {
            Form {
                Section("Host") {
                    TextField("localhost", text: $textHost)
                        .disabled(presetHost != nil)
                        .textInputAutocapitalization(.never)
                        .disableAutocorrection(true)
                }
                Section("Username") {
                    TextField("(Optional)", text: $textUser)
                        .disabled(presetHost != nil)
                        .textInputAutocapitalization(.never)
                        .disableAutocorrection(true)
                }
                Section("Password") {
                    HStack {
                        if showPassword {
                            TextField("(Optional)", text: $textPass)
                                .textInputAutocapitalization(.never)
                                .disableAutocorrection(true)
                        } else {
                            SecureField("(Optional)", text: $textPass)
                        }
                        Button {
                            showPassword.toggle()
                        } label: {
                            Image(systemName: showPassword ? "eye.slash" : "eye")
                                .tint(showPassword ? .accentColor : .gray)
                        }
                        .buttonStyle(.borderless)
                    }
                }
                Section {
                    if let credentialError {
                        Text(credentialError)
                            .foregroundStyle(.red)
                    }
                    Button("Connect") {
                        connect()
                    }
                    .buttonStyle(.borderedProminent)
                    .disabled(textHost.isEmpty)
                }
            }
            .disabled(!isCredentials)

            if !isCredentials {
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

    private func browser(session: SessionManager, path: [String], folders: [String], loading: Bool, error: String?) -> some View {
        Form {
            Section("Folder") {
                HStack {
                    Text(path.isEmpty ? "/" : "/\(path.joined(separator: "/"))")
                    Spacer()
                    if loading {
                        ProgressView()
                    }
                }
                if let error {
                    Text(error)
                        .foregroundStyle(.red)
                }
                Button("Back to credentials") {
                    phase = .credentials
                    Task { await session.disconnect() }
                }
            }
            Section {
                if !path.isEmpty {
                    Button {
                        open(Array(path.dropLast()))
                    } label: {
                        Label("Parent folder", systemImage: "arrow.up")
                    }
                }
                ForEach(folders, id: \.self) { folder in
                    Button {
                        open(path + [folder])
                    } label: {
                        Label {
                            Text(folder)
                                .foregroundStyle(Color.primary)
                        } icon: {
                            Image(systemName: "folder.fill")
                                .foregroundStyle(.blue)
                        }
                    }
                }
                if folders.isEmpty && !loading {
                    Text("No subfolders")
                        .foregroundStyle(.secondary)
                }
            }
            .disabled(loading)
            Section {
                Button("Use this folder") {
                    useFolder()
                }
                .buttonStyle(.borderedProminent)
                .disabled(loading)
            }
        }
        .toolbar {
            ToolbarItem(placement: .confirmationAction) {
                Button("Use this folder") {
                    useFolder()
                }
                .disabled(loading)
            }
        }
    }

    private var isCredentials: Bool {
        if case .credentials = phase { return true }
        return false
    }

    /// shares at the top ([]), else the subfolders of share/dir...
    static func listFolders(session: SessionManager, path: [String]) async throws -> [String] {
        guard let share = path.first else {
            return try await session.enumShareAll().map({ $0.name }).filter({ $0 != "IPC$" })
        }
        return try await session.queryDirectory(share: share, path: path.dropFirst().joined(separator: "/"))
            .filter { $0.fileAttributes.contains(.directory) && $0.fileName != "." && $0.fileName != ".." && !$0.fileName.hasPrefix("._") }
            .map { $0.fileName }
            .sorted { $0.localizedCaseInsensitiveCompare($1) == .orderedAscending }
    }

    private func connect() {
        guard isCredentials, !textHost.isEmpty else { return }
        credentialError = nil
        phase = .connecting
        Task {
            let result = await validateAndConnect(textHost, textUser, textPass)
            guard let session = result.session else {
                if case .connecting = phase {
                    credentialError = result.error ?? "Could not connect to the server."
                    phase = .credentials
                }
                return
            }
            var path = presetRootPath.components(separatedBy: "/").filter { !$0.isEmpty }
            var folders: [String] = []
            var listError: String?
            do {
                folders = try await SambaLoginView.listFolders(session: session, path: path)
            }
            catch {
                print(error)
                path = []
                do {
                    folders = try await SambaLoginView.listFolders(session: session, path: [])
                }
                catch {
                    print(error)
                    listError = "Could not list the folders."
                }
            }
            // cancelled or sent back while connecting
            guard case .connecting = phase else {
                await session.disconnect()
                return
            }
            phase = .browsing(session: session, path: path, folders: folders, loading: false, error: listError)
        }
    }

    private func open(_ newPath: [String]) {
        guard case let .browsing(session, path, folders, false, _) = phase else { return }
        phase = .browsing(session: session, path: path, folders: folders, loading: true, error: nil)
        Task {
            let next: SambaSetupPhase
            do {
                let list = try await SambaLoginView.listFolders(session: session, path: newPath)
                next = .browsing(session: session, path: newPath, folders: list, loading: false, error: nil)
            }
            catch {
                print(error)
                next = .browsing(session: session, path: path, folders: folders, loading: false, error: "Could not open this folder.")
            }
            // still browsing with this session
            guard case let .browsing(current, _, _, _, _) = phase, current === session else { return }
            phase = next
        }
    }

    private func useFolder() {
        guard case let .browsing(session, path, folders, false, _) = phase else { return }
        phase = .browsing(session: session, path: path, folders: folders, loading: true, error: nil)
        Task {
            let ok = await save(textHost, textUser, textPass, path.joined(separator: "/"), session)
            finish(ok)
        }
    }

    /// the one place the continuation is resumed
    private func finish(_ result: Bool) {
        if case .finished = phase { return }
        if !result, case let .browsing(session, _, _, _, _) = phase {
            Task { await session.disconnect() }
        }
        phase = .finished
        authContinuation.resume(returning: result)
    }
}

public struct SambaFolderBrowserView: View {
    @Environment(\.dismiss) private var dismiss
    let host: String
    let user: String
    let pass: String
    let initialPath: String
    let onSelect: (String) -> Void

    @State private var session: SambaStorage.SessionManager?
    @State private var path: [String] = []
    @State private var folders: [String] = []
    @State private var loading = true
    @State private var error: String?

    public init(host: String, user: String, pass: String, initialPath: String, onSelect: @escaping (String) -> Void) {
        self.host = host
        self.user = user
        self.pass = pass
        self.initialPath = initialPath
        self.onSelect = onSelect
    }

    public var body: some View {
        Form {
            Section("Current folder") {
                Text(verbatim: path.isEmpty ? "/" : "/\(path.joined(separator: "/"))")
                    .font(.body.monospaced())
            }
            if let error {
                Section {
                    Text(verbatim: error)
                        .foregroundStyle(.red)
                }
            }
            Section {
                if loading {
                    ProgressView()
                }
                if !path.isEmpty {
                    Button {
                        open(Array(path.dropLast()))
                    } label: {
                        Label("Parent folder", systemImage: "arrow.up")
                    }
                    .disabled(loading)
                }
                ForEach(folders, id: \.self) { name in
                    Button {
                        open(path + [name])
                    } label: {
                        Label {
                            Text(verbatim: name)
                                .foregroundStyle(Color.primary)
                        } icon: {
                            Image(systemName: "folder.fill")
                                .foregroundStyle(.blue)
                        }
                    }
                    .disabled(loading)
                }
                if folders.isEmpty && !loading && error == nil {
                    Text("No subfolders")
                        .foregroundStyle(.secondary)
                }
            }
            Section {
                Button("Use this folder") {
                    onSelect(path.joined(separator: "/"))
                    dismiss()
                }
                .buttonStyle(.borderedProminent)
                .frame(maxWidth: .infinity)
                .disabled(loading || session == nil)
            }
        }
        .navigationTitle("Select folder")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .confirmationAction) {
                Button("Use this folder") {
                    onSelect(path.joined(separator: "/"))
                    dismiss()
                }
                .disabled(loading || session == nil)
            }
        }
        .task {
            await connectAndLoad()
        }
        .onDisappear {
            if let active = session {
                session = nil
                Task { await active.disconnect() }
            }
        }
    }

    private func connectAndLoad() async {
        loading = true
        error = nil
        let trial = SambaStorage.SessionManager(host: host, username: user, password: pass)
        do {
            try await trial.connect()
        } catch {
            await trial.disconnect()
            self.error = SambaStorage.connectError(error)
            loading = false
            return
        }
        session = trial
        var initial = initialPath.components(separatedBy: "/").filter { !$0.isEmpty }
        do {
            folders = try await SambaLoginView.listFolders(session: trial, path: initial)
            path = initial
        } catch {
            initial = []
            do {
                folders = try await SambaLoginView.listFolders(session: trial, path: [])
                path = []
            } catch {
                self.error = "Could not list the folders."
            }
        }
        loading = false
    }

    private func open(_ newPath: [String]) {
        guard let session, !loading else { return }
        loading = true
        error = nil
        Task {
            do {
                let list = try await SambaLoginView.listFolders(session: session, path: newPath)
                path = newPath
                folders = list
            } catch {
                self.error = "Could not list the folders."
            }
            loading = false
        }
    }
}

extension Data {
    init<T>(from value: T) {
        var value = value
        self = Swift.withUnsafeBytes(of: &value) { Data($0) }
    }
    
    func to<T>(type: T.Type) -> T {
        return self.withUnsafeBytes { $0.load(as: T.self) }
    }
}

public class SambaStorage: NetworkStorage {
    let calendar = Calendar(identifier: .gregorian)
    lazy var time1601: Date = {
        var comps = DateComponents()
        comps.year = 1601
        comps.month = 1
        comps.day = 1
        return calendar.date(from: comps)!
    }()

    struct FileObject {
        let fileId: Data
        let size: UInt64
    }

    actor SessionList {
        var sessions: [UUID: Session] = [:]
        var available: [UUID] = []
        var lastUsed: [UUID: Date] = [:]
        var fileSemaphore: [String: Semaphore] = [:]

        var count: Int {
            sessions.count
        }
        
        func addSession(_ session: Session) -> UUID {
            let id = UUID()
            sessions[id] = session
            lastUsed[id] = Date()
            return id
        }
        
        func popSession() -> (UUID, Session, Date)? {
            while !available.isEmpty {
                let id = available.removeLast()
                if let session = sessions[id] {
                    return (id, session, lastUsed[id] ?? .distantPast)
                }
            }
            return nil
        }
        
        func returnSession(_ id: UUID) {
            guard sessions[id] != nil else { return }
            lastUsed[id] = Date()
            available.append(id)
        }
        
        func removeSession(_ id: UUID) {
            sessions.removeValue(forKey: id)
            lastUsed.removeValue(forKey: id)
            available.removeAll(where: { $0 == id })
        }
        
        func removeAll() -> [Session] {
            let all = Array(sessions.values)
            sessions.removeAll()
            lastUsed.removeAll()
            available.removeAll()
            return all
        }
        
        func getFileSemaphore(forPath path: String) -> Semaphore {
            if let sema = fileSemaphore[path] {
                return sema
            } else {
                let sema = Semaphore(value: 1)
                fileSemaphore[path] = sema
                return sema
            }
        }
    }
    
    class SessionManager {
        let host: String
        let username: String
        let password: String
        let sessionList = SessionList()
        static let poolSize = 5
        /// one per session in use: a call waits here for a free session instead of failing
        let slots = Semaphore(value: SessionManager.poolSize)
        /// a session idle longer than this is checked with an echo before use
        static let idleCheck: TimeInterval = 30
        let calendar = Calendar(identifier: .gregorian)
        lazy var time1601: Date = {
            var comps = DateComponents()
            comps.year = 1601
            comps.month = 1
            comps.day = 1
            return calendar.date(from: comps)!
        }()
        
        init(host: String, username: String, password: String) {
            self.host = host
            self.username = username
            self.password = password
        }
        
        /// true when the error means the session (or its connection) can no longer be used:
        /// it is dropped, and the call is worth retrying on another session.
        /// An error answer from the server about the request itself (not found, access denied...) is neither.
        static func isSessionError(_ error: Error) -> Bool {
            if let e = error as? ErrorResponse {
                let status = NTStatus(e.header.status)
                return status == .networkNameDeleted || status == .userSessionDeleted || status == .networkSessionExpired
            }
            return error is ConnectionError || error is NWError
        }
        
        func newSession() async throws -> Session {
            let session = Session(host: host)
            do {
                try await session.connect()
                try await session.negotiate()
                try await session.sessionSetup(username: username, password: password)
            }
            catch {
                session.disconnect()
                throw error
            }
            return session
        }
        
        /// check that the server can be reached with these credentials
        func connect() async throws {
            try await runSession { _ in }
        }
        
        func disconnect() async {
            for session in await sessionList.removeAll() {
                session.disconnect()
            }
        }
        
        /// a session for one call: an idle one (checked with an echo if unused for a while) or a new one
        private func takeSession() async throws -> (UUID, Session) {
            while let (idx, session, lastUsed) = await sessionList.popSession() {
                if Date().timeIntervalSince(lastUsed) < SessionManager.idleCheck {
                    return (idx, session)
                }
                do {
                    _ = try await session.echo()
                    return (idx, session)
                }
                catch {
                    print(error)
                    session.disconnect()
                    await sessionList.removeSession(idx)
                }
            }
            // holding a slot, fewer than poolSize sessions are in use, so a new one keeps the pool within its size
            let session = try await newSession()
            return (await sessionList.addSession(session), session)
        }

        func runSession<T>(_ callback: (Session) async throws -> T) async throws -> T {
            await slots.wait()
            let idx: UUID
            let session: Session
            do {
                (idx, session) = try await takeSession()
            }
            catch {
                await slots.signal()
                throw error
            }
            // the callback has finished with the session (files closed) before it goes back to the pool
            do {
                let ret = try await callback(session)
                await sessionList.returnSession(idx)
                await slots.signal()
                return ret
            }
            catch {
                if SessionManager.isSessionError(error) {
                    session.disconnect()
                    await sessionList.removeSession(idx)
                }
                else {
                    await sessionList.returnSession(idx)
                }
                await slots.signal()
                throw error
            }
        }

        func enumShareAll() async throws -> [Share] {
            try await runSession { session in
                try await session.enumShareAll()
            }
        }
        
        func queryDirectory(share: String, path: String) async throws -> [FileDirectoryInformation] {
            try await runSession { session in
                if let prevTree = session.connectedTree, prevTree != share {
                    try await session.treeDisconnect()
                    try await session.treeConnect(path: share)
                }
                else if session.connectedTree == nil {
                    try await session.treeConnect(path: share)
                }
                return try await session.queryDirectory(path: path, pattern: "*")
            }
        }

        func read(share: String, path: String, start: Int64? = nil, length: Int64? = nil) async throws -> Data? {
            return try await runSession { session in
                let sem = await sessionList.getFileSemaphore(forPath: "\(share)/\(path)")
                await sem.wait()
                do {
                    let ret = try await readLocked(session: session, share: share, path: path, start: start, length: length)
                    await sem.signal()
                    return ret
                }
                catch {
                    await sem.signal()
                    throw error
                }
            }
        }
        
        private func readLocked(session: Session, share: String, path: String, start: Int64?, length: Int64?) async throws -> Data {
                if let prevTree = session.connectedTree, prevTree != share {
                    try await session.treeDisconnect()
                    try await session.treeConnect(path: share)
                }
                else if session.connectedTree == nil {
                    try await session.treeConnect(path: share)
                }

                let response = try await session.create(
                    desiredAccess: [.genericRead],
                    fileAttributes: [],
                    shareAccess: [],
                    createDisposition: .open,
                    createOptions: [],
                    name: path
                )
                let obj = FileObject(fileId: response.fileId, size: response.endOfFile)
                do {
                    let data = try await readOpened(session: session, obj: obj, start: start, length: length)
                    // closed before the session goes back to the pool
                    _ = try? await session.close(fileId: obj.fileId)
                    return data
                }
                catch {
                    _ = try? await session.close(fileId: obj.fileId)
                    throw error
                }
        }
        
        private func readOpened(session: Session, obj: FileObject, start: Int64?, length: Int64?) async throws -> Data {
                let s = UInt64(max(0, start ?? 0))
                // never past the end of the file: a start beyond it reads nothing
                let available = obj.size > s ? obj.size - s : 0
                let len = min(UInt64(max(0, length ?? Int64(available))), available)
                var buffer = Data()
                
                while UInt64(buffer.count) < len {
                    let response2 = try await session.read(
                        fileId: obj.fileId,
                        offset: s + UInt64(buffer.count),
                        length: UInt32(min(len - UInt64(buffer.count), UInt64(UInt32.max))),
                    )
                    buffer.append(response2.buffer)
                    // the file may have become shorter since it was opened: stop instead of asking again forever
                    if NTStatus(response2.header.status) == .endOfFile || response2.buffer.isEmpty {
                        break
                    }
                }
                return buffer.count > Int(len) ? buffer.prefix(Int(len)) : buffer
        }

        func createDirectory(share: String, path: String, newname: String) async throws -> String? {
            try await runSession { session in
                if let prevTree = session.connectedTree, prevTree != share {
                    try await session.treeDisconnect()
                    try await session.treeConnect(path: share)
                }
                else if session.connectedTree == nil {
                    try await session.treeConnect(path: share)
                }
                try await session.createDirectory(path: "\(path)/\(newname)")
                return "\(share)/\(path)/\(newname)"
            }
        }

        func delete(share: String, path: String, directory: Bool = false) async throws -> Bool {
            try await runSession { session in
                if let prevTree = session.connectedTree, prevTree != share {
                    try await session.treeDisconnect()
                    try await session.treeConnect(path: share)
                }
                else if session.connectedTree == nil {
                    try await session.treeConnect(path: share)
                }
                if directory {
                    try await session.deleteDirectory(path: "\(path)")
                }
                else {
                    try await session.deleteFile(path: "\(path)")
                }
                return true
            }
        }
        
        func move(share: String, fromPath: String, toPath: String) async throws -> String {
            try await runSession { session in
                if let prevTree = session.connectedTree, prevTree != share {
                    try await session.treeDisconnect()
                    try await session.treeConnect(path: share)
                }
                else if session.connectedTree == nil {
                    try await session.treeConnect(path: share)
                }
                try await session.move(from: fromPath, to: toPath)
                return "\(share)/\(toPath)"
            }
        }

        func changetime(share: String, path: String, time: Date) async throws -> String? {
            try await runSession { session in
                if let prevTree = session.connectedTree, prevTree != share {
                    try await session.treeDisconnect()
                    try await session.treeConnect(path: share)
                }
                else if session.connectedTree == nil {
                    try await session.treeConnect(path: share)
                }
                let res = try await session.queryInfo(path: path, fileInfoClass: .fileBasicInformation)
                let info = FileBasicInformation(data: res.buffer)
                var data = Data()
                data += Data(from: info.creationTime)
                data += Data(from: info.lastAccessTime)
                data += Data(from: info.lastWriteTime)
                data += Data(from: UInt64(time.timeIntervalSince(time1601) * 10000000))
                data += Data(from: info.fileAttributes.rawValue)
                data += Data(from: info.reserved)
                let newInfo = FileBasicInformation(data: data)
                try await session.setInfo(path: path, newInfo)
                return "\(share)/\(path)"
            }
        }

        func write(share: String, path: String, url: URL, progress: ((Int64, Int64) async throws -> Void)? = nil) async throws -> Bool {
            try await runSession { session in
                if let prevTree = session.connectedTree, prevTree != share {
                    try await session.treeDisconnect()
                    try await session.treeConnect(path: share)
                }
                else if session.connectedTree == nil {
                    try await session.treeConnect(path: share)
                }

                let response = try await session.create(
                    desiredAccess: [
                      .readData,
                      .writeData,
                      .appendData,
                      .readAttributes,
                      .readControl,
                      .writeDac
                    ],
                    fileAttributes: [.archive, .normal],
                    shareAccess: [.read, .write, .delete],
                    createDisposition: .create,
                    createOptions: [],
                    name: path
                )
                let obj = FileObject(fileId: response.fileId, size: response.endOfFile)
                do {
                    let ret = try await writeOpened(session: session, obj: obj, url: url, progress: progress)
                    try await session.close(fileId: obj.fileId)
                    return ret
                }
                catch {
                    _ = try? await session.close(fileId: obj.fileId)
                    throw error
                }
            }
        }
        
        private func writeOpened(session: Session, obj: FileObject, url: URL, progress: ((Int64, Int64) async throws -> Void)?) async throws -> Bool {
                let handle = try FileHandle(forReadingFrom: url)
                defer {
                    try? handle.close()
                }
                
                let attr = try FileManager.default.attributesOfItem(atPath: url.path)
                let fileSize = attr[.size] as! UInt64
                try await progress?(0, Int64(fileSize))

                var offset: UInt64 = 0
                while offset < fileSize {
                    guard let srcData = try handle.read(upToCount: Int(session.maxWriteSize)) else {
                        return false
                    }
                    
                    _ = try await session.write(
                        data: srcData,
                        fileId: obj.fileId,
                        offset: offset
                    )
                    
                    offset += UInt64(srcData.count)
                    try await progress?(Int64(offset), Int64(fileSize))
                }
                return true
        }
    }
    var sessionManager: SessionManager!
        
    let uploadSemaphore = Semaphore(value: 5)

    public override func getStorageType() -> CloudStorages {
        return .Samba
    }

    public override func connectionSummary() async -> LocationConnectionSummary {
        let raw = await accessHost()
        let rootPath = await accessRootPath()
        var host: String? = raw
        var path: String? = rootPath.isEmpty ? nil : "/\(rootPath)"
        // older locations kept a folder in the host: host/subpath
        if let slash = raw.firstIndex(of: "/") {
            host = String(raw[..<slash])
            if rootPath.isEmpty {
                path = String(raw[slash...])
            }
        }
        return LocationConnectionSummary(host: host, user: await accessUsername(), path: path)
    }

    var cache_accessUsername = ""
    func accessUsername() async -> String {
        if !cache_accessUsername.isEmpty {
            return cache_accessUsername
        }
        if let name = storageName {
            if let user = await getKeyChain(key: "\(name)_accessUsername") {
                cache_accessUsername = user
            }
            return cache_accessUsername
        }
        else {
            return ""
        }
    }

    var cache_accessPassword = ""
    func accessPassword() async -> String {
        if !cache_accessPassword.isEmpty {
            return cache_accessPassword
        }
        if let name = storageName {
            if let pass = await getKeyChain(key: "\(name)_accessPassword") {
                cache_accessPassword = pass
            }
            return cache_accessPassword
        }
        else {
            return ""
        }
    }

    var cache_aaccessHost = ""
    func accessHost() async -> String {
        if !cache_aaccessHost.isEmpty {
            return cache_aaccessHost
        }
        if let name = storageName {
            if let host = await getKeyChain(key: "\(name)_accessHost") {
                cache_aaccessHost = host
            }
            return cache_aaccessHost
        }
        else {
            return ""
        }
    }

    var cache_rootPath = ""
    /// the folder (share/dir...) shown as the top of this location; empty: the list of shares
    func accessRootPath() async -> String {
        if !cache_rootPath.isEmpty {
            return cache_rootPath
        }
        if let name = storageName {
            if let root = await getKeyChain(key: "\(name)_rootPath") {
                cache_rootPath = root
            }
            return cache_rootPath
        }
        else {
            return ""
        }
    }

    func saveRootPath(_ rootPath: String) async {
        let name = storageName ?? ""
        if rootPath.isEmpty {
            let _ = await delKeyChain(key: "\(name)_rootPath")
        }
        else {
            let _ = await setKeyChain(key: "\(name)_rootPath", value: rootPath)
        }
        cache_rootPath = rootPath
    }

    /// the root of the location ("") is the chosen folder, if there is one
    func effectiveId(_ id: String) async -> String {
        let rootPath = await accessRootPath()
        return (id == "" && !rootPath.isEmpty) ? rootPath : id
    }

    /// the path shown for an item: relative to the chosen root
    func displayPath(id: String) async -> String {
        let rootPath = await accessRootPath()
        let relative = (!rootPath.isEmpty && id.hasPrefix("\(rootPath)/")) ? String(id.dropFirst(rootPath.count + 1)) : id
        return "\(storageName ?? ""):/\(relative)"
    }

    static func connectError(_ error: Error) -> String {
        SambaStorage.isLogonError(error) ? "The server refused the user or the password." : "Could not connect to the server."
    }

    public func currentSettings() async -> (host: String, user: String, pass: String, rootPath: String) {
        await (accessHost(), accessUsername(), accessPassword(), accessRootPath())
    }

    /// Validates credentials on a fresh session and saves host, username, password, and rootPath. Returns nil on success or an error message.
    public func updateSettings(host: String, user: String, pass: String, rootPath: String) async -> String? {
        let trimmedHost = host.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedHost.isEmpty else { return "Enter the server host." }
        if !user.isEmpty {
            let probe = Session(host: trimmedHost)
            defer { probe.disconnect() }
            do {
                try await probe.connect()
                try await probe.negotiate()
                let answer = try await probe.sessionSetup(username: user, password: pass)
                if answer.sessionFlags.contains(.guest) || answer.sessionFlags.contains(.nullSession) {
                    return "The server refused the user or the password."
                }
            } catch {
                return SambaStorage.connectError(error)
            }
        }
        let trial = SessionManager(host: trimmedHost, username: user, password: pass)
        do {
            try await trial.connect()
        } catch {
            await trial.disconnect()
            return SambaStorage.connectError(error)
        }
        let previousHost = await accessHost()
        let previousRoot = await accessRootPath()
        let name = storageName ?? ""
        let _ = await setKeyChain(key: "\(name)_accessHost", value: trimmedHost)
        let _ = await setKeyChain(key: "\(name)_accessUsername", value: user)
        let _ = await setKeyChain(key: "\(name)_accessPassword", value: pass)
        cache_aaccessHost = trimmedHost
        cache_accessUsername = user
        cache_accessPassword = pass
        await saveRootPath(rootPath)
        if previousHost != trimmedHost || previousRoot != rootPath {
            await deleteItems(name: name)
        }
        let old = sessionManager
        sessionManager = trial
        await old?.disconnect()
        reauthRefused = false
        CloudFactory.shared.subject.send(0)
        return nil
    }

    public convenience init(name: String) {
        self.init()
        service = CloudFactory.getServiceName(service: .Samba)
        storageName = name
    }

    public override func auth(callback: @escaping (any View, CheckedContinuation<Bool, Never>) -> Void,  webAuthenticationSession: WebAuthenticationSession, selectItem: @escaping () async -> (String, String)?) async -> Bool {
        let authRet = await withCheckedContinuation { authContinuation in
            Task {
                let presentRet = await withCheckedContinuation { continuation in
                    callback(SambaLoginView(authContinuation: authContinuation, validateAndConnect: { host, user, pass in
                        let trial = SessionManager(host: host, username: user, password: pass)
                        do {
                            try await trial.connect()
                            return (trial, nil)
                        }
                        catch {
                            print(error)
                            await trial.disconnect()
                            return (nil, SambaStorage.connectError(error))
                        }
                    }, save: { host, user, pass, rootPath, session in
                        let name = self.storageName ?? ""
                        let _ = await self.setKeyChain(key: "\(name)_accessHost", value: host)
                        let _ = await self.setKeyChain(key: "\(name)_accessUsername", value: user)
                        let _ = await self.setKeyChain(key: "\(name)_accessPassword", value: pass)
                        await self.saveRootPath(rootPath)
                        self.cache_aaccessHost = host
                        self.cache_accessUsername = user
                        self.cache_accessPassword = pass
                        let old = self.sessionManager
                        self.sessionManager = session
                        await old?.disconnect()
                        return true
                    }), continuation)
                }
                guard presentRet else {
                    authContinuation.resume(returning: false)
                    return
                }
            }
        }
        return authRet
    }
    
    // MARK: - sign in again
    
    public override var canReauth: Bool {
        get async { true }
    }
    
    public override func needsReauth() async -> Bool {
        reauthRefused
    }
    
    /// the server refused the user or the password (not: could not be reached, or no access to one folder)
    static func isLogonError(_ error: Error) -> Bool {
        guard let e = error as? ErrorResponse else { return false }
        // logon failure, account restriction, invalid logon hours, invalid workstation, password expired,
        // account disabled, account expired, password must change, account locked out
        return [0xC000006D, 0xC000006E, 0xC000006F, 0xC0000070, 0xC0000071, 0xC0000072, 0xC0000193, 0xC0000224, 0xC0000234].contains(UInt32(e.header.status))
    }
    
    func noteLogonError(_ error: Error) {
        if SambaStorage.isLogonError(error) {
            os_log("%{public}@", log: log, type: .error, "logon refused (Samba:\(storageName ?? ""))")
            reauthRefused = true
        }
    }
    
    /// The new password is tried on sessions of its own, and saved only with the chosen folder.
    func reauthConnect(_ host: String, _ user: String, _ pass: String) async -> (session: SessionManager?, error: String?) {
        let host = await accessHost()
        let user = await accessUsername()
        // A server can let a sign-in it does not know in as a guest (e.g. an empty password while the account
        // is disabled): that is not this user, and must not replace the saved password
        if user != "" {
            let probe = Session(host: host)
            defer { probe.disconnect() }
            do {
                try await probe.connect()
                try await probe.negotiate()
                let answer = try await probe.sessionSetup(username: user, password: pass)
                if answer.sessionFlags.contains(.guest) || answer.sessionFlags.contains(.nullSession) {
                    os_log("%{public}@", log: log, type: .error, "signed in as a guest only (Samba:\(storageName ?? ""))")
                    return (nil, "The server refused the user or the password.")
                }
            }
            catch {
                print(error)
                return (nil, SambaStorage.connectError(error))
            }
        }
        let trial = SessionManager(host: host, username: user, password: pass)
        do {
            try await trial.connect()
        }
        catch {
            print(error)
            await trial.disconnect()
            return (nil, SambaStorage.connectError(error))
        }
        return (trial, nil)
    }

    func reauthSave(_ host: String, _ user: String, _ pass: String, _ rootPath: String, _ session: SessionManager) async -> Bool {
        let _ = await setKeyChain(key: "\(storageName ?? "")_accessPassword", value: pass)
        cache_accessPassword = pass
        if await accessRootPath() != rootPath {
            await saveRootPath(rootPath)
            // the cached items belong to the old root
            if let name = storageName {
                let _ = await deleteItems(name: name)
            }
        }
        let old = sessionManager
        sessionManager = session
        await old?.disconnect()
        reauthRefused = false
        return true
    }
    
    public override func reauth(callback: @escaping (any View, CheckedContinuation<Bool, Never>) -> Void, webAuthenticationSession: WebAuthenticationSession) async -> ReauthResult {
        let host = await accessHost()
        let user = await accessUsername()
        let pass = await accessPassword()
        let rootPath = await accessRootPath()
        let ret = await withCheckedContinuation { authContinuation in
            Task {
                let presentRet = await withCheckedContinuation { continuation in
                    callback(SambaLoginView(authContinuation: authContinuation, validateAndConnect: reauthConnect, save: reauthSave, presetHost: host, presetUser: user, presetPass: pass, presetRootPath: rootPath), continuation)
                }
                guard presentRet else {
                    authContinuation.resume(returning: false)
                    return
                }
            }
        }
        // a refused sign-in is told on the page itself: false is a cancel
        return ret ? .success : .cancelled
    }
    
    public override func logout() async {
        Task {
            await disconnect()
        }
        if let name = storageName {
            let _ = await delKeyChain(key: "\(name)_accessHost")
            let _ = await delKeyChain(key: "\(name)_accessUsername")
            let _ = await delKeyChain(key: "\(name)_accessPassword")
            let _ = await delKeyChain(key: "\(name)_rootPath")
        }
        cache_rootPath = ""
        await super.logout()
    }

    override func checkToken() async -> Bool {
        if sessionManager == nil {
            sessionManager = await SessionManager(host: accessHost(), username: accessUsername(), password: accessPassword())
        }
        return true
    }
    
    func connect() async throws {
        sessionManager = await SessionManager(host: accessHost(), username: accessUsername(), password: accessPassword())
        try await sessionManager.connect()
    }
    
    func disconnect() async {
        await sessionManager?.disconnect()
    }
        
    override func listChildren(fileId: String, path: String) async {
        let effectiveId = await effectiveId(fileId)
        do {
            return try await callWithRetry(action: { [self] in
                let viewContext = CloudFactory.shared.data.backgroundContext
                let storage = self.storageName ?? ""
                let t1601 = self.time1601
                
                if effectiveId == "" {
                    do {
                        let shares = try await sessionManager.enumShareAll()
                        // the server takes the saved sign-in (again): e.g. the account was enabled again
                        self.reauthRefused = false
                        let shareNames = shares.filter({ $0.name != "IPC$" }).map({ $0.name })
                        
                        await viewContext.perform {
                            let fetchRequest = NSFetchRequest<RemoteData>(entityName: "RemoteData")
                            fetchRequest.predicate = NSPredicate(format: "parent == %@ && storage == %@", "", storage)
                            let existingItems = (try? viewContext.fetch(fetchRequest)) ?? []
                            
                            var existingDict = [String: RemoteData]()
                            for item in existingItems {
                                if let id = item.id { existingDict[id] = item }
                            }
                            
                            for id in shareNames {
                                let existing = existingDict.removeValue(forKey: id)
                                let targetItem = existing ?? RemoteData(context: viewContext)
                                
                                targetItem.storage = storage
                                targetItem.id = id
                                targetItem.name = id
                                targetItem.ext = ""
                                targetItem.cdate = nil
                                targetItem.mdate = nil
                                targetItem.folder = true
                                targetItem.size = 0
                                targetItem.hashstr = nil
                                targetItem.parent = ""
                                targetItem.path = "\(storage):/\(id)"
                            }
                            
                            for (_, orphan) in existingDict {
                                SambaStorage.cascadeDelete(item: orphan, in: viewContext)
                            }
                            try? viewContext.save()
                        }
                    }
                    catch {
                        print(error)
                        self.noteLogonError(error)
                        // a dropped session is retried on another one; an answer about the request itself would only repeat
                        throw SessionManager.isSessionError(error) ? RetryError.Retry : error
                    }
                }
                else if let share = effectiveId.components(separatedBy: "/").first {
                    let dirPath = effectiveId.components(separatedBy: "/").dropFirst().joined(separator: "/")
                    do {
                        let files = try await sessionManager.queryDirectory(share: share, path: dirPath)
                        self.reauthRefused = false
                        
                        let validFiles = files
                            .filter { $0.fileName != "." && $0.fileName != ".." && !$0.fileName.hasPrefix("._") }
                            .map { (
                                name: $0.fileName,
                                ctime: Double($0.creationTime),
                                mtime: Double($0.changeTime),
                                isFolder: $0.fileAttributes.contains(.directory),
                                size: Int64($0.endOfFile)
                            )}
                        
                        await viewContext.perform {
                            let fetchRequest = NSFetchRequest<RemoteData>(entityName: "RemoteData")
                            fetchRequest.predicate = NSPredicate(format: "parent == %@ && storage == %@", fileId, storage)
                            let existingItems = (try? viewContext.fetch(fetchRequest)) ?? []
                            
                            var existingDict = [String: RemoteData]()
                            for item in existingItems {
                                if let id = item.id { existingDict[id] = item }
                            }
                            
                            for item in validFiles {
                                let id = "\(effectiveId)/\(item.name)"
                                let existing = existingDict.removeValue(forKey: id)
                                let targetItem = existing ?? RemoteData(context: viewContext)
                                
                                targetItem.hashstr = nil
                                targetItem.subinfo = nil
                                targetItem.subid = nil
                                targetItem.substart = 0
                                targetItem.subend = 0
                                targetItem.baseId = nil
                                targetItem.baseStorage = nil
                                
                                targetItem.storage = storage
                                targetItem.id = id
                                targetItem.name = item.name
                                
                                let comp = item.name.components(separatedBy: ".")
                                targetItem.ext = comp.count > 1 ? comp.last!.lowercased() : ""
                                
                                targetItem.cdate = Date(timeInterval: item.ctime / 10000000, since: t1601)
                                targetItem.mdate = Date(timeInterval: item.mtime / 10000000, since: t1601)
                                targetItem.folder = item.isFolder
                                targetItem.size = item.size
                                targetItem.parent = fileId
                                // shown relative to the chosen root
                                targetItem.path = fileId == "" ? "\(storage):/\(item.name)" : "\(path)/\(item.name)"
                            }
                            
                            for (_, orphan) in existingDict {
                                SambaStorage.cascadeDelete(item: orphan, in: viewContext)
                            }
                            try? viewContext.save()
                        }
                    }
                    catch {
                        print(error)
                        self.noteLogonError(error)
                        // a dropped session is retried on another one; an answer about the request itself would only repeat
                        throw SessionManager.isSessionError(error) ? RetryError.Retry : error
                    }
                }
            })
        }
        catch {
            print(error)
        }
    }
    
    override func readFile(fileId: String, start: Int64? = nil, length: Int64? = nil) async throws -> Data? {
        if let cache = await CloudFactory.shared.cache.getCache(storage: storageName!, id: fileId, offset: start ?? 0, size: length ?? -1) {
            if let data = try? Data(contentsOf: cache) {
                os_log("%{public}@", log: log, type: .debug, "hit cache(Samba:\(storageName ?? "") \(fileId) \(start ?? -1) \(length ?? -1) \((start ?? 0) + (length ?? 0))")
                return data
            }
        }
        do {
            return try await callWithRetry(action: { [self] in
                if let share = fileId.components(separatedBy: "/").first {
                    let path = fileId.components(separatedBy: "/").dropFirst().joined(separator: "/")
                    os_log("%{public}@", log: log, type: .debug, "readFile(Samba:\(storageName ?? "") \(fileId) \(start ?? -1) \(length ?? -1) \((start ?? 0) + (length ?? 0))")

                    do {
                        guard let data = try await sessionManager.read(share: share, path: path, start: start, length: length) else {
                            return nil
                        }
                        await CloudFactory.shared.cache.saveCache(storage: self.storageName!, id: fileId, offset: start ?? 0, data: data)
                        return data
                    }
                    catch {
                        print(error)
                        self.noteLogonError(error)
                        // a dropped session is retried on another one; an answer about the request itself would only repeat
                        throw SessionManager.isSessionError(error) ? RetryError.Retry : error
                    }
                }
                return nil
            })
        }
        catch {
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
        let effectiveParentId = await effectiveId(parentId)
        do {
            return try await callWithRetry(action: { [self] in
                os_log("%{public}@", log: log, type: .debug, "makeFolder(Samba:\(storageName ?? "") \(parentId) \(newname)")
                if let share = effectiveParentId.components(separatedBy: "/").first {
                    let path = effectiveParentId.components(separatedBy: "/").dropFirst().joined(separator: "/")
                    do {
                        if let newid = try await sessionManager.createDirectory(share: share, path: path, newname: newname) {
                            let viewContext = CloudFactory.shared.data.backgroundContext
                            let storage = storageName ?? ""
                            let newPath = await displayPath(id: newid)
                            
                            await viewContext.perform {
                                let fetchRequest = NSFetchRequest<RemoteData>(entityName: "RemoteData")
                                fetchRequest.predicate = NSPredicate(format: "id == %@ && storage == %@", newid, storage)
                                fetchRequest.fetchLimit = 1
                                let existing = (try? viewContext.fetch(fetchRequest))?.first
                                
                                let targetItem = existing ?? RemoteData(context: viewContext)
                                targetItem.storage = storage
                                targetItem.id = newid
                                targetItem.name = newname
                                targetItem.ext = ""
                                targetItem.cdate = Date()
                                targetItem.mdate = Date()
                                targetItem.folder = true
                                targetItem.size = 0
                                targetItem.hashstr = nil
                                targetItem.parent = parentId
                                targetItem.path = newPath
                                
                                try? viewContext.save()
                            }
                            return newid
                        }
                    }
                    catch {
                        print(error)
                        self.noteLogonError(error)
                        // a dropped session is retried on another one; an answer about the request itself would only repeat
                        throw SessionManager.isSessionError(error) ? RetryError.Retry : error
                    }
                }
                return nil
            })
        }
        catch {
            print(error)
            return nil
        }
    }
    
    override func deleteItem(fileId: String) async -> Bool {
        var isFolder = false
        var targetObjectID: NSManagedObjectID? = nil
        let viewContext = CloudFactory.shared.data.backgroundContext
        let storage = storageName ?? ""
        
        await viewContext.perform {
            let fetchRequest = NSFetchRequest<RemoteData>(entityName: "RemoteData")
            fetchRequest.predicate = NSPredicate(format: "id == %@ && storage == %@", fileId, storage)
            fetchRequest.fetchLimit = 1
            if let item = (try? viewContext.fetch(fetchRequest))?.first {
                isFolder = item.folder
                targetObjectID = item.objectID
            }
        }
        
        do {
            return try await callWithRetry(action: { [self] in
                os_log("%{public}@", log: log, type: .debug, "deleteItem(Samba:\(storageName ?? "") \(fileId)")
                if let share = fileId.components(separatedBy: "/").first {
                    let path = fileId.components(separatedBy: "/").dropFirst().joined(separator: "/")
                    do {
                        let ret = try await sessionManager.delete(share: share, path: path, directory: isFolder)
                        if ret {
                            await viewContext.perform {
                                if let objID = targetObjectID, let existing = try? viewContext.existingObject(with: objID) as? RemoteData {
                                    SambaStorage.cascadeDelete(item: existing, in: viewContext)
                                }
                                try? viewContext.save()
                            }
                        }
                        return ret
                    }
                    catch {
                        print(error)
                        self.noteLogonError(error)
                        // a dropped session is retried on another one; an answer about the request itself would only repeat
                        throw SessionManager.isSessionError(error) ? RetryError.Retry : error
                    }
                }
                return false
            })
        }
        catch {
            print(error)
            return false
        }
    }
    
    override func renameItem(fileId: String, newname: String) async -> String? {
        var targetObjectID: NSManagedObjectID? = nil
        let viewContext = CloudFactory.shared.data.backgroundContext
        let storage = storageName ?? ""
        
        await viewContext.perform {
            let fetchRequest = NSFetchRequest<RemoteData>(entityName: "RemoteData")
            fetchRequest.predicate = NSPredicate(format: "id == %@ && storage == %@", fileId, storage)
            fetchRequest.fetchLimit = 1
            targetObjectID = (try? viewContext.fetch(fetchRequest))?.first?.objectID
        }
        
        do {
            return try await callWithRetry(action: { [self] in
                os_log("%{public}@", log: log, type: .debug, "renameItem(Samba:\(storageName ?? "") \(fileId) \(newname)")
                
                if let share = fileId.components(separatedBy: "/").first {
                    var pathComponents = fileId.components(separatedBy: "/")
                    let path = pathComponents.dropFirst().joined(separator: "/")
                    pathComponents.removeLast()
                    pathComponents.append(newname)
                    let newPath = pathComponents.dropFirst().joined(separator: "/")
                    do {
                        let newid = try await sessionManager.move(share: share, fromPath: path, toPath: newPath)
                        
                        await viewContext.perform {
                            if let objID = targetObjectID, let existing = try? viewContext.existingObject(with: objID) as? RemoteData {
                                SambaStorage.cascadeDelete(item: existing, in: viewContext)
                            }
                            try? viewContext.save()
                        }
                        return newid
                    }
                    catch {
                        print(error)
                        self.noteLogonError(error)
                        // a dropped session is retried on another one; an answer about the request itself would only repeat
                        throw SessionManager.isSessionError(error) ? RetryError.Retry : error
                    }
                }
                return nil
            })
        }
        catch {
            print(error)
            return nil
        }
    }
    
    override func moveItem(fileId: String, fromParentId: String, toParentId: String) async -> String? {
        let fromParentId = await effectiveId(fromParentId)
        let toParentId = await effectiveId(toParentId)
        guard let share = fileId.components(separatedBy: "/").first, let share2 = fromParentId.components(separatedBy: "/").first, let share3 = toParentId.components(separatedBy: "/").first, share == share2, share == share3 else {
            return nil
        }
        
        var targetObjectID: NSManagedObjectID? = nil
        let viewContext = CloudFactory.shared.data.backgroundContext
        let storage = storageName ?? ""
        
        await viewContext.perform {
            let fetchRequest = NSFetchRequest<RemoteData>(entityName: "RemoteData")
            fetchRequest.predicate = NSPredicate(format: "id == %@ && storage == %@", fileId, storage)
            fetchRequest.fetchLimit = 1
            targetObjectID = (try? viewContext.fetch(fetchRequest))?.first?.objectID
        }
        
        do {
            return try await callWithRetry(action: { [self] in
                os_log("%{public}@", log: log, type: .debug, "moveItem(Samba:\(storageName ?? "") \(fileId) \(fromParentId)->\(toParentId)")
                
                if let name = fileId.components(separatedBy: "/").dropFirst().last {
                    do {
                        let fromPath = fileId.components(separatedBy: "/").dropFirst().joined(separator: "/")
                        let toPath = toParentId.components(separatedBy: "/").dropFirst().joined(separator: "/") + "/\(name)"
                        let newid = try await sessionManager.move(share: share, fromPath: fromPath, toPath: toPath)
                        
                        await viewContext.perform {
                            if let objID = targetObjectID, let existing = try? viewContext.existingObject(with: objID) as? RemoteData {
                                SambaStorage.cascadeDelete(item: existing, in: viewContext)
                            }
                            try? viewContext.save()
                        }
                        return newid
                    }
                    catch {
                        print(error)
                        self.noteLogonError(error)
                        // a dropped session is retried on another one; an answer about the request itself would only repeat
                        throw SessionManager.isSessionError(error) ? RetryError.Retry : error
                    }
                }
                return nil
            })
        }
        catch {
            print(error)
            return nil
        }
    }
    
    override func changeTime(fileId: String, newdate: Date) async -> String? {
        do {
            return try await callWithRetry(action: { [self] in
                os_log("%{public}@", log: self.log, type: .debug, "changeTime(Samba:\(storageName ?? "") \(fileId) \(newdate)")
                if let share = fileId.components(separatedBy: "/").first {
                    let path = fileId.components(separatedBy: "/").dropFirst().joined(separator: "/")
                    do {
                        return try await sessionManager.changetime(share: share, path: path, time: newdate)
                    }
                    catch {
                        print(error)
                        self.noteLogonError(error)
                        // a dropped session is retried on another one; an answer about the request itself would only repeat
                        throw SessionManager.isSessionError(error) ? RetryError.Retry : error
                    }
                }
                return nil
            })
        }
        catch {
            print(error)
            return nil
        }
    }
    
    override func uploadFile(parentId: String, uploadname: String, target: URL, progress: ((Int64, Int64) async throws -> Void)? = nil) async throws -> String? {
        defer {
            try? FileManager.default.removeItem(at: target)
        }
        let effectiveParentId = await effectiveId(parentId)
        
        do {
            return try await callWithRetry(action: { [self] in
                os_log("%{public}@", log: log, type: .debug, "uploadFile(Samba:\(storageName ?? "") \(uploadname)->\(parentId) \(target)")
                
                if let share = effectiveParentId.components(separatedBy: "/").first {
                    let path = effectiveParentId.components(separatedBy: "/").dropFirst().joined(separator: "/")
                    do {
                        if try await sessionManager.write(share: share, path: "\(path)/\(uploadname)", url: target, progress: progress) {
                            let newid = "\(effectiveParentId)/\(uploadname)"
                            let newPath = await displayPath(id: newid)
                            
                            let viewContext = CloudFactory.shared.data.backgroundContext
                            let storage = storageName ?? ""
                            let attr = try? FileManager.default.attributesOfItem(atPath: target.path)
                            let fileSize = attr?[.size] as? Int64 ?? 0
                            
                            await viewContext.perform {
                                let fetchRequest = NSFetchRequest<RemoteData>(entityName: "RemoteData")
                                fetchRequest.predicate = NSPredicate(format: "id == %@ && storage == %@", newid, storage)
                                fetchRequest.fetchLimit = 1
                                let existing = (try? viewContext.fetch(fetchRequest))?.first
                                
                                let targetItem = existing ?? RemoteData(context: viewContext)
                                targetItem.storage = storage
                                targetItem.id = newid
                                targetItem.name = uploadname
                                
                                let comp = uploadname.components(separatedBy: ".")
                                if comp.count > 1 {
                                    targetItem.ext = comp.last!.lowercased()
                                } else {
                                    targetItem.ext = ""
                                }
                                
                                targetItem.cdate = Date()
                                targetItem.mdate = Date()
                                targetItem.folder = false
                                targetItem.size = fileSize
                                targetItem.hashstr = nil
                                targetItem.parent = parentId
                                targetItem.path = newPath
                                
                                try? viewContext.save()
                            }
                            return newid
                        }
                    }
                    catch {
                        print(error)
                        self.noteLogonError(error)
                        // a dropped session is retried on another one; an answer about the request itself would only repeat
                        throw SessionManager.isSessionError(error) ? RetryError.Retry : error
                    }
                }
                return nil
            }, semaphore: uploadSemaphore, maxCall: 3)
        }
        catch {
            print(error)
            return nil
        }
    }
    
    public override func targetIsMovable(srcFileId: String, dstFileId: String) async -> Bool {
        let srcFileId = await effectiveId(srcFileId)
        let dstFileId = await effectiveId(dstFileId)
        if let sshare = srcFileId.components(separatedBy: "/").first, let dshare = dstFileId.components(separatedBy: "/").first {
            return sshare == dshare
        }
        return false
    }
}
