#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif
import Foundation

struct FileVersion: Equatable, Sendable {
    let device: dev_t
    let inode: ino_t
    let size: Int64
    let modifiedSeconds: Int
    let modifiedNanoseconds: Int
    let changedSeconds: Int
    let changedNanoseconds: Int

    init(descriptor: Int32) throws {
        var info = stat()
        guard fstat(descriptor, &info) == 0 else { throw systemError("fstat") }
        guard (info.st_mode & S_IFMT) == S_IFREG else { throw TextFileError.regularFileRequired }
        device = info.st_dev
        inode = info.st_ino
        size = Int64(info.st_size)
        #if os(Linux)
        modifiedSeconds = info.st_mtim.tv_sec
        modifiedNanoseconds = info.st_mtim.tv_nsec
        changedSeconds = info.st_ctim.tv_sec
        changedNanoseconds = info.st_ctim.tv_nsec
        #else
        modifiedSeconds = info.st_mtimespec.tv_sec
        modifiedNanoseconds = info.st_mtimespec.tv_nsec
        changedSeconds = info.st_ctimespec.tv_sec
        changedNanoseconds = info.st_ctimespec.tv_nsec
        #endif
    }
}

private func openFile(_ path: UnsafePointer<CChar>, _ flags: Int32) -> Int32 {
    #if canImport(Darwin)
    Darwin.open(path, flags)
    #else
    Glibc.open(path, flags)
    #endif
}

private func closeFile(_ descriptor: Int32) -> Int32 {
    #if canImport(Darwin)
    Darwin.close(descriptor)
    #else
    Glibc.close(descriptor)
    #endif
}

func systemError(_ operation: String) -> TextFileError {
    .system(operation: operation, code: errno)
}

final class ScopedSource: @unchecked Sendable {
    private let url: URL
    private let hasScope: Bool

    private let validateFileType: Bool

    init(_ url: URL, validateFileType: Bool) {
        self.validateFileType = validateFileType
        self.url = url
        #if os(macOS) || os(iOS) || os(visionOS) || os(tvOS) || os(watchOS)
        hasScope = url.startAccessingSecurityScopedResource()
        #else
        hasScope = false
        #endif
    }

    deinit {
        #if os(macOS) || os(iOS) || os(visionOS) || os(tvOS) || os(watchOS)
        if hasScope { url.stopAccessingSecurityScopedResource() }
        #endif
    }

    func coordinate<Value>(_ body: (URL) throws -> Value) throws -> Value {
        #if os(iOS)
        let coordinator = NSFileCoordinator()
        var error: NSError?
        var result: Result<Value, Error>?
        coordinator.coordinate(readingItemAt: url, options: [.withoutChanges], error: &error) { coordinatedURL in
            result = Result { try body(coordinatedURL) }
        }
        if let error { throw error }
        guard let result else { throw TextFileError.fileChanged }
        return try result.get()
        #else
        // Local package tests use sandbox-independent fixtures.
        return try body(url)
        #endif
    }

    func open(smallFileLimit: Int) throws -> SourceFile {
        guard let file = try open(smallFileLimit: smallFileLimit, ifChangedFrom: nil) else {
            throw TextFileError.fileChanged
        }
        return file
    }

    func open(smallFileLimit: Int, ifChangedFrom old: FileVersion?) throws -> SourceFile? {
        try coordinate { url in
            let descriptor = try url.withUnsafeFileSystemRepresentation { path in
                guard let path else { throw TextFileError.regularFileRequired }
                let descriptor = openFile(path, O_RDONLY | O_CLOEXEC | O_NONBLOCK)
                guard descriptor >= 0 else { throw systemError("open") }
                return Descriptor(descriptor)
            }
            let version = try FileVersion(descriptor: descriptor.value)
            guard version != old else { return nil }
            if validateFileType {
                try validateType(descriptor: descriptor, version: version)
            }
            let cached = version.size <= Int64(smallFileLimit)
                ? try descriptor.read(at: 0, count: Int(version.size)) : nil
            guard try FileVersion(descriptor: descriptor.value) == version else {
                throw TextFileError.fileChanged
            }
            return SourceFile(descriptor: descriptor, version: version, cached: cached)
        }
    }

    private func validateType(descriptor: Descriptor, version: FileVersion) throws {
        let suffix = url.pathExtension.lowercased()
        guard suffix.isEmpty || suffix == "txt" || suffix == "log" else {
            throw TextFileError.unsupportedFileType
        }
        let prefix = try descriptor.read(at: 0, count: Int(min(version.size, 4096)))
        if prefix.starts(with: [0xFF, 0xFE]) || prefix.starts(with: [0xFE, 0xFF])
            || prefix.starts(with: [0, 0, 0xFE, 0xFF]) {
            throw TextFileError.unsupportedUnicodeEncoding
        }
        if suffix.isEmpty, prefix.contains(0) {
            throw TextFileError.unsupportedFileType
        }
    }
}

