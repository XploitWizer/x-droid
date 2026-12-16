import Foundation
import IOKit
import IOUSBHost

// Media Transfer Protocol over IOUSBHost: the "File transfer" USB mode every Android phone supports,
// no USB debugging required. Spec: USB-IF "MTP v1.1", built on PTP (ISO 15740) containers.

enum MTPError: LocalizedError {
    case disconnected
    case busy
    case locked
    case protocolError(String)
    case response(UInt16, operation: UInt16)

    /// Errors after which the open session is still in a known-good state.
    var keepsSession: Bool {
        switch self {
        case .locked, .response: return true
        default: return false
        }
    }

    var errorDescription: String? {
        switch self {
        case .disconnected: return "The phone was disconnected."
        case .busy: return "Another app is using the phone. Quit Image Capture, Photos, Android File Transfer, OpenMTP or Smart Switch and try again."
        case .locked: return "Unlock your phone to see its files."
        case .protocolError(let message): return message
        case .response(let code, let op):
            switch code {
            case 0x2009: return "That item no longer exists on the phone."
            case 0x200C: return "The phone is out of storage space."
            case 0x200D, 0x200E: return "The phone doesn't allow changing this item."
            case 0x2019: return "The phone is busy. Try again in a moment."
            case 0x201D: return "The phone rejected this name."
            default: return String(format: "The phone reported an error (0x%04X) for operation 0x%04X.", code, op)
            }
        }
    }
}

/// An MTP interface found on the USB bus.
struct MTPDeviceInfo: Hashable {
    let registryID: UInt64
    let name: String
    let serial: String?

    /// Lists every connected device exposing a Still Image / PTP class interface (Android "File transfer" or "PTP" mode).
    static func scan() -> [MTPDeviceInfo] {
        let matching = IOServiceMatching("IOUSBHostInterface") as NSMutableDictionary
        matching["bInterfaceClass"] = 6
        matching["bInterfaceSubClass"] = 1
        matching["bInterfaceProtocol"] = 1
        var iterator: io_iterator_t = 0
        guard IOServiceGetMatchingServices(kIOMainPortDefault, matching, &iterator) == KERN_SUCCESS else { return [] }
        defer { IOObjectRelease(iterator) }
        var result: [MTPDeviceInfo] = []
        while case let service = IOIteratorNext(iterator), service != 0 {
            defer { IOObjectRelease(service) }
            var id: UInt64 = 0
            IORegistryEntryGetRegistryEntryID(service, &id)
            func property(_ key: String) -> String? {
                IORegistryEntrySearchCFProperty(service, kIOServicePlane, key as CFString, kCFAllocatorDefault,
                                                IOOptionBits(kIORegistryIterateRecursively | kIORegistryIterateParents)) as? String
            }
            let product = property("USB Product Name") ?? "Android Phone"
            let vendor = property("USB Vendor Name")
            let name = vendor.map { product.hasPrefix($0) ? product : "\($0) \(product)" } ?? product
            result.append(MTPDeviceInfo(registryID: id, name: name, serial: property("USB Serial Number") ?? property("kUSBSerialNumberString")))
        }
        return result
    }
}

struct MTPObject {
    let handle: UInt32
    let storageID: UInt32
    let name: String
    let isFolder: Bool
    let size: Int64
    let modified: Date
}

struct MTPStorage {
    let id: UInt32
    let name: String
    let freeBytes: Int64
}

/// A claimed MTP interface with an open session. Not thread-safe: use from one serial queue.
final class MTPSession {
    static let rootHandle: UInt32 = 0xFFFF_FFFF
    private static let bufferSize = 1 << 20
    private static let timeout: TimeInterval = 120

    private enum Op {
        static let getDeviceInfo: UInt16 = 0x1001
        static let openSession: UInt16 = 0x1002
        static let closeSession: UInt16 = 0x1003
        static let getStorageIDs: UInt16 = 0x1004
        static let getStorageInfo: UInt16 = 0x1005
        static let getObjectHandles: UInt16 = 0x1007
        static let getObjectInfo: UInt16 = 0x1008
        static let getObject: UInt16 = 0x1009
        static let deleteObject: UInt16 = 0x100B
        static let sendObjectInfo: UInt16 = 0x100C
        static let sendObject: UInt16 = 0x100D
        static let getObjectPropValue: UInt16 = 0x9803
        static let setObjectPropValue: UInt16 = 0x9804
        static let getObjectPropList: UInt16 = 0x9805
    }

