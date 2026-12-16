import Foundation
import SwiftUI
import UniformTypeIdentifiers

/// A phone in the sidebar, reachable over MTP ("File transfer" mode) or adb (USB debugging).
struct Device: Identifiable, Hashable {
    enum Transport: Hashable {
        case mtp(MTPDeviceInfo)
        case adb(serial: String, state: String)
    }

    let transport: Transport
    let name: String

    var id: String {
        switch transport {
        case .mtp(let info): return "mtp-\(info.registryID)"
        case .adb(let serial, _): return "adb-\(serial)"
        }
    }

    var isReady: Bool {
        switch transport {
        case .mtp: return true
        case .adb(_, let state): return state == "device"
        }
    }

    var statusText: String {
        switch transport {
        case .mtp: return "USB · File transfer"
        case .adb(_, "device"): return "USB debugging"
        case .adb(_, "unauthorized"): return "Tap “Allow” on your phone"
        case .adb(_, "offline"): return "Offline — reconnect the cable"
        case .adb(_, let state): return state.capitalized
        }
    }
}

struct RemoteFile: Identifiable, Hashable {
    let path: String
    let name: String
    let isDirectory: Bool
    let size: Int64
    let modified: Date

    var id: String { path }
    var isHidden: Bool { name.hasPrefix(".") }

    var icon: String {
        if isDirectory { return "folder.fill" }
        guard let type = UTType(filenameExtension: (name as NSString).pathExtension) else { return "doc" }
        if type.conforms(to: .image) { return "photo" }
        if type.conforms(to: .movie) { return "film" }
        if type.conforms(to: .audio) { return "music.note" }
        if type.conforms(to: .pdf) { return "doc.richtext" }
        if type.conforms(to: .archive) { return "doc.zipper" }
        if type.conforms(to: .text) { return "doc.text" }
        return "doc"
    }

    init(path: String, name: String, isDirectory: Bool, size: Int64, modified: Date) {
        self.path = path
        self.name = name
        self.isDirectory = isDirectory
        self.size = size
        self.modified = modified
    }

    /// Parses `%F|%s|%Y|%n` output from toybox `stat`.
    init?(statLine line: String, parent: String) {
        let parts = line.split(separator: "|", maxSplits: 3, omittingEmptySubsequences: false)
        guard parts.count == 4 else { return nil }
        let name = (String(parts[3]) as NSString).lastPathComponent
        guard !name.isEmpty, name != ".", name != ".." else { return nil }
        self.init(path: RemoteFile.join(parent, name), name: name, isDirectory: parts[0] == "directory",
                  size: Int64(parts[1]) ?? 0, modified: Date(timeIntervalSince1970: TimeInterval(parts[2]) ?? 0))
    }

    static func join(_ dir: String, _ name: String) -> String {
        dir.hasSuffix("/") ? dir + name : dir + "/" + name
    }
}

@Observable
@MainActor
final class Transfer: Identifiable {
    enum Direction { case upload, download }
    enum State: Equatable { case running, done, failed(String), cancelled }

    let id = UUID()
    let direction: Direction
    let title: String
    var progress: Double?
    var detail = ""
    var state: State = .running
    @ObservationIgnored let reporter = TransferReporter()

    init(direction: Direction, title: String) {
        self.direction = direction
        self.title = title
        reporter.onUpdate = { [weak self] fraction, detail in
            MainActor.assumeIsolated {
                guard let self, self.state == .running else { return }
                self.progress = fraction
                if !detail.isEmpty { self.detail = detail }
            }
        }
    }

    func cancel() {
        reporter.cancel()
    }

    func finish(_ error: Error?) {
        if reporter.isCancelled || error is CancellationError {
            state = .cancelled
        } else if let error {
            state = .failed(error.localizedDescription)
        } else {
            state = .done
            progress = 1
        }
    }
}

/// A row dragged out of the browser. The file is copied from the phone only when it's dropped.
struct DraggedRemoteFile: Transferable {
    let file: RemoteFile
    let connection: PhoneConnection

    static var transferRepresentation: some TransferRepresentation {
        FileRepresentation(exportedContentType: .folder) { try await $0.pull() }
            .exportingCondition { $0.file.isDirectory }
            .suggestedFileName { $0.file.name }
        FileRepresentation(exportedContentType: .data) { try await $0.pull() }
            .exportingCondition { !$0.file.isDirectory }
            .suggestedFileName { $0.file.name }
    }

    private func pull() async throws -> SentTransferredFile {
        let dir = AppModel.makeTemporaryDirectory()
        try await connection.download([file.path], to: dir, reporter: TransferReporter())
        return SentTransferredFile(dir.appendingPathComponent(file.name))
    }
}
