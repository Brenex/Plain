import Foundation

struct SearchContext: Sendable {
    let source: ScopedSource
    let file: SourceFile
    let encoding: TextEncoding
    let offsets: LineOffsets
    let newlineCount: Int64
    let state: FileSnapshot
}

actor SearchWorker {
    private static let windowBytes = 64 * 1024
    private static let overlapBytes = 4 * 1024 + 16

    private nonisolated let executor = FileIOExecutor()
    nonisolated var unownedExecutor: UnownedSerialExecutor {
        executor.asUnownedSerialExecutor()
    }

    func search(_ query: SearchQuery, context: SearchContext, fromLine: Int64, maxResults: Int,
                maxLines: Int, fromByteOffset: Int64?) throws -> SearchPage {
        try Task.checkCancellation()
        guard (1...1024).contains(query.text.utf8.count), !query.text.utf8.contains(10) else {
            throw TextFileError.invalidSearch
        }
        let regex = try query.mode == .regularExpression
            ? NSRegularExpression(pattern: query.text, options: query.caseSensitive ? [] : .caseInsensitive)
            : nil
        let options: String.CompareOptions = query.caseSensitive ? [.literal] : [.literal, .caseInsensitive]
        let state = context.state
        let available = state.isComplete ? state.lineCount : context.newlineCount
        let start = min(max(fromLine, 0), available)
        let lineLimit = min(max(maxLines, 1), 4096)
        let resultLimit = min(max(maxResults, 1), 128)
        return try context.source.coordinate { _ in
            try context.file.checkVersion()
            var line = start
            var cursor = fromByteOffset
            var matches: [TextRow] = []
            var skipped = 0
            var timedOut = 0
            var searchedBytes = 0
            var offsetBlock: [Int64] = []
            var offsetBlockStart = start
            var byteBlock = Data()
            var byteBlockStart: Int64 = 0
            let deadline = ContinuousClock.now + .milliseconds(60)
            while line < available, line - start < Int64(lineLimit), matches.count < resultLimit,
                  searchedBytes < 2 * 1024 * 1024, (searchedBytes == 0 || ContinuousClock.now < deadline) {
                try Task.checkCancellation()
                if offsetBlock.isEmpty || line - offsetBlockStart >= Int64(offsetBlock.count - 1) {
                    let count = Int(min(257, context.newlineCount - line + 1))
                    offsetBlock = try context.offsets.read(at: line, count: count)
                    offsetBlockStart = line
                }
                let offsetIndex = Int(line - offsetBlockStart)
                let lower = offsetBlock[offsetIndex]
                let upper = line < context.newlineCount ? offsetBlock[offsetIndex + 1] : state.byteCount
                var position = cursor.map { min(max($0, lower), upper - 1) } ?? lower
                if regex != nil, upper - lower > Int64(Self.windowBytes) {
                    skipped += 1
                    line += 1
                    cursor = nil
                    continue
                }
                if regex != nil { position = lower }
                let count = Int(min(upper - position, Int64(Self.windowBytes)))
                let end = position + Int64(count)
                if position < byteBlockStart || end - byteBlockStart > Int64(byteBlock.count) {
                    let blockCount = Int(min(state.byteCount - position, Int64(Self.windowBytes)))
                    byteBlock = try context.file.read(at: position, count: blockCount)
                    byteBlockStart = position
                }
                let byteIndex = Int(position - byteBlockStart)
                var bytes = byteBlock.subdata(in: byteIndex..<(byteIndex + count))
                searchedBytes += count
                if end == upper {
                    TextFile.trimTerminator(&bytes)
                } else if line < context.newlineCount, end == upper - 1, bytes.last == 13 {
                    bytes.removeLast()
                }
                var decodedStart = position
                if context.encoding == .utf8, position > lower {
                    // A window can start on a continuation byte. The preceding window covered it.
                    let continuationCount = bytes.prefix(3).prefix(while: { $0 & 0xC0 == 0x80 }).count
                    bytes.removeFirst(continuationCount)
                    decodedStart += Int64(continuationCount)
                }
                if context.encoding == .utf8, end < upper {
                    // Avoid manufacturing a replacement character at a window boundary.
                    let tail = bytes.suffix(3)
                    if let lead = tail.lastIndex(where: { (0xC2...0xF4).contains($0) }) {
                        let width = bytes[lead] < 0xE0 ? 2 : bytes[lead] < 0xF0 ? 3 : 4
                        if bytes.endIndex - lead < width,
                           bytes[bytes.index(after: lead)...].allSatisfy({ $0 & 0xC0 == 0x80 }) {
                            bytes.removeLast(bytes.endIndex - lead)
                        }
                    }
                }
                let string = TextFile.decode(bytes, at: decodedStart, encoding: context.encoding)
                let matchOffset: Int?
                if let regex {
                    let result = try match(regex, in: string)
                    matchOffset = result.utf16Offset
                    if result.expired { timedOut += 1 }
                } else {
                    matchOffset = string.range(of: query.text, options: options)?.lowerBound.utf16Offset(in: string)
                }

                if let matchOffset {
                    let excerptStart = upper - lower > 4096
                        ? decodedStart + Int64(excerptOffset(in: bytes, matchOffset: matchOffset,
                                                             encoding: context.encoding, startsFile: decodedStart == 0))
                        : lower
                    matches.append(try TextFile.makeRow(file: context.file, encoding: context.encoding,
                                                        line: line, start: excerptStart, end: upper))
                }
                if matchOffset != nil || end == upper {
                    line += 1
                    cursor = nil
                } else {
                    cursor = end - Int64(Self.overlapBytes)
                }
            }
            try context.file.checkVersion()
            return SearchPage(rows: matches, nextLine: line, nextByteOffset: cursor,
                              isComplete: state.isComplete && line == state.lineCount,
                              skippedLongLines: skipped, timedOutLines: timedOut)
        }
    }

    private func excerptOffset(in bytes: Data, matchOffset: Int, encoding: TextEncoding, startsFile: Bool) -> Int {
        // A prefix is limited in decoded units so a result near a wide scalar
        // still has enough room to show the hit in a bounded raw-byte fragment.
        let target = max(0, matchOffset - 16)
        guard encoding == .utf8 else { return target }
        guard target > 0 else { return 0 }
        let bomLength = startsFile && bytes.starts(with: [0xEF, 0xBB, 0xBF]) ? 3 : 0
        var iterator = bytes.dropFirst(bomLength).makeIterator()
        var parser = Unicode.UTF8.ForwardParser()
        var rawOffset = bomLength
        var decodedOffset = 0
        while decodedOffset < target {
            switch parser.parseScalar(from: &iterator) {
            case let .valid(encoded):
                let scalar = Unicode.UTF8.decode(encoded)
                rawOffset += scalar.utf8.count
                decodedOffset += scalar.value > 0xFFFF ? 2 : 1
            case let .error(length):
                rawOffset += length
                decodedOffset += 1
            case .emptyInput:
                return rawOffset
            }
        }
        return rawOffset
    }

    private func match(_ regex: NSRegularExpression, in string: String) throws -> (utf16Offset: Int?, expired: Bool) {
        var offset: Int?
        var expired = false
        let deadline = ContinuousClock.now + .milliseconds(15)
        regex.enumerateMatches(in: string, options: [.reportProgress, .reportCompletion],
                               range: NSRange(location: 0, length: string.utf16.count)) { result, flags, stop in
            if Task.isCancelled || ContinuousClock.now >= deadline || flags.contains(.internalError) {
                expired = true
                stop.pointee = true
            } else if let result {
                offset = result.range.location
                stop.pointee = true
            }
        }
        try Task.checkCancellation()
        return (offset, expired)
    }
}
