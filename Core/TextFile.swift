#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif
import Dispatch
import Foundation

public enum TextEncoding: String, CaseIterable, Sendable {
    case utf8 = "UTF-8"
    case windows1252 = "Windows-1252"
    case isoLatin1 = "ISO-8859-1"
}

public struct FileSnapshot: Sendable {
    public let byteCount: Int64
    public let indexedBytes: Int64
    public let lineCount: Int64
    public let isComplete: Bool
    public let encoding: TextEncoding
    public let revision: Int64
}

public struct TextRow: Identifiable, Sendable {
    public let lineNumber: Int64
    public let byteOffset: Int64
    public let text: String
    public let nextByteOffset: Int64?
    public var isTruncated: Bool { nextByteOffset != nil }
    public var id: Int64 { lineNumber }
}

public enum SearchMode: String, CaseIterable, Sendable {
    case literal, regularExpression
}

public struct SearchQuery: Sendable {
    public let text: String
    public let mode: SearchMode
    public let caseSensitive: Bool

    public init(_ text: String, mode: SearchMode = .literal, caseSensitive: Bool = true) {
        self.text = text
        self.mode = mode
        self.caseSensitive = caseSensitive
    }
}

public struct SearchPage: Sendable {
    public let rows: [TextRow]
    public let nextLine: Int64
    public let nextByteOffset: Int64?
    public let isComplete: Bool
    public let skippedLongLines: Int
    public let timedOutLines: Int
}

public enum TextFileError: LocalizedError {
    case system(operation: String, code: Int32)
    case regularFileRequired
    case fileChanged
    case invalidSearch
    case unsupportedFileType
    case unsupportedUnicodeEncoding

    public var errorDescription: String? {
        switch self {
        case let .system(operation, code):
            return "\(operation): \(String(cString: strerror(code)))"
        case .regularFileRequired:
            return "Choose a regular text file."
        case .fileChanged:
            return "The file changed while it was being read."
        case .invalidSearch:
            return "Enter between 1 and 1,024 search bytes on one line."
        case .unsupportedFileType:
            return "Choose a TXT, LOG, or extensionless plain-text file."
        case .unsupportedUnicodeEncoding:
            return "Convert UTF-16 or UTF-32 text to UTF-8 before opening it."
        }
    }
}

final class FileIOExecutor: SerialExecutor {
    private let queue = DispatchQueue(label: "Plain.FileIO", qos: .userInitiated)

    func enqueue(_ job: consuming ExecutorJob) {
        let job = UnownedJob(job)
        let executor = asUnownedSerialExecutor()
        queue.async { job.runSynchronously(on: executor) }
    }
}

