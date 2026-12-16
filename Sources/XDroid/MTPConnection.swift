import Foundation

/// Files over MTP. Maps display paths (`/Internal shared storage/DCIM`) to MTP object handles,
/// and runs every operation on one serial queue because MTP allows a single transaction at a time.
final class MTPConnection: PhoneConnection, @unchecked Sendable {
    private struct Entry {
        let storage: UInt32
        let handle: UInt32
        let isFolder: Bool
        let size: Int64
    }

    let device: MTPDeviceInfo
    private let queue = DispatchQueue(label: "xdroid.mtp", qos: .userInitiated)
    private var session: MTPSession?
    private var storages: [MTPStorage] = []
    private var entries: [String: Entry] = [:]

    init(device: MTPDeviceInfo) {
        self.device = device
    }

    // MARK: - PhoneConnection

    func home() async throws -> String {
        try await run { _ in try self.storagePath(self.currentStorages()[0]) }
    }

    func list(_ path: String) async throws -> [RemoteFile] {
        try await run { session in try self.children(of: path, session).map(\.file) }
    }

    func makeDirectory(_ path: String) async throws {
        try await run { session in
            let parent = try self.resolve((path as NSString).deletingLastPathComponent, session)
            _ = try session.createFolder(named: (path as NSString).lastPathComponent, storage: parent.storage, parent: parent.handle)
        }
    }

    func remove(_ paths: [String]) async throws {
        try await run { session in
            for path in paths {
                try session.delete(try self.resolve(path, session).handle)
                self.forget(path)
            }
        }
    }

    func rename(_ path: String, to name: String) async throws {
        try await run { session in
            try session.rename(try self.resolve(path, session).handle, to: name)
            self.forget(path)
        }
    }

    func freeSpace(_ path: String) async -> Int64? {
        try? await run { session in
            self.storages = try session.storages()
            let name = path.split(separator: "/").first.map(String.init)
            return try self.storages.first { try self.storagePath($0) == "/" + (name ?? "") }?.freeBytes
        }
    }

    func upload(_ urls: [URL], to directory: String, reporter: TransferReporter) async throws {
        let plan = MTPConnection.localPlan(urls)
        let total = max(plan.reduce(0) { $0 + $1.size }, 1)
        var done: Int64 = 0
        // Folders already created on the phone, keyed by their local URL.
        var folders: [URL: Entry] = [:]
        let destination = try await run { session in try self.resolve(directory, session) }

        // One queue hop per item, so browsing can slip in between files of a long transfer.
        for item in plan {
            if reporter.isCancelled { throw CancellationError() }
            let parent = folders[item.url.deletingLastPathComponent()] ?? destination
            let name = item.url.lastPathComponent
            try await run { session in
                let existing = try self.childrenOf(parent, session).first { $0.name == name }
                if item.isFolder {
                    if let existing, existing.isFolder {
                        folders[item.url] = Entry(storage: parent.storage, handle: existing.handle, isFolder: true, size: 0)
                    } else {
                        let handle = try session.createFolder(named: name, storage: parent.storage, parent: parent.handle)
                        folders[item.url] = Entry(storage: parent.storage, handle: handle, isFolder: true, size: 0)
                    }
                    return
                }
                if let existing { try session.delete(existing.handle) } // replace, like Finder's "Replace"
                let start = done
                reporter.report(Double(start) / Double(total), name)
                try session.upload(item.url, as: name, storage: parent.storage, parent: parent.handle) { sent in
                    reporter.report(Double(start + sent) / Double(total), name)
                    return !reporter.isCancelled
                }
                done += item.size
            }
        }
        reporter.report(1, "")
    }

    func download(_ paths: [String], to folder: URL, reporter: TransferReporter) async throws {
        // Expand folders into a flat list of (remote entry, local destination).
        let plan = try await run { session in
            var items: [(Entry, URL)] = []
            func add(_ entry: Entry, _ local: URL) throws {
                items.append((entry, local))
                guard entry.isFolder else { return }
                for child in try session.children(storage: entry.storage, parent: entry.handle) {
                    try add(Entry(storage: child.storageID, handle: child.handle, isFolder: child.isFolder, size: child.size),
                            local.appendingPathComponent(child.name))
                }
            }
            for path in paths {
                try add(try self.resolve(path, session), folder.appendingPathComponent((path as NSString).lastPathComponent))
            }
            return items
        }
        let total = max(plan.reduce(0) { $0 + $1.0.size }, 1)
        var done: Int64 = 0
        for (entry, local) in plan {
            if reporter.isCancelled { throw CancellationError() }
            if entry.isFolder {
                try FileManager.default.createDirectory(at: local, withIntermediateDirectories: true)
                continue
            }
            do {
                try await run { session in
                    let start = done
                    reporter.report(Double(start) / Double(total), local.lastPathComponent)
                    try session.download(entry.handle, to: local) { received in
                        reporter.report(Double(start + received) / Double(total), local.lastPathComponent)
                        return !reporter.isCancelled
                    }
                    done += entry.size
                }
            } catch {
                try? FileManager.default.removeItem(at: local) // don't leave a truncated file behind
                throw error
            }
        }
        reporter.report(1, "")
    }

