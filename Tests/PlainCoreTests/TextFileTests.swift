import Foundation
import PlainCore
import XCTest

final class TextFileTests: XCTestCase {
    private func fixture(_ data: Data) throws -> URL {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try data.write(to: url, options: .withoutOverwriting)
        addTeardownBlock { try? FileManager.default.removeItem(at: url) }
        return url
    }

    private func finish(_ file: TextFile) async throws -> FileSnapshot {
        var state = await file.snapshot()
        while !state.isComplete {
            let previous = state.indexedBytes
            state = try await file.index(maxBytes: 512 * 1024)
            XCTAssertGreaterThan(state.indexedBytes, previous)
        }
        return state
    }

    func testLineContract() async throws {
        for (input, expected) in [("", []), ("a", ["a"]), ("\n\n", ["", ""]),
                                  ("a\r\n\r\nb", ["a", "", "b"]),
                                  ("left\rright\n", ["left\rright"])] as [(String, [String])] {
            let file = try await TextFile.open(url: fixture(Data(input.utf8)))
            let state = await file.snapshot()
            XCTAssertTrue(state.isComplete)
            XCTAssertEqual(state.lineCount, Int64(expected.count))
            let rows = try await file.rows(start: 0, count: 100)
            XCTAssertEqual(rows.map(\.text), expected)
            XCTAssertEqual(rows.map(\.lineNumber), expected.indices.map(Int64.init))
        }
    }

    func testFaultTolerantDecodingAndLegacyBytes() async throws {
        let url = try fixture(Data([0xEF, 0xBB, 0xBF, 0x61, 0xFF, 0x0A, 0xE2, 0x82]))
        let file = try await TextFile.open(url: url)
        let rows = try await file.rows(start: 0, count: 10)
        XCTAssertEqual(rows.map(\.text), ["a\u{FFFD}", "\u{FFFD}"])
        let old = try fixture(Data([0x80, 0x93, 0xE9, 0x94]))
        let cp = try await TextFile.open(url: old, encoding: .windows1252)
        let cpRows = try await cp.rows(start: 0, count: 1)
        XCTAssertEqual(cpRows.first?.text, "€“é”")
        let latin = try await TextFile.open(url: old, encoding: .isoLatin1)
        let latinRows = try await latin.rows(start: 0, count: 1)
        XCTAssertEqual(latinRows.first?.text.unicodeScalars.first?.value, 0x80)
    }

    func testScalarAndCRLFAtPageSeams() async throws {
        for length in [4093, 4094, 4095, 4096, 8191] {
            let prefix = String(repeating: "x", count: length) + "🪶"
            let file = try await TextFile.open(url: fixture(Data((prefix + "\r\n").utf8)))
            var rows = try await file.rows(start: 0, count: 1)
            var row = try XCTUnwrap(rows.popLast())
            var reconstructed = row.text
            while let offset = row.nextByteOffset {
                let result = try await file.rowContinuation(line: 0, atByteOffset: offset)
                row = try XCTUnwrap(result)
                reconstructed += row.text
            }
            XCTAssertEqual(reconstructed, prefix)
        }
    }

    func testTenMiBLineIsReadableToItsLastByte() async throws {
        let size = 10 * 1024 * 1024
        let file = try await TextFile.open(url: fixture(Data(repeating: 0x78, count: size) + Data("END\n".utf8)))
        let state = try await finish(file)
        XCTAssertEqual(state.lineCount, 1)
        let first = try await file.rows(start: 0, count: 1)
        XCTAssertLessThanOrEqual(try XCTUnwrap(first.first).text.utf8.count, 4096)
        let last = try await file.rowContinuation(line: 0, atByteOffset: Int64(size))
        XCTAssertEqual(last?.text, "END")
        XCTAssertNil(last?.nextByteOffset)
    }

    func testDenseIndexAcrossBlocksAndCacheThreshold() async throws {
        let n = 300_003
        let file = try await TextFile.open(url: fixture(Data(repeating: 0x0A, count: n)))
        let initial = await file.snapshot()
        XCTAssertLessThan(initial.indexedBytes, Int64(n))
        let state = try await finish(file)
        XCTAssertEqual(state.lineCount, Int64(n))
        let sample = try await file.rows(start: 262_143, count: 3)
        XCTAssertEqual(sample.map(\.byteOffset), [262_143, 262_144, 262_145])
        XCTAssertEqual(sample.map(\.text), ["", "", ""])
    }