    private enum Prop {
        static let storageID: UInt16 = 0xDC01
        static let objectFormat: UInt16 = 0xDC02
        static let objectSize: UInt16 = 0xDC04
        static let fileName: UInt16 = 0xDC07
        static let dateModified: UInt16 = 0xDC09
    }

    private static let folderFormat: UInt16 = 0x3001
    private static let responseOK: UInt16 = 0x2001
    private static let sessionAlreadyOpen: UInt16 = 0x201E

    private let interface: IOUSBHostInterface
    private let bulkIn: IOUSBHostPipe
    private let bulkOut: IOUSBHostPipe
    private let maxPacket: Int
    private let inBuffer: NSMutableData
    private var transactionID: UInt32 = 0
    private(set) var operations: Set<UInt16> = []
    private(set) var model = ""

    init(registryID: UInt64) throws {
        let service = IOServiceGetMatchingService(kIOMainPortDefault, IORegistryEntryIDMatching(registryID))
        guard service != 0 else { throw MTPError.disconnected }
        defer { IOObjectRelease(service) }
        do {
            interface = try IOUSBHostInterface(__ioService: service, options: [], queue: nil, interestHandler: nil)
        } catch let error as NSError {
            throw error.code == Int(kIOReturnExclusiveAccess) ? MTPError.busy : error
        }

        var inAddress: Int?, outAddress: Int?, packet = 512
        let config = interface.configurationDescriptor
        var endpoint = IOUSBGetNextEndpointDescriptor(config, interface.interfaceDescriptor, nil)
        while let ep = endpoint {
            if ep.pointee.bmAttributes & 0x03 == 0x02 { // bulk
                let address = Int(ep.pointee.bEndpointAddress)
                if address & 0x80 != 0 { inAddress = address } else { outAddress = address }
                packet = Int(ep.pointee.wMaxPacketSize & 0x7FF)
            }
            endpoint = IOUSBGetNextEndpointDescriptor(config, interface.interfaceDescriptor,
                                                      UnsafeRawPointer(ep).assumingMemoryBound(to: IOUSBDescriptorHeader.self))
        }
        guard let inAddress, let outAddress else {
            interface.destroy()
            throw MTPError.protocolError("The phone's MTP interface has no bulk endpoints.")
        }
        bulkIn = try interface.copyPipe(withAddress: inAddress)
        bulkOut = try interface.copyPipe(withAddress: outAddress)
        maxPacket = packet
        inBuffer = try interface.ioData(withCapacity: MTPSession.bufferSize)
        precondition(inBuffer.length == MTPSession.bufferSize)

        do {
            try transaction(Op.openSession, [1])
        } catch MTPError.response(MTPSession.sessionAlreadyOpen, _) {
            // A previous run left the session open; it's usable as-is.
        }
        let info = try receive(Op.getDeviceInfo)
        var reader = MTPReader(info)
        _ = reader.u16(); _ = reader.u32(); _ = reader.u16(); _ = reader.string(); _ = reader.u16()
        operations = Set(reader.u16Array())
        _ = reader.u16Array(); _ = reader.u16Array(); _ = reader.u16Array(); _ = reader.u16Array()
        let manufacturer = reader.string()
        model = reader.string()
        if !manufacturer.isEmpty && !model.hasPrefix(manufacturer) { model = manufacturer + " " + model }
    }

    func close() {
        _ = try? transaction(Op.closeSession)
        interface.destroy()
    }

    // MARK: - Operations

    func storages() throws -> [MTPStorage] {
        var reader = MTPReader(try receive(Op.getStorageIDs))
        // IDs whose low 16 bits are 0 are unmounted / not yet unlocked.
        let ids = reader.u32Array().filter { $0 & 0xFFFF != 0 }
        return try ids.map { id in
            var info = MTPReader(try receive(Op.getStorageInfo, [id]))
            _ = info.u16(); _ = info.u16(); _ = info.u16(); _ = info.u64()
            let free = info.u64()
            _ = info.u32()
            let description = info.string()
            return MTPStorage(id: id, name: description.isEmpty ? "Storage" : description, freeBytes: Int64(bitPattern: free))
        }
    }

