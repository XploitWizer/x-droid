import Foundation
import Darwin

enum ADBError: LocalizedError {
    case failed(String)

    var errorDescription: String? {
        switch self {
        case .failed(let message): return message
        }
    }
}

struct CommandResult {
    let status: Int32
    let stdout: String
    let stderr: String
}

/// Thin wrapper around the `adb` binary. All calls run off the main thread.
final class ADB: @unchecked Sendable {
    let url: URL

    init(url: URL) {
        self.url = url
    }

    /// Prefers an existing SDK / Homebrew adb so we share its server; falls back to the copy bundled in the app.
    static func locate() -> ADB? {
        let env = ProcessInfo.processInfo.environment
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        var candidates = ["ANDROID_HOME", "ANDROID_SDK_ROOT"].compactMap { env[$0].map { $0 + "/platform-tools/adb" } }
        candidates += [
            home + "/Library/Android/sdk/platform-tools/adb",
            "/opt/homebrew/bin/adb",
            "/usr/local/bin/adb",
        ]
        if let bundled = Bundle.main.url(forResource: "adb", withExtension: nil) {
            candidates.append(bundled.path)
        }
        guard let path = candidates.first(where: { FileManager.default.isExecutableFile(atPath: $0) }) else { return nil }
        return ADB(url: URL(fileURLWithPath: path))
    }

    /// Single-quotes a string for the device's /system/bin/sh.
    static func quote(_ s: String) -> String {
        "'" + s.replacingOccurrences(of: "'", with: "'\\''") + "'"
    }

    // MARK: - Process plumbing

    func run(_ args: [String]) async throws -> CommandResult {
        try await withCheckedThrowingContinuation { continuation in
            DispatchQueue.global(qos: .userInitiated).async {
                let process = Process()
                process.executableURL = self.url
                process.arguments = args
                let out = Pipe(), err = Pipe()
                process.standardOutput = out
                process.standardError = err
                process.standardInput = FileHandle.nullDevice
                do {
                    try process.run()
                } catch {
                    continuation.resume(throwing: error)
                    return
                }
                // Drain both pipes concurrently so a chatty stderr can't deadlock stdout.
                var errData = Data()
                let group = DispatchGroup()
                group.enter()
                DispatchQueue.global().async {
                    errData = err.fileHandleForReading.readDataToEndOfFile()
                    group.leave()
                }
                let outData = out.fileHandleForReading.readDataToEndOfFile()
                group.wait()
                process.waitUntilExit()
                continuation.resume(returning: CommandResult(
                    status: process.terminationStatus,
                    stdout: String(decoding: outData, as: UTF8.self),
                    stderr: String(decoding: errData, as: UTF8.self)))
            }
        }
    }

    /// Runs adb on a pseudo-terminal: adb only prints live push/pull progress when attached to a TTY.
    /// Each `\r`- or `\n`-terminated line (ANSI codes stripped) is passed to `onLine` on a background queue.
    func stream(_ args: [String],
                onStart: @escaping (Process) -> Void,
                onLine: @escaping (String) -> Void) async throws -> Int32 {
        try await withCheckedThrowingContinuation { continuation in
            DispatchQueue.global(qos: .userInitiated).async {
                var master: Int32 = -1, slave: Int32 = -1
                var size = winsize(ws_row: 24, ws_col: 500, ws_xpixel: 0, ws_ypixel: 0)
                guard openpty(&master, &slave, nil, nil, &size) == 0 else {
                    continuation.resume(throwing: ADBError.failed("Could not open a pseudo-terminal"))
                    return
                }
                let process = Process()
                process.executableURL = self.url
                process.arguments = args
                var env = ProcessInfo.processInfo.environment
                env["TERM"] = "xterm"
                process.environment = env
                let slaveHandle = FileHandle(fileDescriptor: slave, closeOnDealloc: false)
                process.standardOutput = slaveHandle
                process.standardError = slaveHandle
                process.standardInput = FileHandle.nullDevice
                do {
                    try process.run()
                } catch {
                    close(master)
                    close(slave)
                    continuation.resume(throwing: error)
                    return
                }
                close(slave)
                onStart(process)

                var pending = Data()
                var chunk = [UInt8](repeating: 0, count: 8192)
                func emit(_ bytes: Data) {
                    let line = String(decoding: bytes, as: UTF8.self)
                        .replacingOccurrences(of: "\u{1B}\\[[0-9;?]*[A-Za-z]", with: "", options: .regularExpression)
                        .trimmingCharacters(in: .whitespaces)
                    if !line.isEmpty { onLine(line) }
                }
                while true {
                    let n = read(master, &chunk, chunk.count)
                    if n < 0 && errno == EINTR { continue }
                    if n <= 0 { break } // EIO once the child closes its side
                    pending.append(contentsOf: chunk[0..<n])
                    while let i = pending.firstIndex(where: { $0 == 0x0A || $0 == 0x0D }) {
                        emit(pending[pending.startIndex..<i])
                        pending.removeSubrange(pending.startIndex...i)
                    }
                }
                if !pending.isEmpty { emit(pending) }
                close(master)
                process.waitUntilExit()
                continuation.resume(returning: process.terminationStatus)
            }
        }
    }