    func testSearchPaginationAndRegexErrors() async throws {
        let input = "info 7\nERROR 14\nerror abc\nERROR 302\n"
        let file = try await TextFile.open(url: fixture(Data(input.utf8)))
        let query = SearchQuery("error [0-9]+$", mode: .regularExpression, caseSensitive: false)
        let page = try await file.search(query, maxResults: 1)
        XCTAssertEqual(page.rows.map(\.lineNumber), [1])
        let rest = try await file.search(query, fromLine: page.nextLine)
        XCTAssertEqual(rest.rows.map(\.lineNumber), [3])
        do {
            _ = try await file.search(SearchQuery("[", mode: .regularExpression))
            XCTFail("Invalid regex must report a compilation error")
        } catch { }
    }

    func testAppendTruncateAndAtomicReplacement() async throws {
        let url = try fixture(Data("a\nincomplete".utf8))
        let file = try await TextFile.open(url: url)
        let writer = try FileHandle(forWritingTo: url)
        try writer.seekToEnd()
        try writer.write(contentsOf: Data(" line\nlast".utf8))
        try writer.close()
        _ = try await file.refresh()
        _ = try await finish(file)
        let appended = try await file.rows(start: 0, count: 10)
        XCTAssertEqual(appended.map(\.text), ["a", "incomplete line", "last"])
        let truncate = try FileHandle(forWritingTo: url)
        try truncate.truncate(atOffset: 0)
        try truncate.close()
        _ = try await file.refresh()
        let empty = try await finish(file)
        XCTAssertEqual(empty.lineCount, 0)
        try Data("rotated\n".utf8).write(to: url, options: .atomic)
        _ = try await file.refresh()
        _ = try await finish(file)
        let replaced = try await file.rows(start: 0, count: 2)
        XCTAssertEqual(replaced.map(\.text), ["rotated"])
    }

    func testConcurrentWriterThenConvergence() async throws {
        let url = try fixture(Data())
        let file = try await TextFile.open(url: url)
        let writer = Task.detached {
            let handle = try FileHandle(forWritingTo: url)
            defer { try? handle.close() }
            for i in 0..<1000 {
                try handle.write(contentsOf: Data("event \(i)\n".utf8))
                if i.isMultiple(of: 64) { await Task.yield() }
            }
        }
        for _ in 0..<32 {
            do {
                _ = try await file.refresh()
                _ = try await file.index()
                _ = try await file.rows(start: 0, count: 4)
            } catch TextFileError.fileChanged { }
        }
        try await writer.value
        _ = try await file.refresh()
        let final = try await finish(file)
        XCTAssertEqual(final.lineCount, 1000)
        let rows = try await file.rows(start: 999, count: 1)
        XCTAssertEqual(rows.first?.text, "event 999")
    }

    func testSparseFileCrossesFourGiBOffsets() async throws {
        guard ProcessInfo.processInfo.environment["PLAIN_LARGE_TESTS"] == "1" else {
            throw XCTSkip("Set PLAIN_LARGE_TESTS=1 to scan the 4 GiB sparse fixture")
        }
        let url = try fixture(Data())
        let handle = try FileHandle(forWritingTo: url)
        let offset: UInt64 = (1 << 32) + 7
        try handle.seek(toOffset: offset)
        try handle.write(contentsOf: Data("\nAFTER\n".utf8))
        try handle.close()
        let file = try await TextFile.open(url: url)
        let state = try await finish(file)
        XCTAssertEqual(state.byteCount, Int64(offset) + 7)
        let end = try await file.rows(start: 1, count: 1)
        XCTAssertEqual(end.first?.byteOffset, Int64(offset + 1))
        XCTAssertEqual(end.first?.text, "AFTER")
    }

    func testTailRowPreserves4096ByteLineWithCRLF() async throws {
        let exact = String(repeating: "a", count: 4096)
        let exactFile = try await TextFile.open(url: fixture(Data((exact + "\r\n").utf8)))
        let exactResult = try await exactFile.tailRow()
        let exactTail = try XCTUnwrap(exactResult)
        XCTAssertEqual(exactTail.byteOffset, 0)
        XCTAssertEqual(exactTail.text, exact)
        XCTAssertNil(exactTail.nextByteOffset)

        let over = "z" + exact
        let overFile = try await TextFile.open(url: fixture(Data((over + "\r\n").utf8)))
        let overResult = try await overFile.tailRow()
        let overTail = try XCTUnwrap(overResult)
        XCTAssertEqual(overTail.byteOffset, 1)
        XCTAssertEqual(overTail.text, exact)
        XCTAssertNil(overTail.nextByteOffset)
    }
}
