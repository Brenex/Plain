import Darwin
import Foundation

enum ShareInbox {
    static let groupIdentifier = "group.com.danielleiva.plain"

    struct Item: Sendable {
        let id: UUID
        let url: URL

        fileprivate init(id: UUID, url: URL) {
            self.id = id
            self.url = url
        }
    }

    enum ImportError: LocalizedError {
        case missingContainer
        case unsupportedFile
        case unsupportedUnicodeEncoding
        case fileChanged
        case storageFull

        var errorDescription: String? {
            switch self {
            case .missingContainer:
                return "Plain’s shared inbox is unavailable."
            case .unsupportedFile:
                return "Choose a supported plain-text file."
            case .unsupportedUnicodeEncoding:
                return "Convert UTF-16 or UTF-32 text to UTF-8 before opening it."
            case .fileChanged:
                return "The file changed while saving. Try sharing it again."
            case .storageFull:
                return "There isn’t enough space to save this file."
            }
        }
    }

    final class Transfer: @unchecked Sendable {
        private let lock = NSLock()
        enum CancelDisposition {
            case close
            case waitForCleanup
            case alreadyCommitted
        }

        private var isCancelled = false
        private var isCopying = false
        private var isCommitted = false

        func cancel() -> CancelDisposition {
            lock.lock()
            defer { lock.unlock() }
            guard !isCommitted else { return .alreadyCommitted }
            isCancelled = true
            return isCopying ? .waitForCleanup : .close
        }

        fileprivate func beginCopy() throws {
            lock.lock()
            defer { lock.unlock() }
            if isCancelled { throw CancellationError() }
            isCopying = true
        }

        func checkCancellation() throws {
            lock.lock()
            defer { lock.unlock() }
            if isCancelled { throw CancellationError() }
        }

        fileprivate func commit(_ publish: () throws -> Void) throws {
            lock.lock()
            defer { lock.unlock() }
            if isCancelled { throw CancellationError() }
            try publish()
            isCommitted = true
        }
    }

