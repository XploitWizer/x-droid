import Foundation

/// A way of reaching a phone's files: MTP ("File transfer" mode) or adb (USB debugging).
/// Paths are absolute, `/`-separated display paths; each connection maps them to its own addressing.
protocol PhoneConnection: AnyObject {
    /// Path of the phone's main storage, where browsing starts.
    func home() async throws -> String
    func list(_ path: String) async throws -> [RemoteFile]
    func makeDirectory(_ path: String) async throws
    func remove(_ paths: [String]) async throws
    func rename(_ path: String, to name: String) async throws
    func freeSpace(_ path: String) async -> Int64?
    /// Copies local files/folders into `directory`. Throws `CancellationError` when cancelled.
    func upload(_ urls: [URL], to directory: String, reporter: TransferReporter) async throws
    /// Copies remote files/folders into the local `folder`. Throws `CancellationError` when cancelled.
    func download(_ paths: [String], to folder: URL, reporter: TransferReporter) async throws
    func close()
}

/// Thread-safe progress and cancellation channel between a transfer's worker and its UI row.
final class TransferReporter: @unchecked Sendable {
    private let lock = NSLock()
    private var cancelled = false
    private var cancelHandler: (() -> Void)?
    private var pending: (Double?, String)?
    private var scheduled = false
    /// Receives coalesced updates on the main thread (at most ~10 per second).
    var onUpdate: ((Double?, String) -> Void)?

    var isCancelled: Bool { lock.withLock { cancelled } }

    func cancel() {
        let handler = lock.withLock { cancelled = true; return cancelHandler }
        handler?()
    }

    /// Registers work to interrupt on cancel; runs it immediately if already cancelled.
    func onCancel(_ handler: @escaping () -> Void) {
        let already = lock.withLock { cancelHandler = handler; return cancelled }
        if already { handler() }
    }

    func report(_ fraction: Double?, _ detail: String) {
        let schedule = lock.withLock {
            pending = (fraction, detail)
            defer { scheduled = true }
            return !scheduled
        }
        guard schedule else { return }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.1) { [self] in
            let value = lock.withLock {
                scheduled = false
                defer { pending = nil }
                return pending
            }
            if let value { onUpdate?(value.0, value.1) }
        }
    }
}

/// Files over adb, for phones with USB debugging already enabled.
final class ADBConnection: PhoneConnection {
    let adb: ADB
    let serial: String

    init(adb: ADB, serial: String) {
        self.adb = adb
        self.serial = serial
    }

    func home() async throws -> String { "/sdcard" }

    func list(_ path: String) async throws -> [RemoteFile] {
        try await adb.list(serial, directory: path)
    }

    func makeDirectory(_ path: String) async throws {
        try await adb.makeDirectory(serial, path: path)
    }

    func remove(_ paths: [String]) async throws {
        try await adb.remove(serial, paths: paths)
    }

    func rename(_ path: String, to name: String) async throws {
        try await adb.move(serial, from: path, to: RemoteFile.join((path as NSString).deletingLastPathComponent, name))
    }

    func freeSpace(_ path: String) async -> Int64? {
        await adb.freeSpace(serial, path: path)
    }

    func upload(_ urls: [URL], to directory: String, reporter: TransferReporter) async throws {
        let target = directory.hasSuffix("/") ? directory : directory + "/"
        try await sync(["push"] + urls.map(\.path) + [target], reporter: reporter)
    }

    func download(_ paths: [String], to folder: URL, reporter: TransferReporter) async throws {
        try await sync(["pull"] + paths + [folder.path], reporter: reporter)
    }

    func close() {}

    /// Runs push/pull, translating lines like `[ 42%] /sdcard/DCIM/a.jpg: 80%` into progress.
    private func sync(_ args: [String], reporter: TransferReporter) async throws {
        var lastError: String?
        let status = try await adb.stream(["-s", serial] + args, onStart: { process in
            reporter.onCancel { process.terminate() }
        }, onLine: { line in
            if let match = line.firstMatch(of: #/^\[\s*(\d+)%\]\s*(.*)$/#) {
                var file = String(match.2)
                if let colon = file.range(of: ": ", options: .backwards) { file = String(file[..<colon.lowerBound]) }
                reporter.report((Double(match.1) ?? 0) / 100, (file as NSString).lastPathComponent)
            } else if line.localizedCaseInsensitiveContains("error") || line.localizedCaseInsensitiveContains("failed") {
                lastError = line.replacingOccurrences(of: "adb: error: ", with: "")
            }
        })
        if reporter.isCancelled { throw CancellationError() }
        guard status == 0 else { throw ADBError.failed(lastError ?? "adb exited with code \(status)") }
    }
}