    func children(storage: UInt32, parent: UInt32) throws -> [MTPObject] {
        // One round trip for the whole folder when the phone supports it (Android does), else one per item.
        if parent != MTPSession.rootHandle, operations.contains(Op.getObjectPropList),
           let objects = try? propertyList(parent: parent) {
            return objects
        }
        var reader = MTPReader(try receive(Op.getObjectHandles, [storage, 0, parent]))
        return reader.u32Array().compactMap { try? objectInfo($0) }
    }

    func objectInfo(_ handle: UInt32) throws -> MTPObject {
        var r = MTPReader(try receive(Op.getObjectInfo, [handle]))
        let storage = r.u32()
        let format = r.u16()
        _ = r.u16()
        var size = Int64(r.u32())
        _ = r.u16()                    // ThumbFormat
        for _ in 0..<7 { _ = r.u32() } // thumb size/width/height, image width/height/depth, parent
        _ = r.u16(); _ = r.u32(); _ = r.u32() // association type/desc, sequence number
        let name = r.string()
        _ = r.string()
        let modified = MTPReader.date(r.string())
        if size == 0xFFFF_FFFF, let big = try? objectSize(handle) { size = big }
        return MTPObject(handle: handle, storageID: storage, name: name, isFolder: format == MTPSession.folderFormat,
                         size: size, modified: modified)
    }

    private func objectSize(_ handle: UInt32) throws -> Int64 {
        var r = MTPReader(try receive(Op.getObjectPropValue, [handle, UInt32(Prop.objectSize)]))
        return Int64(bitPattern: r.u64())
    }

    private func propertyList(parent: UInt32) throws -> [MTPObject] {
        var r = MTPReader(try receive(Op.getObjectPropList, [parent, 0, 0xFFFF_FFFF, 0, 1]))
        struct Partial { var storage: UInt32 = 0, format: UInt16 = 0, size: Int64 = 0, name = "", modified = Date(timeIntervalSince1970: 0) }
        var order: [UInt32] = []
        var objects: [UInt32: Partial] = [:]
        let count = r.u32()
        for _ in 0..<count {
            let handle = r.u32()
            let prop = r.u16()
            let type = r.u16()
            if objects[handle] == nil { order.append(handle); objects[handle] = Partial() }
            switch (prop, type) {
            case (Prop.storageID, _): objects[handle]!.storage = UInt32(truncatingIfNeeded: r.value(type))
            case (Prop.objectFormat, _): objects[handle]!.format = UInt16(truncatingIfNeeded: r.value(type))
            case (Prop.objectSize, _): objects[handle]!.size = Int64(truncatingIfNeeded: r.value(type))
            case (Prop.fileName, 0xFFFF): objects[handle]!.name = r.string()
            case (Prop.dateModified, 0xFFFF): objects[handle]!.modified = MTPReader.date(r.string())
            default: r.skip(type)
            }
            guard r.ok else { throw MTPError.protocolError("Malformed property list") }
        }
        return order.compactMap { handle in
            // Android includes the parent itself alongside its children.
            guard handle != parent, let o = objects[handle], !o.name.isEmpty else { return nil }
            return MTPObject(handle: handle, storageID: o.storage, name: o.name, isFolder: o.format == MTPSession.folderFormat,
                             size: o.size, modified: o.modified)
        }
    }

    func createFolder(named name: String, storage: UInt32, parent: UInt32) throws -> UInt32 {
        let response = try transaction(Op.sendObjectInfo, [storage, parent],
                                       send: .bytes(MTPSession.objectInfoDataset(name: name, size: 0, folder: true)))
        guard response.count >= 3 else { throw MTPError.protocolError("The phone didn't return the new folder") }
        return response[2]
    }

    /// Sends one file; `progress` gets cumulative bytes and returns false to cancel.
    func upload(_ file: URL, as name: String, storage: UInt32, parent: UInt32, progress: @escaping (Int64) -> Bool) throws {
        let size = (try FileManager.default.attributesOfItem(atPath: file.path)[.size] as? NSNumber)?.int64Value ?? 0
        try transaction(Op.sendObjectInfo, [storage, parent],
                        send: .bytes(MTPSession.objectInfoDataset(name: name, size: size, folder: false)))
        let handle = try FileHandle(forReadingFrom: file)
        defer { try? handle.close() }
        try transaction(Op.sendObject, send: .file(handle, size, progress))
    }