struct PrefixSample {
    let offset: Int64
    let bytes: Data
}

struct SourceFile: Sendable {
    let descriptor: Descriptor
    let version: FileVersion
    let cached: Data?

    func read(at offset: Int64, count: Int) throws -> Data {
        if let cached {
            return cached.subdata(in: Int(offset)..<(Int(offset) + count))
        }
        return try descriptor.read(at: offset, count: count)
    }

    func prefixSamples() throws -> [PrefixSample] {
        let count = Int(min(version.size, cached == nil ? 4096 : version.size))
        guard count > 0 else { return [] }
        let end = version.size - Int64(count)
        let offsets: [Int64] = end == 0 ? [0] : [0, end / 3, end / 3 * 2, end]
        let samples = try offsets.map { offset in
            PrefixSample(offset: offset, bytes: try read(at: offset, count: count))
        }
        try checkVersion()
        return samples
    }

    func checkVersion() throws {
        guard try FileVersion(descriptor: descriptor.value) == version else {
            throw TextFileError.fileChanged
        }
    }
}

final class Descriptor: Sendable {
    let value: Int32

    init(_ value: Int32) {
        self.value = value
    }

    deinit { _ = closeFile(value) }

    func read(at offset: Int64, count: Int) throws -> Data {
        var bytes = Data(count: count)
        try bytes.withUnsafeMutableBytes { (buffer: UnsafeMutableRawBufferPointer) in
            guard let base = buffer.baseAddress else { return }
            var done = 0
            while done < count {
                let result = pread(value, base.advanced(by: done), count - done, off_t(offset + Int64(done)))
                if result < 0, errno == EINTR { continue }
                guard result >= 0 else { throw systemError("pread") }
                guard result != 0 else { throw TextFileError.fileChanged }
                done += result
            }
        }
        return bytes
    }

    func write(_ bytes: UnsafeRawBufferPointer, at offset: Int64) throws {
        guard let base = bytes.baseAddress else { return }
        var done = 0
        while done < bytes.count {
            let result = pwrite(value, base.advanced(by: done), bytes.count - done, off_t(offset + Int64(done)))
            if result < 0, errno == EINTR { continue }
            guard result > 0 else {
                if result == 0 { throw TextFileError.system(operation: "pwrite", code: EIO) }
                throw systemError("pwrite")
            }
            done += result
        }
    }
}

struct LineOffsets: Sendable {
    private var inMemory: [Int64]?
    private let descriptor: Descriptor?

    init(inMemory: Bool) throws {
        if inMemory {
            self.inMemory = [0]
            descriptor = nil
            return
        }
        var template = Array(FileManager.default.temporaryDirectory
            .appendingPathComponent("plain-offsets.XXXXXX").path.utf8CString)
        let fd = mkstemp(&template)
        guard fd >= 0 else { throw systemError("mkstemp") }
        let descriptor = Descriptor(fd)
        guard unlink(template) == 0 else { throw systemError("unlink") }
        guard fcntl(fd, F_SETFD, FD_CLOEXEC) == 0 else { throw systemError("fcntl") }
        self.descriptor = descriptor
        try write([0], at: 0)
    }

    mutating func write(_ values: [Int64], at index: Int64) throws {
        guard !values.isEmpty else { return }
        if let descriptor {
            guard index <= Int64.max / 8 - Int64(values.count) else {
                throw TextFileError.system(operation: "index offset", code: EFBIG)
            }
            try values.withUnsafeBytes { try descriptor.write($0, at: index * 8) }
        } else {
            inMemory?.append(contentsOf: values)
        }
    }

    func spilledToDisk() throws -> LineOffsets {
        guard let inMemory else { return self }
        var result = try LineOffsets(inMemory: false)
        try result.write(inMemory, at: 0)
        return result
    }

    func read(at index: Int64, count: Int) throws -> [Int64] {
        if let inMemory { return Array(inMemory[Int(index)..<(Int(index) + count)]) }
        guard let descriptor else { return [] }
        let bytes = try descriptor.read(at: index * 8, count: count * 8)
        return bytes.withUnsafeBytes { (buffer: UnsafeRawBufferPointer) in
            (0..<count).map { buffer.loadUnaligned(fromByteOffset: $0 * 8, as: Int64.self) }
        }
    }
}
