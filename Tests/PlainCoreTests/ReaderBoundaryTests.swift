import Foundation
import PlainCore
import XCTest

final class ReaderBoundaryTests: XCTestCase {
    private func url(_ name: String, contents: Data) throws -> URL {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
        addTeardownBlock { try? FileManager.default.removeItem(at: folder) }
        let url = folder.appendingPathComponent(name)
        try contents.write(to: url)
        return url
    }

    func testIntakeNegotiatesExtensionlessTextAndRejectsBinaryAndUTF16() async throws {
        for name in ["README", "diagnostic.LOG", "notes.txt"] {
            let opened = try await TextFile.open(url: url(name, contents: Data("café".utf8)), validateFileType: true)
            let sample = try await opened.rows(start: 0, count: 1)
            XCTAssertEqual(sample.first?.text, "café")
        }
        for (name, data) in [("blob", Data([65, 0, 0])), ("utf16.txt", Data([255, 254, 65, 0])),
                             ("photo.jpg", Data([255, 216, 255]))] {
            let location = try url(name, contents: data)
            do {
                _ = try await TextFile.open(url: location, validateFileType: true)
                XCTFail("Expected intake rejection for \(name)")
            } catch is TextFileError { }
        }
    }

    func testRotationRevalidatesEncoding() async throws {
        let location = try url("writer.log", contents: Data("UTF-8".utf8))
        let file = try await TextFile.open(url: location, validateFileType: true)
        try Data([0xFF, 0xFE, 65, 0]).write(to: location, options: .atomic)
        do {
            _ = try await file.refresh()
            XCTFail("Expected unsupported-encoding error for rotated content")
        } catch TextFileError.unsupportedUnicodeEncoding { }
    }

    func testLiteralResumesMidLineAndFindsUnicodeAcrossAWindow() async throws {
        let prefix = Data(repeating: 0x78, count: 4 * 1024 * 1024 + 65533)
        let marker = "🪶界-boundary"
        let file = try await TextFile.open(url: url("huge.log", contents: prefix + Data((marker + "\n").utf8)))
        var state = await file.snapshot()
        while !state.isComplete { state = try await file.index() }
        var page = try await file.search(SearchQuery(marker))
        XCTAssertNotNil(page.nextByteOffset)
        var previousOffset: Int64 = -1
        while page.rows.isEmpty, !page.isComplete {
            let offset = try XCTUnwrap(page.nextByteOffset)
            XCTAssertGreaterThan(offset, previousOffset)
            previousOffset = offset
            page = try await file.search(SearchQuery(marker), fromLine: page.nextLine, fromByteOffset: offset)
        }
        let match = try XCTUnwrap(page.rows.first)
        XCTAssertEqual(match.lineNumber, 0)
        XCTAssertTrue(match.text.contains(marker))
        let regex = try await file.search(SearchQuery("^.*$", mode: .regularExpression))
        XCTAssertEqual(regex.skippedLongLines, 1)
        XCTAssertTrue(regex.rows.isEmpty)
    }

    func testAppendCanSpillSmallIndexToDisk() async throws {
        let path = try url("growing.log", contents: Data(repeating: 10, count: 240_000))
        let file = try await TextFile.open(url: path)
        let writer = try FileHandle(forWritingTo: path)
        try writer.seekToEnd()
        try writer.write(contentsOf: Data(repeating: 10, count: 60_000))
        try writer.close()
        var state = try await file.refresh()
        XCTAssertEqual(state.indexedBytes, 240_000)
        while !state.isComplete { state = try await file.index() }
        let last = try await file.rows(start: 299_999, count: 1)
        XCTAssertEqual(last.first?.byteOffset, 299_999)
        XCTAssertEqual(state.lineCount, 300_000)
    }
}