    static func pending() throws -> [Item] {
        let root = try inboxDirectory()
        try reapInterruptedTransfers(in: root)
        let folders = try FileManager.default.contentsOfDirectory(
            at: root,
            includingPropertiesForKeys: [.isDirectoryKey, .isSymbolicLinkKey, .creationDateKey],
            options: [.skipsHiddenFiles]
        )
        let sorted = folders.sorted {
            let first = (try? $0.resourceValues(forKeys: [.creationDateKey]).creationDate) ?? .distantPast
            let second = (try? $1.resourceValues(forKeys: [.creationDateKey]).creationDate) ?? .distantPast
            return first == second ? $0.lastPathComponent < $1.lastPathComponent : first < second
        }
        return try sorted.compactMap { folder in
            guard let id = UUID(uuidString: folder.lastPathComponent) else { return nil }
            do {
                let properties = try folder.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey])
                guard properties.isDirectory == true, properties.isSymbolicLink == false else { return nil }
                let files = try FileManager.default.contentsOfDirectory(
                    at: folder,
                    includingPropertiesForKeys: [.isRegularFileKey, .isSymbolicLinkKey]
                )
                guard files.count == 1, let file = files.first else { return nil }
                let fileProperties = try file.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey])
                guard fileProperties.isRegularFile == true, fileProperties.isSymbolicLink == false else { return nil }
                return Item(id: id, url: file)
            } catch CocoaError.fileNoSuchFile {
                return nil
            } catch CocoaError.fileReadNoSuchFile {
                return nil
            }
        }
    }

    static func remove(_ item: Item) throws {
        let folder = try inboxDirectory().appendingPathComponent(item.id.uuidString, isDirectory: true)
        do {
            try FileManager.default.removeItem(at: folder)
        } catch CocoaError.fileNoSuchFile {
            // Another app window may already have removed this item.
        }
        if pendingOpenID() == item.id { consumePendingOpen() }
    }

    /// The containing app registers this scheme and opens the shared copy.
    static func hostOpenURL(for id: UUID) -> URL? {
        var components = URLComponents()
        components.scheme = "plainviewer"
        components.host = "shared"
        components.path = "/\(id.uuidString)"
        return components.url
    }

    static func sharedFileID(from url: URL) -> UUID? {
        guard url.scheme?.lowercased() == "plainviewer", url.host?.lowercased() == "shared" else { return nil }
        return UUID(uuidString: url.path.trimmingCharacters(in: CharacterSet(charactersIn: "/")))
    }

    static func notePendingOpen(_ id: UUID) throws {
        let marker = try inboxDirectory().appendingPathComponent(".pending-open", isDirectory: false)
        try Data(id.uuidString.utf8).write(to: marker, options: .atomic)
    }

    static func pendingOpenID() -> UUID? {
        guard let root = try? inboxDirectory() else { return nil }
        let marker = root.appendingPathComponent(".pending-open", isDirectory: false)
        guard let data = try? Data(contentsOf: marker),
              let raw = String(data: data, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines),
              let id = UUID(uuidString: raw) else { return nil }
        return id
    }

    static func consumePendingOpen() {
        guard let root = try? inboxDirectory() else { return }
        try? FileManager.default.removeItem(at: root.appendingPathComponent(".pending-open", isDirectory: false))
    }

    @discardableResult
    static func enqueue(file source: URL, suggestedName: String?, transfer: Transfer) throws -> UUID {
        guard source.isFileURL else { throw ImportError.unsupportedFile }
        let name = safeName(suggestedName, fallback: source.lastPathComponent)
        let suffix = URL(fileURLWithPath: name).pathExtension.lowercased()
        guard suffix.isEmpty || suffix == "txt" || suffix == "log" else {
            throw ImportError.unsupportedFile
        }
        try transfer.beginCopy()
        let root = try inboxDirectory()
        let stagingLock = try openStagingLock(in: root)
        defer { close(stagingLock) }
        guard flock(stagingLock, LOCK_SH) == 0 else { throw posixFailure() }

        let id = UUID()
        let temporary = root.appendingPathComponent(".\(id.uuidString)", isDirectory: true)
        let committed = root.appendingPathComponent(id.uuidString, isDirectory: true)
        let manager = FileManager.default
        try manager.createDirectory(at: temporary, withIntermediateDirectories: false)
        defer { try? manager.removeItem(at: temporary) }

        let accessed = source.startAccessingSecurityScopedResource()
        defer { if accessed { source.stopAccessingSecurityScopedResource() } }

        let destination = temporary.appendingPathComponent(name, isDirectory: false)
        var coordinationError: NSError?
        var copyResult: Result<Void, Error>?
        NSFileCoordinator().coordinate(readingItemAt: source, options: [.withoutChanges], error: &coordinationError) { readable in
            copyResult = Result { try streamCopy(from: readable, to: destination, sniffForText: suffix.isEmpty, transfer: transfer) }
        }
        if let coordinationError { throw coordinationError }
        guard let copyResult else { throw ImportError.unsupportedFile }
        try copyResult.get()
        try transfer.commit { try manager.moveItem(at: temporary, to: committed) }
        return id
    }

    private static func inboxDirectory() throws -> URL {
        let manager = FileManager.default
        guard let group = manager.containerURL(forSecurityApplicationGroupIdentifier: groupIdentifier) else {
            throw ImportError.missingContainer
        }
        var directory = group.appendingPathComponent("ShareInbox", isDirectory: true)
        try manager.createDirectory(at: directory, withIntermediateDirectories: true, attributes: [
            .protectionKey: FileProtectionType.completeUntilFirstUserAuthentication
        ])
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        try directory.setResourceValues(values)
        return directory
    }

    private static func reapInterruptedTransfers(in root: URL) throws {
        let lock = try openStagingLock(in: root)
        defer { close(lock) }
        // Active writers hold shared locks. Process termination releases the lock automatically.
        guard flock(lock, LOCK_EX | LOCK_NB) == 0 else {
            if errno == EWOULDBLOCK { return }
            throw posixFailure()
        }
        let contents = try FileManager.default.contentsOfDirectory(at: root, includingPropertiesForKeys: nil)
        for url in contents {
            let name = url.lastPathComponent
            if name.hasPrefix("."), UUID(uuidString: String(name.dropFirst())) != nil {
                try FileManager.default.removeItem(at: url)
            }
        }
    }

    private static func openStagingLock(in root: URL) throws -> Int32 {
        let url = root.appendingPathComponent(".handoff-lock", isDirectory: false)
        let descriptor = url.withUnsafeFileSystemRepresentation { path in
            guard let path else { return Int32(-1) }
            return open(path, O_WRONLY | O_CREAT | O_NOFOLLOW, 0o600)
        }
        guard descriptor >= 0 else { throw posixFailure() }
        return descriptor
    }

    private static func posixFailure() -> POSIXError {
        POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
    }

    private static func safeName(_ suggestedName: String?, fallback: String) -> String {
        let fallbackExtension = URL(fileURLWithPath: fallback).pathExtension
        let candidates: [(name: String, preserveExtension: Bool)] = [
            suggestedName.map { ($0, true) },
            (fallback, false)
        ].compactMap { $0 }

        for (raw, preserveExtension) in candidates {
            var candidate = raw
            if preserveExtension,
               URL(fileURLWithPath: candidate).pathExtension.isEmpty,
               !fallbackExtension.isEmpty,
               (candidate + "." + fallbackExtension).utf8.count <= 255 {
                candidate += ".\(fallbackExtension)"
            }
            guard !candidate.isEmpty, candidate != ".", candidate != "..",
                  !candidate.contains("/"), !candidate.contains("\\"),
                  candidate.utf8.count <= 255,
                  candidate.unicodeScalars.allSatisfy({ !CharacterSet.controlCharacters.contains($0) })
            else { continue }
            return candidate
        }
        return "Shared File"
    }

    private static func streamCopy(
        from source: URL,
        to destination: URL,
        sniffForText: Bool,
        transfer: Transfer
    ) throws {
        let descriptor = source.withUnsafeFileSystemRepresentation { path in
            guard let path else { return Int32(-1) }
            return open(path, O_RDONLY | O_NOFOLLOW | O_NONBLOCK)
        }
        guard descriptor >= 0 else { throw ImportError.unsupportedFile }
        let input = FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
        defer { try? input.close() }

        var info = stat()
        guard fstat(descriptor, &info) == 0, info.st_mode & S_IFMT == S_IFREG else {
            throw ImportError.unsupportedFile
        }

        let outputDescriptor = destination.withUnsafeFileSystemRepresentation { path in
            guard let path else { return Int32(-1) }
            return open(path, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW, 0o600)
        }
        guard outputDescriptor >= 0 else { throw posixFailure() }
        let output = FileHandle(fileDescriptor: outputDescriptor, closeOnDealloc: true)
        defer { try? output.close() }
        try FileManager.default.setAttributes(
            [.protectionKey: FileProtectionType.completeUntilFirstUserAuthentication],
            ofItemAtPath: destination.path
        )

        var checkFirstChunk = sniffForText
        var leadingPrefix = Data()
        var checkedBOM = false
        var remaining = info.st_size
        while remaining > 0 {
            try transfer.checkCancellation()
            remaining -= try autoreleasepool {
                let request = Int(min(remaining, 64 * 1_024))
                guard let data = try input.read(upToCount: request), !data.isEmpty else {
                    throw ImportError.fileChanged
                }
                if !checkedBOM {
                    leadingPrefix.append(contentsOf: data.prefix(4 - leadingPrefix.count))
                    if leadingPrefix.starts(with: [0xFF, 0xFE]) || leadingPrefix.starts(with: [0xFE, 0xFF])
                        || leadingPrefix.starts(with: [0x00, 0x00, 0xFE, 0xFF]) {
                        throw ImportError.unsupportedUnicodeEncoding
                    }
                    if leadingPrefix.count >= 4 || Int64(data.count) >= remaining {
                        checkedBOM = true
                    }
                }
                if checkFirstChunk {
                    guard !data.contains(0) else { throw ImportError.unsupportedFile }
                    checkFirstChunk = false
                }
                try output.write(contentsOf: data)
                return Int64(data.count)
            }
        }

        var after = stat()
        guard fstat(descriptor, &after) == 0 else { throw posixFailure() }
        guard after.st_size == info.st_size,
              after.st_mtimespec.tv_sec == info.st_mtimespec.tv_sec,
              after.st_mtimespec.tv_nsec == info.st_mtimespec.tv_nsec
        else { throw ImportError.fileChanged }

        try transfer.checkCancellation()
        try output.synchronize()
        try output.close()
    }

    static func errorMessage(for error: Error) -> String {
        let failure = error as NSError
        if (failure.domain == NSCocoaErrorDomain && failure.code == NSFileWriteOutOfSpaceError)
            || (failure.domain == NSPOSIXErrorDomain && failure.code == Int(ENOSPC)) {
            return ImportError.storageFull.localizedDescription
        }
        if let cause = failure.userInfo[NSUnderlyingErrorKey] as? NSError, cause !== failure {
            return errorMessage(for: cause)
        }
        return failure.localizedDescription
    }
}