    /// Streams an object into `destination`; `progress` gets cumulative bytes and returns false to cancel.
    func download(_ handle: UInt32, to destination: URL, progress: @escaping (Int64) -> Bool) throws {
        FileManager.default.createFile(atPath: destination.path, contents: nil)
        let file = try FileHandle(forWritingTo: destination)
        defer { try? file.close() }
        var written: Int64 = 0
        try transaction(Op.getObject, [handle], receive: { chunk in
            try file.write(contentsOf: chunk)
            written += Int64(chunk.count)
            return progress(written)
        })
    }

    func delete(_ handle: UInt32) throws {
        try transaction(Op.deleteObject, [handle, 0])
    }

    func rename(_ handle: UInt32, to name: String) throws {
        var w = MTPWriter()
        w.string(name)
        try transaction(Op.setObjectPropValue, [handle, UInt32(Prop.fileName)], send: .bytes(w.data))
    }

    private static func objectInfoDataset(name: String, size: Int64, folder: Bool) -> Data {
        var w = MTPWriter()
        w.u32(0)                                        // StorageID (taken from the operation parameters)
        w.u16(folder ? folderFormat : 0x3000)           // ObjectFormat: Association or Undefined
        w.u16(0)                                        // ProtectionStatus
        w.u32(size > 0xFFFF_FFFE ? 0xFFFF_FFFF : UInt32(size))
        w.u16(0); w.u32(0); w.u32(0); w.u32(0)          // Thumb format, size, width, height
        w.u32(0); w.u32(0); w.u32(0)                    // Image width, height, bit depth
        w.u32(0)                                        // ParentObject (from parameters)
        w.u16(folder ? 1 : 0)                           // AssociationType: GenericFolder
        w.u32(0); w.u32(0)                              // AssociationDesc, SequenceNumber
        w.string(name)
        w.string(""); w.string(MTPWriter.dateString(Date())); w.string("")
        return w.data
    }

    // MARK: - Transport

    private enum Outgoing {
        case bytes(Data)
        case file(FileHandle, Int64, (Int64) -> Bool)
    }

    private func receive(_ code: UInt16, _ params: [UInt32] = []) throws -> Data {
        var data = Data()
        try transaction(code, params, receive: { data.append($0); return true })
        return data
    }

    /// Runs one command / data / response exchange and returns the response parameters.
    @discardableResult
    private func transaction(_ code: UInt16, _ params: [UInt32] = [], send: Outgoing? = nil,
                             receive: ((Data) throws -> Bool)? = nil) throws -> [UInt32] {
        transactionID &+= 1
        var command = MTPWriter()
        command.u32(UInt32(12 + params.count * 4)); command.u16(1); command.u16(code); command.u32(transactionID)
        params.forEach { command.u32($0) }
        try write(command.data)

        if let send {
            try sendData(send, code: code)
        }

        var first = try readNonEmpty()
        if MTPReader.containerType(first) == 2 {
            try receiveData(first, sink: receive)
            first = try readNonEmpty()
        }
        guard MTPReader.containerType(first) == 3 else { throw MTPError.protocolError("Unexpected reply from phone") }
        var r = MTPReader(first)
        let length = Int(r.u32()); _ = r.u16()
        let responseCode = r.u16(); _ = r.u32()
        var responseParams: [UInt32] = []
        while responseParams.count < (length - 12) / 4 { responseParams.append(r.u32()) }
        guard responseCode == MTPSession.responseOK else { throw MTPError.response(responseCode, operation: code) }
        return responseParams
    }

