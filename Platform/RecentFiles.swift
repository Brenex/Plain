import Foundation

enum RecentFiles {
    struct Entry: Codable, Identifiable, Equatable {
        var id: String
        var title: String
        var openedAt: Date
        var bookmark: Data?
        var inboxID: UUID?
    }

    private static let storageKey = "library.recentFiles"
    private static let limit = 12
    private static let lock = NSLock()

    static func current() -> [Entry] {
        lock.lock()
        defer { lock.unlock() }
        return lockedCurrent()
    }

    static func rememberFile(path: String, title: String, bookmark: Data) {
        remember(Entry(
            id: "file:\(path)",
            title: title,
            openedAt: Date(),
            bookmark: bookmark,
            inboxID: nil
        ))
    }

    static func rememberInbox(id: UUID, title: String) {
        remember(Entry(
            id: "inbox:\(id.uuidString)",
            title: title,
            openedAt: Date(),
            bookmark: nil,
            inboxID: id
        ))
    }

    static func remove(id: String) {
        lock.lock()
        defer { lock.unlock() }
        lockedStore(lockedCurrent().filter { $0.id != id })
    }

    static func removeInbox(_ id: UUID) {
        lock.lock()
        defer { lock.unlock() }
        lockedStore(lockedCurrent().filter { $0.inboxID != id })
    }

    static func replace(_ entries: [Entry]) {
        lock.lock()
        defer { lock.unlock() }
        lockedStore(entries)
    }

    static func resolve(_ entry: Entry) throws -> URL {
        if let inboxID = entry.inboxID {
            guard let item = try ShareInbox.pending().first(where: { $0.id == inboxID }) else {
                throw CocoaError(.fileNoSuchFile)
            }
            return item.url
        }
        guard let bookmark = entry.bookmark else { throw CocoaError(.fileNoSuchFile) }
        var stale = false
        let url = try URL(resolvingBookmarkData: bookmark, bookmarkDataIsStale: &stale)
        if stale {
            let accessed = url.startAccessingSecurityScopedResource()
            defer { if accessed { url.stopAccessingSecurityScopedResource() } }
            if let refreshed = try? url.bookmarkData(options: .minimalBookmark) {
                lock.lock()
                var entries = lockedCurrent()
                if let index = entries.firstIndex(where: { $0.id == entry.id }) {
                    entries[index].bookmark = refreshed
                    entries[index].title = url.lastPathComponent
                    lockedStore(entries)
                }
                lock.unlock()
            }
        }
        return url
    }

    private static func remember(_ entry: Entry) {
        lock.lock()
        defer { lock.unlock() }
        var entries = lockedCurrent().filter { $0.id != entry.id }
        var updated = entry
        updated.openedAt = Date()
        entries.insert(updated, at: 0)
        if entries.count > limit { entries = Array(entries.prefix(limit)) }
        lockedStore(entries)
    }

    private static func lockedCurrent() -> [Entry] {
        guard let data = UserDefaults.standard.data(forKey: storageKey),
              let entries = try? JSONDecoder().decode([Entry].self, from: data) else { return [] }
        return entries
    }

    private static func lockedStore(_ entries: [Entry]) {
        guard let data = try? JSONEncoder().encode(entries) else { return }
        UserDefaults.standard.set(data, forKey: storageKey)
    }
}