    // MARK: - Commands

    func startServer() async {
        _ = try? await run(["start-server"])
    }

    /// Parses `adb devices -l`, e.g. `R58N12ABC  device usb:1-1 product:x model:Pixel_7 transport_id:1`.
    func devices() async throws -> [(serial: String, state: String, model: String?)] {
        let result = try await run(["devices", "-l"])
        return result.stdout
            .split(separator: "\n")
            .dropFirst() // "List of devices attached"
            .compactMap { line in
                let parts = line.split(separator: " ", omittingEmptySubsequences: true).map(String.init)
                guard parts.count >= 2 else { return nil }
                let model = parts.first { $0.hasPrefix("model:") }.map { $0.dropFirst(6).replacingOccurrences(of: "_", with: " ") }
                return (parts[0], parts[1], model)
            }
    }

    /// Runs a shell command on the device and returns stdout, throwing with stderr on failure.
    @discardableResult
    func shell(_ serial: String, _ command: String) async throws -> String {
        let result = try await run(["-s", serial, "shell", command])
        guard result.status == 0 else {
            let message = (result.stderr.isEmpty ? result.stdout : result.stderr)
                .trimmingCharacters(in: .whitespacesAndNewlines)
            throw ADBError.failed(message.isEmpty ? "Command failed on device" : message)
        }
        return result.stdout
    }

    func list(_ serial: String, directory: String) async throws -> [RemoteFile] {
        let dir = directory.hasSuffix("/") ? directory : directory + "/"
        // %n is last so names containing '|' still parse; -L follows symlinks like /sdcard.
        let command = "find \(ADB.quote(dir)) -mindepth 1 -maxdepth 1 -exec stat -L -c '%F|%s|%Y|%n' {} +"
        let result = try await run(["-s", serial, "shell", command])
        let lines = result.stdout.split(separator: "\n", omittingEmptySubsequences: true)
        if lines.isEmpty && result.status != 0 {
            let message = result.stderr.trimmingCharacters(in: .whitespacesAndNewlines)
            throw ADBError.failed(message.contains("Permission denied")
                ? "Android doesn't allow access to this folder."
                : (message.isEmpty ? "Could not read \(directory)" : message))
        }
        return lines.compactMap { RemoteFile(statLine: String($0), parent: directory) }
    }

    func makeDirectory(_ serial: String, path: String) async throws {
        try await shell(serial, "mkdir -p \(ADB.quote(path))")
    }

    func remove(_ serial: String, paths: [String]) async throws {
        try await shell(serial, "rm -rf " + paths.map(ADB.quote).joined(separator: " "))
    }

    func move(_ serial: String, from: String, to: String) async throws {
        try await shell(serial, "mv -n \(ADB.quote(from)) \(ADB.quote(to))")
    }

    /// Free bytes on the volume holding `path`.
    func freeSpace(_ serial: String, path: String) async -> Int64? {
        guard let out = try? await shell(serial, "df -k \(ADB.quote(path))") else { return nil }
        let rows = out.split(separator: "\n")
        guard rows.count >= 2 else { return nil }
        let cols = rows[1].split(separator: " ", omittingEmptySubsequences: true)
        guard cols.count >= 4, let kb = Int64(cols[3]) else { return nil }
        return kb * 1024
    }
}