    private func sendData(_ outgoing: Outgoing, code: UInt16) throws {
        let payloadSize: Int64
        switch outgoing {
        case .bytes(let d): payloadSize = Int64(d.count)
        case .file(_, let size, _): payloadSize = size
        }
        let total = 12 + payloadSize
        var header = MTPWriter()
        header.u32(total > 0xFFFF_FFFF ? 0xFFFF_FFFF : UInt32(total)); header.u16(2); header.u16(code); header.u32(transactionID)

        switch outgoing {
        case .bytes(let d):
            try write(header.data + d)
        case .file(let handle, _, let progress):
            var chunk = header.data
            var sent: Int64 = 0
            while true {
                let room = MTPSession.bufferSize - chunk.count
                if let more = try handle.read(upToCount: room), !more.isEmpty {
                    chunk.append(more)
                    sent += Int64(more.count)
                }
                if chunk.isEmpty { break }
                try write(chunk)
                let finished = chunk.count < MTPSession.bufferSize
                chunk = Data()
                if !progress(sent) { try abortTransfer(); throw CancellationError() }
                if finished { break }
            }
        }
        if total % Int64(maxPacket) == 0 { try write(Data()) } // zero-length packet ends a packet-aligned transfer
    }

    private func receiveData(_ first: Data, sink: ((Data) throws -> Bool)?) throws {
        let declared = Int64(MTPReader(first).peekU32())
        var received = Int64(first.count)
        var lastRead = first.count
        if first.count > 12, try sink?(first.subdata(in: 12..<first.count)) == false {
            try abortTransfer(); throw CancellationError()
        }
        // Continue until the declared length arrives, or (for >4 GB objects) a short packet ends the phase.
        while declared == 0xFFFF_FFFF ? (lastRead > 0 && lastRead % maxPacket == 0) : received < declared {
            let n = try read()
            if n == 0 && declared == 0xFFFF_FFFF { break }
            received += Int64(n)
            lastRead = n
            if n > 0, try sink?(Data(bytes: inBuffer.bytes, count: n)) == false {
                try abortTransfer(); throw CancellationError()
            }
        }
    }

    /// Still Image class "Cancel Request", then wait for the phone to settle so the session stays usable.
    private func abortTransfer() throws {
        let data = NSMutableData(length: 6)!
        var w = MTPWriter(); w.u16(0x4001); w.u32(transactionID)
        data.replaceBytes(in: NSRange(location: 0, length: 6), withBytes: (w.data as NSData).bytes)
        let request = IOUSBDeviceRequest(bmRequestType: 0x21, bRequest: 0x64, wValue: 0,
                                         wIndex: UInt16(interface.interfaceDescriptor.pointee.bInterfaceNumber), wLength: 6)
        _ = try? interface.__send(request, data: data, bytesTransferred: nil, completionTimeout: 5)
        _ = try? bulkIn.__abort(with: .synchronous)
        _ = try? bulkOut.__abort(with: .synchronous)
        _ = try? bulkIn.clearStall()
        _ = try? bulkOut.clearStall()
        let status = NSMutableData(length: 20)!
        let statusRequest = IOUSBDeviceRequest(bmRequestType: 0xA1, bRequest: 0x67, wValue: 0,
                                               wIndex: request.wIndex, wLength: 20)
        for _ in 0..<50 {
            var n = 0
            if (try? interface.__send(statusRequest, data: status, bytesTransferred: &n, completionTimeout: 2)) != nil,
               n >= 4, MTPReader(status as Data).u16(at: 2) == MTPSession.responseOK {
                return
            }
            Thread.sleep(forTimeInterval: 0.1)
        }
    }

    private func write(_ data: Data) throws {
        let buffer = NSMutableData(data: data)
        do {
            try bulkOut.__sendIORequest(with: buffer, bytesTransferred: nil, completionTimeout: MTPSession.timeout)
        } catch {
            throw MTPSession.map(error)
        }
    }

    private func read() throws -> Int {
        var n = 0
        do {
            try bulkIn.__sendIORequest(with: inBuffer, bytesTransferred: &n, completionTimeout: MTPSession.timeout)
        } catch {
            throw MTPSession.map(error)
        }
        return n
    }

    /// Reads the next container, skipping a zero-length packet left over from the previous data phase.
    private func readNonEmpty() throws -> Data {
        for _ in 0..<3 {
            let n = try read()
            if n >= 12 { return Data(bytes: inBuffer.bytes, count: n) }
        }
        throw MTPError.protocolError("The phone stopped responding.")
    }

