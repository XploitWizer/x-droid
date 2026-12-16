import AppKit
import Foundation

@Observable
@MainActor
final class AppModel {
    static let shared = AppModel()

    /// Shortcuts relative to the phone's main storage.
    static let places: [(name: String, path: String, icon: String)] = [
        ("Internal Storage", "", "internaldrive"),
        ("Download", "Download", "arrow.down.circle"),
        ("Camera", "DCIM/Camera", "camera"),
        ("Pictures", "Pictures", "photo.on.rectangle"),
        ("Movies", "Movies", "film"),
        ("Music", "Music", "music.note"),
        ("Documents", "Documents", "doc.on.doc"),
    ]

    private(set) var adb: ADB?
    private(set) var devices: [Device] = []
    private(set) var hasPolled = false
    private var connections: [String: PhoneConnection] = [:]
    var selectedDeviceID: String? {
        didSet {
            guard selectedDeviceID != oldValue else { return }
            Task { await openSelectedDevice() }
        }
    }

    /// Main storage path of the selected phone, once it's reachable.
    private(set) var home: String?
    private(set) var path = "/"
    private(set) var backStack: [String] = []
    private(set) var forwardStack: [String] = []
    private(set) var files: [RemoteFile] = []
    private(set) var isLoading = false
    private(set) var freeSpace: Int64?
    /// Why the current folder couldn't be shown (phone locked, busy, no permission…); retried automatically.
    private(set) var loadError: String?
    var errorMessage: String?
    var transfers: [Transfer] = []

    var showHidden = UserDefaults.standard.bool(forKey: "showHidden") {
        didSet { UserDefaults.standard.set(showHidden, forKey: "showHidden") }
    }

    var selectedDevice: Device? { devices.first { $0.id == selectedDeviceID } }
    var connection: PhoneConnection? { selectedDevice.flatMap { $0.isReady ? connections[$0.id] : nil } }
    var visibleFiles: [RemoteFile] { showHidden ? files : files.filter { !$0.isHidden } }

    func placePath(_ relative: String) -> String? {
        home.map { relative.isEmpty ? $0 : RemoteFile.join($0, relative) }
    }

    // MARK: - Devices

    private var started = false

    func start() {
        guard !started else { return }
        started = true
        adb = ADB.locate()
        Task {
            await adb?.startServer()
            while true {
                await pollDevices()
                try? await Task.sleep(for: .seconds(2))
            }
        }
    }

    private func pollDevices() async {
        let adbDevices = (try? await adb?.devices()) ?? []
        let mtpDevices = MTPDeviceInfo.scan()
        let adbReady = Set(adbDevices.filter { $0.state == "device" }.map(\.serial))
        let mtpSerials = Set(mtpDevices.compactMap(\.serial))

        // A phone with USB debugging authorized is shown once, via adb; otherwise via MTP.
        var found = mtpDevices
            .filter { !adbReady.contains($0.serial ?? "") }
            .map { Device(transport: .mtp($0), name: $0.name) }
        found += adbDevices
            .filter { $0.state == "device" || !mtpSerials.contains($0.serial) }
            .map { Device(transport: .adb(serial: $0.serial, state: $0.state), name: $0.model ?? $0.serial) }
        hasPolled = true
        if found != devices { devices = found }

        for device in found where device.isReady && connections[device.id] == nil {
            switch device.transport {
            case .mtp(let info): connections[device.id] = MTPConnection(device: info)
            case .adb(let serial, _): if let adb { connections[device.id] = ADBConnection(adb: adb, serial: serial) }
            }
        }
        for (id, connection) in connections where !found.contains(where: { $0.id == id && $0.isReady }) {
            connection.close()
            connections[id] = nil
        }

        if selectedDeviceID == nil || selectedDevice == nil {
            selectedDeviceID = (found.first(where: \.isReady) ?? found.first)?.id
        } else if connection != nil, !isLoading, home == nil || loadError != nil {
            // Phone just became reachable (unlocked, authorized, freed by another app): try again.
            if home == nil { await openSelectedDevice() } else { await reload() }
        }
    }

    private func openSelectedDevice() async {
        backStack = []
        forwardStack = []
        files = []
        home = nil
        freeSpace = nil
        loadError = nil
        guard let connection else { return }
        isLoading = true
        do {
            let home = try await connection.home()
            guard connection === self.connection else { return }
            self.home = home
            path = home
            isLoading = false
            await reload()
        } catch {
            isLoading = false
            loadError = error.localizedDescription
        }
    }

    // MARK: - Navigation

    func navigate(to newPath: String) {
        guard newPath != path else {
            Task { await reload() }
            return
        }
        backStack.append(path)
        forwardStack = []
        path = newPath
        Task { await reload() }
    }

    func goBack() {
        guard let previous = backStack.popLast() else { return }
        forwardStack.append(path)
        path = previous
        Task { await reload() }
    }

    func goForward() {
        guard let next = forwardStack.popLast() else { return }
        backStack.append(path)
        path = next
        Task { await reload() }
    }

    func goUp() {
        guard path != "/" else { return }
        let parent = (path as NSString).deletingLastPathComponent
        navigate(to: parent.isEmpty ? "/" : parent)
    }

