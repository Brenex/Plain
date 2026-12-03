#if DEBUG
import CryptoKit
import PlainCore
import SwiftUI
import UIKit
import XCTest
@testable import Plain

final class ViewerIntegrationTests: XCTestCase {
    @MainActor
    func testSharePublishesACopyThatTheViewerCanRender() async throws {
        let name = "ui-\(UUID().uuidString).log"
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(name)
        let source = Data("INFO ready\r\nWARN café\n".utf8)
        try source.write(to: url, options: .withoutOverwriting)
        defer { try? FileManager.default.removeItem(at: url) }
        let item = try await Task.detached(priority: .utility) {
            try ShareInbox.enqueue(file: url, suggestedName: name, transfer: ShareInbox.Transfer())
            return try XCTUnwrap(ShareInbox.pending().first { $0.url.lastPathComponent == name })
        }.value
        defer { try? ShareInbox.remove(item) }
        try Data("source changed".utf8).write(to: url)
        XCTAssertEqual(try Data(contentsOf: item.url), source)

        let file = try await TextFile.open(url: item.url, validateFileType: true)
        // A standalone UIKit host has no SwiftUI App scene to supply scenePhase.
        let controller = UIHostingController(rootView: PlainViewer(document: file).environment(\.scenePhase, .active))
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let window = UIWindow(windowScene: scene)
        window.rootViewController = controller
        window.isHidden = false
        defer { window.isHidden = true; window.rootViewController = nil }
        let deadline = ContinuousClock.now + .seconds(8)
        while ContinuousClock.now < deadline {
            controller.view.layoutIfNeeded()
            if let table = table(in: controller.view), table.numberOfRows(inSection: 0) == 2,
               let cell = table.cellForRow(at: IndexPath(row: 1, section: 0)) {
                XCTAssertEqual(cell.accessibilityIdentifier, "fileLine-2")
                XCTAssertEqual(cell.accessibilityValue, "WARN café")
                return
            }
            try await Task.sleep(for: .milliseconds(30))
        }
        XCTFail("Two visible numbered log lines did not render")
    }

    func testMultiGiBInboxCopyPreservesEveryByte() throws {
        let docs = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
        let source = docs.appendingPathComponent("PlainPerformanceFixtures/steady-4gib.log")
        try XCTSkipUnless(FileManager.default.fileExists(atPath: source.path),
                          "Install the physical 4 GiB fixture before exercising the share copy")
        let name = "transfer-\(UUID().uuidString).log"
        try ShareInbox.enqueue(file: source, suggestedName: name, transfer: ShareInbox.Transfer())
        let item = try XCTUnwrap(ShareInbox.pending().first { $0.url.lastPathComponent == name })
        defer { try? ShareInbox.remove(item) }
        let values = try item.url.resourceValues(forKeys: [.fileSizeKey])
        XCTAssertEqual(values.fileSize, 4 * 1024 * 1024 * 1024)
        XCTAssertEqual(try digest(source), try digest(item.url))
    }

    private func digest(_ url: URL) throws -> SHA256.Digest {
        let file = try FileHandle(forReadingFrom: url)
        defer { try? file.close() }
        var hash = SHA256()
        while try autoreleasepool(invoking: {
            guard let block = try file.read(upToCount: 256 * 1024), !block.isEmpty else { return false }
            hash.update(data: block)
            return true
        }) { }
        return hash.finalize()
    }

    func testPendingShareHandsOffTheSavedCopy() throws {
        let previous = ShareInbox.pendingOpenID()
        defer {
            if let previous {
                try? ShareInbox.notePendingOpen(previous)
            } else {
                ShareInbox.consumePendingOpen()
            }
        }
        let id = UUID()
        try ShareInbox.notePendingOpen(id)
        XCTAssertEqual(ShareInbox.pendingOpenID(), id)
        let url = try XCTUnwrap(ShareInbox.hostOpenURL(for: id))
        XCTAssertEqual(ShareInbox.sharedFileID(from: url), id)
        ShareInbox.consumePendingOpen()
        XCTAssertNil(ShareInbox.pendingOpenID())
    }

    func testRecentFilesKeepsTheNewestInboxCopyFirst() {
        let snapshot = RecentFiles.current()
        defer { RecentFiles.replace(snapshot) }
        RecentFiles.replace([])
        let older = UUID()
        let newer = UUID()
        RecentFiles.rememberInbox(id: older, title: "older.log")
        RecentFiles.rememberInbox(id: newer, title: "newer.log")
        let entries = RecentFiles.current()
        XCTAssertEqual(entries.map(\.title), ["newer.log", "older.log"])
        XCTAssertEqual(entries.first?.inboxID, newer)
        RecentFiles.removeInbox(newer)
        XCTAssertEqual(RecentFiles.current().map(\.inboxID), [older])
    }

    func testShareRejectsUTF16BOMAndPreservesSourceSuffixWhenSuggestedNameOmitsIt() throws {
        let utf16 = FileManager.default.temporaryDirectory.appendingPathComponent("bad-\(UUID().uuidString).txt")
        try Data([0xFF, 0xFE, 0x41, 0x00]).write(to: utf16, options: .withoutOverwriting)
        defer { try? FileManager.default.removeItem(at: utf16) }
        XCTAssertThrowsError(
            try ShareInbox.enqueue(file: utf16, suggestedName: utf16.lastPathComponent, transfer: ShareInbox.Transfer())
        ) { error in
            guard case ShareInbox.ImportError.unsupportedUnicodeEncoding = error else {
                return XCTFail("Unexpected error: \(error)")
            }
        }

        let json = FileManager.default.temporaryDirectory.appendingPathComponent("payload-\(UUID().uuidString).json")
        try Data("{}".utf8).write(to: json, options: .withoutOverwriting)
        defer { try? FileManager.default.removeItem(at: json) }
        XCTAssertThrowsError(
            try ShareInbox.enqueue(file: json, suggestedName: "payload", transfer: ShareInbox.Transfer())
        ) { error in
            guard case ShareInbox.ImportError.unsupportedFile = error else {
                return XCTFail("Unexpected error: \(error)")
            }
        }
    }

    func testRecentFilesResolvesFileBookmarkAndHandlesConcurrentAccess() async throws {
        let snapshot = RecentFiles.current()
        defer { RecentFiles.replace(snapshot) }
        RecentFiles.replace([])
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("recent-\(UUID().uuidString).txt")
        try Data("hello\n".utf8).write(to: url, options: .withoutOverwriting)
        defer { try? FileManager.default.removeItem(at: url) }
        let bookmark = try url.bookmarkData(options: .minimalBookmark)
        RecentFiles.rememberFile(path: url.path, title: url.lastPathComponent, bookmark: bookmark)
        let entry = try XCTUnwrap(RecentFiles.current().first)
        let resolved = try RecentFiles.resolve(entry)
        XCTAssertEqual(resolved.standardizedFileURL, url.standardizedFileURL)

        await withTaskGroup(of: Void.self) { group in
            for i in 0..<20 {
                group.addTask {
                    RecentFiles.rememberInbox(id: UUID(), title: "item-\(i).log")
                    _ = RecentFiles.current()
                }
            }
        }
        XCTAssertEqual(RecentFiles.current().count, 12)
    }

    @MainActor
    private func table(in view: UIView) -> UITableView? {
        if let table = view as? UITableView { return table }
        for subview in view.subviews {
            if let table = table(in: subview) { return table }
        }
        return nil
    }
}
#endif