    private static func map(_ error: Error) -> Error {
        let code = (error as NSError).code
        if code == Int(kIOReturnNoDevice) || code == Int(kIOReturnNotResponding) || code == Int(kIOReturnAborted) {
            return MTPError.disconnected
        }
        return error
    }
}

// MARK: - Little-endian PTP encoding

struct MTPWriter {
    var data = Data()

    mutating func u16(_ v: UInt16) { withUnsafeBytes(of: v.littleEndian) { data.append(contentsOf: $0) } }
    mutating func u32(_ v: UInt32) { withUnsafeBytes(of: v.littleEndian) { data.append(contentsOf: $0) } }

    /// PTP string: UInt8 character count including the terminator, then UTF-16LE.
    mutating func string(_ s: String) {
        let units = Array(s.utf16.prefix(254))
        guard !units.isEmpty else { data.append(0); return }
        data.append(UInt8(units.count + 1))
        units.forEach { u16($0) }
        u16(0)
    }

    static func dateString(_ date: Date) -> String {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.dateFormat = "yyyyMMdd'T'HHmmss"
        return f.string(from: date)
    }
}

struct MTPReader {
    private let bytes: [UInt8]
    private var offset = 0
    private(set) var ok = true

    init(_ data: Data) { bytes = [UInt8](data) }

    static func containerType(_ data: Data) -> UInt16 {
        MTPReader(data).u16(at: 4)
    }

    func u16(at index: Int) -> UInt16 {
        guard index + 2 <= bytes.count else { return 0 }
        return UInt16(bytes[index]) | UInt16(bytes[index + 1]) << 8
    }

    func peekU32() -> UInt32 {
        var copy = self
        return copy.u32()
    }

    private mutating func take(_ n: Int) -> ArraySlice<UInt8>? {
        guard offset + n <= bytes.count else { ok = false; offset = bytes.count; return nil }
        defer { offset += n }
        return bytes[offset..<offset + n]
    }

    private mutating func integer(_ n: Int) -> UInt64 {
        guard let slice = take(n) else { return 0 }
        return slice.reversed().reduce(0) { $0 << 8 | UInt64($1) }
    }

    mutating func u8() -> UInt8 { UInt8(integer(1)) }
    mutating func u16() -> UInt16 { UInt16(integer(2)) }
    mutating func u32() -> UInt32 { UInt32(integer(4)) }
    mutating func u64() -> UInt64 { integer(8) }

    mutating func u16Array() -> [UInt16] { (0..<min(Int(u32()), 1 << 16)).map { _ in u16() } }
    mutating func u32Array() -> [UInt32] { (0..<min(Int(u32()), 1 << 20)).map { _ in u32() } }

    mutating func string() -> String {
        let count = Int(u8())
        guard count > 0 else { return "" }
        let units = (0..<count).map { _ in u16() }
        return String(decoding: units.prefix { $0 != 0 }, as: UTF16.self)
    }

    /// Reads a property value of PTP datatype `type` as an integer (strings and arrays return 0 and are skipped).
    mutating func value(_ type: UInt16) -> UInt64 {
        switch type {
        case 0x0001, 0x0002: return integer(1)
        case 0x0003, 0x0004: return integer(2)
        case 0x0005, 0x0006: return integer(4)
        case 0x0007, 0x0008: return integer(8)
        default: skip(type); return 0
        }
    }

    mutating func skip(_ type: UInt16) {
        switch type {
        case 0x0001, 0x0002: _ = take(1)
        case 0x0003, 0x0004: _ = take(2)
        case 0x0005, 0x0006: _ = take(4)
        case 0x0007, 0x0008: _ = take(8)
        case 0x0009, 0x000A: _ = take(16)
        case 0xFFFF: _ = string()
        case 0x4001...0x400A: // arrays
            let width = [1, 1, 2, 2, 4, 4, 8, 8, 16, 16][Int(type - 0x4001)]
            _ = take(Int(u32()) * width)
        default: ok = false
        }
    }

    /// Parses PTP dates like `20240131T235959`, optionally with `.s`, `Z` or `±hhmm`.
    static func date(_ s: String) -> Date {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.dateFormat = "yyyyMMdd'T'HHmmss"
        return f.date(from: String(s.prefix(15))) ?? Date(timeIntervalSince1970: 0)
    }
}