    func close() {
        queue.async {
            self.session?.close()
            self.session = nil
        }
    }

    // MARK: - Session and path bookkeeping (queue only)

    private func run<T>(_ body: @escaping (MTPSession) throws -> T) async throws -> T {
        try await withCheckedThrowingContinuation { continuation in
            queue.async {
                do {
                    let session = try self.session ?? MTPSession(registryID: self.device.registryID)
                    self.session = session
                    continuation.resume(returning: try body(session))
                } catch {
                    if (error as? MTPError)?.keepsSession == true || error is CancellationError {
                        // The session is fine; the phone just refused or we stopped this operation.
                    } else {
                        // Transport trouble: start a fresh session next time.
                        self.session?.close()
                        self.session = nil
                        self.entries = [:]
                    }
                    continuation.resume(throwing: error)
                }
            }
        }
    }

    /// Storages, refetched while empty because Android hides them until the phone is unlocked.
    private func currentStorages() throws -> [MTPStorage] {
        if storages.isEmpty, let session { storages = try session.storages() }
        guard !storages.isEmpty else { throw MTPError.locked }
        return storages
    }

    private func storagePath(_ storage: MTPStorage) throws -> String {
        let duplicates = storages.filter { $0.name == storage.name }.count > 1
        return "/" + (duplicates ? "\(storage.name) (\(storage.id))" : storage.name).replacingOccurrences(of: "/", with: "-")
    }

    private func resolve(_ path: String, _ session: MTPSession) throws -> Entry {
        let path = MTPConnection.normalize(path)
        if path == "/" { return Entry(storage: 0, handle: 0, isFolder: true, size: 0) }
        if let entry = entries[path] { return entry }
        _ = try children(of: (path as NSString).deletingLastPathComponent, session)
        guard let entry = entries[path] else { throw MTPError.response(0x2009, operation: 0) }
        return entry
    }

    /// Lists `path`, remembering each child's handle for later operations.
    private func children(of path: String, _ session: MTPSession) throws -> [(file: RemoteFile, entry: Entry)] {
        let path = MTPConnection.normalize(path)
        if path == "/" {
            return try currentStorages().map { storage in
                let child = try storagePath(storage)
                let entry = Entry(storage: storage.id, handle: MTPSession.rootHandle, isFolder: true, size: 0)
                entries[child] = entry
                return (RemoteFile(path: child, name: String(child.dropFirst()), isDirectory: true, size: 0, modified: .distantPast), entry)
            }
        }
        let parent = try resolve(path, session)
        return try session.children(storage: parent.storage, parent: parent.handle).map { object in
            let child = RemoteFile.join(path, object.name)
            let entry = Entry(storage: object.storageID, handle: object.handle, isFolder: object.isFolder, size: object.size)
            entries[child] = entry
            return (RemoteFile(path: child, name: object.name, isDirectory: object.isFolder, size: object.size, modified: object.modified), entry)
        }
    }

    private func childrenOf(_ entry: Entry, _ session: MTPSession) throws -> [MTPObject] {
        try session.children(storage: entry.storage, parent: entry.handle)
    }

    private func forget(_ path: String) {
        let prefix = path + "/"
        entries = entries.filter { $0.key != path && !$0.key.hasPrefix(prefix) }
    }

    private static func normalize(_ path: String) -> String {
        let trimmed = path.count > 1 && path.hasSuffix("/") ? String(path.dropLast()) : path
        return trimmed.isEmpty ? "/" : trimmed
    }

    /// Flattens local files and folders (folders before their contents), skipping symlinks and hidden Finder files.
    private static func localPlan(_ urls: [URL]) -> [(url: URL, isFolder: Bool, size: Int64)] {
        var plan: [(URL, Bool, Int64)] = []
        let keys: [URLResourceKey] = [.isDirectoryKey, .isSymbolicLinkKey, .fileSizeKey]
        func add(_ url: URL) {
            guard let values = try? url.resourceValues(forKeys: Set(keys)), values.isSymbolicLink != true,
                  url.lastPathComponent != ".DS_Store" else { return }
            if values.isDirectory == true {
                plan.append((url, true, 0))
                let contents = (try? FileManager.default.contentsOfDirectory(at: url, includingPropertiesForKeys: keys)) ?? []
                contents.sorted { $0.lastPathComponent < $1.lastPathComponent }.forEach(add)
            } else {
                plan.append((url, false, Int64(values.fileSize ?? 0)))
            }
        }
        urls.forEach(add)
        return plan
    }
}