public actor TextFile {
    private static let smallFileLimit = 256 * 1024
    private static let blockSize = 64 * 1024
    private static let rowBytes = 4 * 1024

    private nonisolated let executor = FileIOExecutor()
    nonisolated public var unownedExecutor: UnownedSerialExecutor {
        executor.asUnownedSerialExecutor()
    }

    private let source: ScopedSource
    private let searchWorker = SearchWorker()
    private var encoding: TextEncoding
    private var file: SourceFile
    private var offsets: LineOffsets
    private var indexedBytes: Int64 = 0
    private var newlineCount: Int64 = 0
    private var latestLineStart: Int64 = 0
    private var prefixSamples: [PrefixSample] = []
    private var revision: Int64 = 0

    private init(source: ScopedSource, file: SourceFile, encoding: TextEncoding) throws {
        self.source = source
        self.file = file
        self.encoding = encoding
        offsets = try LineOffsets(inMemory: file.cached != nil)
        prefixSamples = try source.coordinate { _ in try file.prefixSamples() }
    }

    public static func open(url: URL, encoding: TextEncoding = .utf8,
                            validateFileType: Bool = false) async throws -> TextFile {
        let (reader, initialBudget): (TextFile, Int) = try await withCheckedThrowingContinuation { continuation in
            DispatchQueue.global(qos: .userInitiated).async {
                continuation.resume(with: Result {
                    let source = ScopedSource(url, validateFileType: validateFileType)
                    let file = try source.open(smallFileLimit: smallFileLimit)
                    let reader = try TextFile(source: source, file: file, encoding: encoding)
                    return (reader, file.cached == nil ? blockSize : smallFileLimit)
                })
            }
        }
        try Task.checkCancellation()
        _ = try await reader.index(maxBytes: initialBudget)
        return reader
    }

    public func snapshot() -> FileSnapshot {
        FileSnapshot(byteCount: file.version.size, indexedBytes: indexedBytes,
                     lineCount: newlineCount + (latestLineStart < indexedBytes && (indexedBytes == file.version.size || newlineCount == 0) ? 1 : 0),
                     isComplete: indexedBytes == file.version.size, encoding: encoding, revision: revision)
    }

    @discardableResult
    public func index(maxBytes: Int = 2 * 1024 * 1024) throws -> FileSnapshot {
        let budget = min(max(maxBytes, 0), 8 * 1024 * 1024)
        let end = indexedBytes + min(file.version.size - indexedBytes, Int64(budget))
        guard indexedBytes < end else { return snapshot() }
        return try source.coordinate { _ in
            try file.checkVersion()
            while indexedBytes < end {
                try Task.checkCancellation()
                let count = Int(min(Int64(Self.blockSize), end - indexedBytes))
                let bytes = try file.read(at: indexedBytes, count: count)
                let starts = bytes.withUnsafeBytes { (buffer: UnsafeRawBufferPointer) -> [Int64] in
                    guard let base = buffer.baseAddress else { return [] }
                    var result: [Int64] = []
                    var scanned = 0
                    while scanned < buffer.count,
                          let newline = memchr(base.advanced(by: scanned), 10, buffer.count - scanned) {
                        scanned = base.distance(to: UnsafeRawPointer(newline)) + 1
                        result.append(indexedBytes + Int64(scanned))
                    }
                    return result
                }
                try file.checkVersion()
                try offsets.write(starts, at: newlineCount + 1)
                indexedBytes += Int64(count)
                newlineCount += Int64(starts.count)
                latestLineStart = starts.last ?? latestLineStart
            }
            return snapshot()
        }
    }

    public func rows(start: Int64, count: Int) throws -> [TextRow] {
        let available = snapshot().lineCount
        guard start >= 0, start < available, count > 0 else { return [] }
        let count = Int(min(Int64(min(count, 128)), available - start))
        return try source.coordinate { _ in
            try file.checkVersion()
            let starts = try offsets.read(at: start, count: min(count + 1, Int(newlineCount - start + 1)))
            var rows: [TextRow] = []
            rows.reserveCapacity(count)
            for index in 0..<count {
                try Task.checkCancellation()
                let end = index + 1 < starts.count ? starts[index + 1] : indexedBytes
                rows.append(try makeRow(line: start + Int64(index), start: starts[index], end: end))
            }
            try file.checkVersion()
            return rows
        }
    }

    public func rowContinuation(line: Int64, atByteOffset offset: Int64) throws -> TextRow? {
        guard line >= 0, line < snapshot().lineCount else { return nil }
        return try source.coordinate { _ in
            try file.checkVersion()
            let bounds = try lineBounds(line)
            guard offset >= bounds.lowerBound, offset < bounds.upperBound else { return nil }
            let row = try makeRow(line: line, start: offset, end: bounds.upperBound)
            try file.checkVersion()
            return row
        }
    }

    public func selectEncoding(_ encoding: TextEncoding) -> FileSnapshot {
        if self.encoding != encoding {
            self.encoding = encoding
            revision += 1
        }
        return snapshot()
    }

    public func refresh(forceReindex: Bool = false) throws -> FileSnapshot {
        try Task.checkCancellation()
        let replacement = try source.open(smallFileLimit: Self.smallFileLimit,
                                          ifChangedFrom: forceReindex ? nil : file.version)
        guard let replacement else { return snapshot() }
        let previous = file.version
        let canAppend = try source.coordinate { _ in
            let candidate = replacement.version
            guard !forceReindex, previous.device == candidate.device, previous.inode == candidate.inode,
                  candidate.size > previous.size else { return false }
            for sample in prefixSamples {
                let current = try replacement.read(at: sample.offset, count: sample.bytes.count)
                if current != sample.bytes { return false }
            }
            try replacement.checkVersion()
            return true
        }
        let samples = try source.coordinate { _ in try replacement.prefixSamples() }
        if canAppend {
            if file.cached != nil, replacement.cached == nil {
                offsets = try offsets.spilledToDisk()
            }
        } else {
            offsets = try LineOffsets(inMemory: replacement.cached != nil)
            indexedBytes = 0
            newlineCount = 0
            latestLineStart = 0
        }
        file = replacement
        prefixSamples = samples
        revision += 1
        return snapshot()
    }

    public func tailRow() throws -> TextRow? {
        let state = snapshot()
        guard state.isComplete, state.lineCount > 0 else { return nil }
        return try source.coordinate { _ in
            try file.checkVersion()
            let line = state.lineCount - 1
            let bounds = try lineBounds(line)
            let contentEnd = try Self.contentEnd(in: file, bounds: bounds)
            var start = max(bounds.lowerBound, contentEnd - Int64(Self.rowBytes))
            if encoding == .utf8, start > bounds.lowerBound {
                let prefix = try file.read(at: start, count: Int(min(3, contentEnd - start)))
                start += Int64(prefix.prefix(while: { $0 & 0xC0 == 0x80 }).count)
            }
            let row = try makeRow(line: line, start: start, end: bounds.upperBound)
            try file.checkVersion()
            return row
        }
    }

    private static func contentEnd(in file: SourceFile, bounds: Range<Int64>) throws -> Int64 {
        let tailLength = Int(min(2, bounds.upperBound - bounds.lowerBound))
        guard tailLength > 0 else { return bounds.upperBound }
        let trailer = try file.read(at: bounds.upperBound - Int64(tailLength), count: tailLength)
        guard trailer.last == 10 else { return bounds.upperBound }
        let terminatorBytes: Int64 = trailer.dropLast().last == 13 ? 2 : 1
        return bounds.upperBound - terminatorBytes
    }

    public func tailPreview(maxBytes: Int = 16 * 1024) throws -> String {
        let count = Int(min(Int64(min(max(maxBytes, 0), Self.blockSize)), file.version.size))
        let start = file.version.size - Int64(count)
        return try source.coordinate { _ in
            try file.checkVersion()
            var bytes = try file.read(at: start, count: count)
            if encoding == .utf8, start > 0 {
                bytes.removeFirst(bytes.prefix(3).prefix(while: { $0 & 0xC0 == 0x80 }).count)
            }
            try file.checkVersion()
            return Self.decode(bytes, at: start, encoding: encoding)
        }
    }

    public func search(_ query: SearchQuery, fromLine: Int64 = 0, maxResults: Int = 100,
                       maxLines: Int = 2048, fromByteOffset: Int64? = nil) async throws -> SearchPage {
        let state = snapshot()
        let context = SearchContext(source: source, file: file, encoding: encoding, offsets: offsets,
                                    newlineCount: newlineCount, state: state)
        let page = try await searchWorker.search(query, context: context, fromLine: fromLine,
                                                 maxResults: maxResults, maxLines: maxLines,
                                                 fromByteOffset: fromByteOffset)
        guard revision == state.revision else { throw TextFileError.fileChanged }
        return page
    }

    private func lineBounds(_ line: Int64) throws -> Range<Int64> {
        let starts = try offsets.read(at: line, count: line < newlineCount ? 2 : 1)
        return starts[0]..<(starts.count == 2 ? starts[1] : indexedBytes)
    }

    private func makeRow(line: Int64, start: Int64, end: Int64) throws -> TextRow {
        try Self.makeRow(file: file, encoding: encoding, line: line, start: start, end: end)
    }

    static func makeRow(file: SourceFile, encoding: TextEncoding, line: Int64, start: Int64, end: Int64) throws -> TextRow {
        let remaining = end - start
        let count = Int(min(remaining, Int64(Self.rowBytes)))
        var bytes = try file.read(at: start, count: Int(min(remaining, Int64(count + 3))))
        var visible = count
        if count == Self.rowBytes, remaining > Int64(count), encoding == .utf8 {
            // Keep a well-formed scalar together when it crosses the display boundary.
            if let boundary = (max(0, count - 3)..<count).last(where: { index in
                let lead = bytes[index]
                let width: Int
                switch lead {
                case 0xC2...0xDF: width = 2
                case 0xE0...0xEF: width = 3
                case 0xF0...0xF4: width = 4
                default: return false
                }
                return index + width > count && index + width <= bytes.count
                    && String(bytes: bytes[index..<(index + width)], encoding: .utf8) != nil
            }) {
                visible = boundary
            }
        }
        bytes.removeLast(bytes.count - visible)
        var next: Int64? = start + Int64(visible) < end ? start + Int64(visible) : nil
        if let offset = next, end - offset <= 2 {
            let rest = try file.read(at: offset, count: Int(end - offset))
            if rest == Data([10]) || rest == Data([13, 10]) {
                if rest == Data([10]), bytes.last == 13 { bytes.removeLast() }
                next = nil
            }
        } else if next == nil {
            trimTerminator(&bytes)
        }
        return TextRow(lineNumber: line, byteOffset: start, text: decode(bytes, at: start, encoding: encoding), nextByteOffset: next)
    }

    static func trimTerminator(_ bytes: inout Data) {
        if bytes.last == 10 {
            bytes.removeLast()
            if bytes.last == 13 { bytes.removeLast() }
        }
    }

    static func decode(_ bytes: Data, at offset: Int64, encoding: TextEncoding) -> String {
        switch encoding {
        case .utf8:
            let content = offset == 0 && bytes.starts(with: [0xEF, 0xBB, 0xBF]) ? bytes.dropFirst(3) : bytes[...]
            return String(decoding: content, as: UTF8.self)
        case .windows1252, .isoLatin1:
            var scalars = String.UnicodeScalarView()
            scalars.reserveCapacity(bytes.count)
            for byte in bytes {
                let value = encoding == .windows1252 && (0x80...0x9F).contains(byte)
                    ? Self.windowsControls[Int(byte - 0x80)] : UInt32(byte)
                scalars.append(Unicode.Scalar(value)!)
            }
            return String(scalars)
        }
    }

    private static let windowsControls: [UInt32] = [
        0x20AC, 0xFFFD, 0x201A, 0x0192, 0x201E, 0x2026, 0x2020, 0x2021,
        0x02C6, 0x2030, 0x0160, 0x2039, 0x0152, 0xFFFD, 0x017D, 0xFFFD,
        0xFFFD, 0x2018, 0x2019, 0x201C, 0x201D, 0x2022, 0x2013, 0x2014,
        0x02DC, 0x2122, 0x0161, 0x203A, 0x0153, 0xFFFD, 0x017E, 0x0178
    ]
}