    func reload() async {
        guard let connection, home != nil else { files = []; return }
        let requested = path
        isLoading = true
        defer { isLoading = false }
        do {
            let listing = try await connection.list(requested)
            guard requested == path, connection === self.connection else { return }
            files = listing
            loadError = nil
        } catch {
            guard requested == path, connection === self.connection else { return }
            files = []
            loadError = error.localizedDescription
        }
        freeSpace = await connection.freeSpace(requested)
    }

    // MARK: - File operations

    func open(_ file: RemoteFile) {
        if file.isDirectory {
            navigate(to: file.path)
        } else {
            let dir = AppModel.makeTemporaryDirectory()
            download([file], to: dir) {
                NSWorkspace.shared.open(dir.appendingPathComponent(file.name))
            }
        }
    }

    func newFolder(named name: String) {
        guard isValidName(name) else { return }
        let target = RemoteFile.join(path, name)
        perform { try await $0.makeDirectory(target) }
    }

    func rename(_ file: RemoteFile, to name: String) {
        guard name != file.name, isValidName(name) else { return }
        perform { try await $0.rename(file.path, to: name) }
    }

    func delete(_ items: [RemoteFile]) {
        guard !items.isEmpty else { return }
        perform { try await $0.remove(items.map(\.path)) }
    }

    /// Android's shared storage rejects FAT-style reserved characters, so catch them up front.
    private func isValidName(_ name: String) -> Bool {
        guard !name.isEmpty else { return false }
        guard name.rangeOfCharacter(from: CharacterSet(charactersIn: "/\\\"*:<>?|")) == nil else {
            errorMessage = "Android storage doesn't allow these characters in names: / \\ \" * : < > ? |"
            return false
        }
        return true
    }

    private func perform(_ operation: @escaping (PhoneConnection) async throws -> Void) {
        guard let connection else { return }
        Task {
            do { try await operation(connection) } catch { errorMessage = error.localizedDescription }
            await reload()
        }
    }

    // MARK: - Transfers

    /// Copies local files/folders into `directory` (defaults to the folder being browsed).
    func upload(_ urls: [URL], to directory: String? = nil) {
        let urls = urls.filter { $0.isFileURL && !$0.path.hasPrefix(AppModel.temporaryRoot.path) }
        guard !urls.isEmpty else { return }
        let destination = directory ?? path
        let title = urls.count == 1 ? urls[0].lastPathComponent : "\(urls.count) items"
        runTransfer(.upload, title: "\(title) → \((destination as NSString).lastPathComponent)", completion: {
            if destination == self.path { Task { await self.reload() } }
        }) { connection, reporter in
            try await connection.upload(urls, to: destination, reporter: reporter)
        }
    }

    /// Entry point for Finder's "Send to Android" service and Dock-icon drops, which may arrive
    /// before the phone has been found.
    func quickSend(_ urls: [URL]) {
        Task {
            for _ in 0..<40 where home == nil {
                try? await Task.sleep(for: .milliseconds(250))
            }
            guard home != nil else {
                errorMessage = "Connect your Android phone, unlock it, and choose “File transfer” in its USB notification."
                return
            }
            var folder = UserDefaults.standard.string(forKey: "quickSendFolder") ?? "Download"
            folder = folder.replacingOccurrences(of: "/sdcard/", with: "").trimmingCharacters(in: CharacterSet(charactersIn: "/"))
            upload(urls, to: placePath(folder.isEmpty ? "Download" : folder))
        }
    }

    func download(_ items: [RemoteFile], to folder: URL, completion: (() -> Void)? = nil) {
        guard !items.isEmpty else { return }
        let title = items.count == 1 ? items[0].name : "\(items.count) items"
        runTransfer(.download, title: "\(title) → \(folder.lastPathComponent)", completion: completion) { connection, reporter in
            try await connection.download(items.map(\.path), to: folder, reporter: reporter)
        }
    }

    func downloadToDefaultFolder(_ items: [RemoteFile]) {
        let folder = AppModel.downloadFolder
        download(items, to: folder) {
            NSWorkspace.shared.activateFileViewerSelecting(items.map { folder.appendingPathComponent($0.name) })
        }
    }

    func clearFinishedTransfers() {
        transfers.removeAll { $0.state != .running }
    }

    private func runTransfer(_ direction: Transfer.Direction, title: String, completion: (() -> Void)?,
                             work: @escaping (PhoneConnection, TransferReporter) async throws -> Void) {
        guard let connection else {
            errorMessage = "Connect your Android phone, unlock it, and choose “File transfer” in its USB notification."
            return
        }
        let transfer = Transfer(direction: direction, title: title)
        transfers.insert(transfer, at: 0)
        Task {
            do {
                try await work(connection, transfer.reporter)
                transfer.finish(nil)
                completion?()
            } catch {
                transfer.finish(error)
            }
        }
    }

    // MARK: - Local folders

    static var downloadFolder: URL {
        if let custom = UserDefaults.standard.string(forKey: "downloadFolder"), !custom.isEmpty {
            return URL(fileURLWithPath: (custom as NSString).expandingTildeInPath)
        }
        return FileManager.default.urls(for: .downloadsDirectory, in: .userDomainMask)[0]
    }

    nonisolated static let temporaryRoot = FileManager.default.temporaryDirectory.appendingPathComponent("XDroid")

    nonisolated static func makeTemporaryDirectory() -> URL {
        let dir = temporaryRoot.appendingPathComponent(UUID().uuidString)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }
}
