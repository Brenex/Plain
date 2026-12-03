import OSLog
import PlainCore
import SwiftUI
import UniformTypeIdentifiers

@main
struct PlainApp: App {
    var body: some Scene {
        WindowGroup {
            LibraryView()
        }
    }
}

private struct OpenDocument {
    let id = UUID()
    let title: String
    let file: TextFile
    let inboxID: UUID?
}

private struct Failure: Identifiable {
    let id = UUID()
    let message: String
}

@MainActor
private struct LibraryView: View {
    @Environment(\.scenePhase) private var scenePhase
    @State private var document: OpenDocument?
    @State private var opening: UUID?
    @State private var openTask: Task<Void, Never>?
    @State private var choosing = false
    @State private var inbox: [ShareInbox.Item] = []
    @State private var inboxRevision = 0
    @State private var recents: [RecentFiles.Entry] = RecentFiles.current()
    @State private var pendingShareID: UUID?
    @State private var openingInboxID: UUID?
    @State private var failure: Failure?
    @State private var deletion: ShareInbox.Item?
    private let logger = OSLog(subsystem: "com.danielleiva.plain", category: .pointsOfInterest)

    var body: some View {
        NavigationStack {
            if let document {
                PlainViewer(document: document.file)
                    .id(document.id)
                    .navigationTitle(document.title)
                    .navigationBarTitleDisplayMode(.inline)
                    .toolbar {
                        ToolbarItem(placement: .topBarLeading) {
                            Button("Close", systemImage: "chevron.backward") { dismissViewer() }
                        }
                    }
            } else {
                List {
                    Section {
                        Button { choosing = true } label: {
                            Label("Open from Files", systemImage: "folder")
                        }
                        .accessibilityIdentifier("openFiles")
                    }
                    Section("Recent") {
                        if recents.isEmpty {
                            Text("Files you open appear here.").foregroundStyle(.secondary)
                        }
                        ForEach(recents) { item in
                            Button { openRecent(item) } label: {
                                Label {
                                    VStack(alignment: .leading, spacing: 2) {
                                        Text(item.title)
                                        Text(item.openedAt, format: .dateTime.month().day().hour().minute())
                                            .font(.caption)
                                            .foregroundStyle(.secondary)
                                    }
                                } icon: {
                                    Image(systemName: "clock")
                                }
                            }
                            .accessibilityIdentifier("recentFile")
                            .swipeActions {
                                if let inboxID = item.inboxID,
                                   let sharedItem = inbox.first(where: { $0.id == inboxID }) {
                                    Button("Delete", role: .destructive) { deletion = sharedItem }
                                } else {
                                    Button("Remove", role: .destructive) {
                                        RecentFiles.remove(id: item.id)
                                        recents = RecentFiles.current()
                                    }
                                }
                            }
                        }
                    }
                    if !unlistedInbox.isEmpty {
                        Section("Shared files") {
                            ForEach(unlistedInbox, id: \.id) { item in
                                Button { open(item.url, inboxID: item.id) } label: {
                                    Label(item.url.lastPathComponent, systemImage: "doc.text")
                                }
                                .swipeActions {
                                    Button("Delete", role: .destructive) { deletion = item }
                                }
                            }
                        }
                    }
                }
                .navigationTitle("Plain")
                .toolbar {
                    NavigationLink {
                        PrivacyView()
                    } label: {
                        Label("Privacy policy", systemImage: "hand.raised")
                    }
                }
            }
        }
        .overlay {
            if opening != nil {
                VStack(spacing: 12) {
                    ProgressView("Opening file…")
                    Button("Cancel") {
                        if let openingInboxID {
                            if pendingShareID == openingInboxID { pendingShareID = nil }
                            if ShareInbox.pendingOpenID() == openingInboxID { ShareInbox.consumePendingOpen() }
                        }
                        close()
                    }
                }
                .padding(24)
                .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 16))
            }
        }
        .fileImporter(isPresented: $choosing, allowedContentTypes: [.data]) { result in
            switch result {
            case .success(let url): open(url)
            case .failure(let error):
                if (error as NSError).code != NSUserCancelledError {
                    failure = Failure(message: error.localizedDescription)
                }
            }
        }
        .onOpenURL { url in
            if let id = ShareInbox.sharedFileID(from: url) {
                pendingShareID = id
                inboxRevision &+= 1
                return
            }
            guard url.isFileURL else { return }
            open(url)
        }
        .task(id: inboxRevision) {
            do {
                let items = try await Task.detached(priority: .utility) { try ShareInbox.pending() }.value
                try Task.checkCancellation()
                applyInbox(items)
            } catch is CancellationError {
            } catch {
                if !Task.isCancelled { failure = Failure(message: error.localizedDescription) }
            }
        }
        .onChange(of: scenePhase) { _, phase in
            if phase == .active { inboxRevision &+= 1 }
        }
        .alert(item: $failure) { item in
            Alert(title: Text("Unable to complete file operation"),
                  message: Text(item.message), dismissButton: .default(Text("OK")))
        }
        .confirmationDialog(
            "Delete this shared copy?",
            isPresented: Binding(get: { deletion != nil }, set: { if !$0 { deletion = nil } }),
            presenting: deletion
        ) { item in
            Button("Delete shared copy", role: .destructive) {
                Task {
                    do {
                        try await Task.detached(priority: .utility) { try ShareInbox.remove(item) }.value
                        RecentFiles.removeInbox(item.id)
                        recents = RecentFiles.current()
                        inboxRevision &+= 1
                    } catch { failure = Failure(message: error.localizedDescription) }
                }
            }
        }
    }

    private var unlistedInbox: [ShareInbox.Item] {
        let listed = Set(recents.compactMap(\.inboxID))
        return inbox.filter { !listed.contains($0.id) }
    }

    private func open(_ url: URL, inboxID: UUID? = nil) {
        if let inboxID, openingInboxID == inboxID, opening != nil { return }
        close()
        let request = UUID()
        opening = request
        openingInboxID = inboxID
        let title = url.lastPathComponent
        let bookmark = inboxID == nil ? securityScopedBookmark(for: url) : nil
        os_signpost(.event, log: logger, name: "OpenRequested")
        openTask = Task {
            await performOpen(request: request, url: url, title: title, inboxID: inboxID, bookmark: bookmark)
        }
    }

    private func openRecent(_ entry: RecentFiles.Entry) {
        if let inboxID = entry.inboxID, openingInboxID == inboxID, opening != nil { return }
        close()
        let request = UUID()
        opening = request
        openingInboxID = entry.inboxID
        os_signpost(.event, log: logger, name: "OpenRequested")
        openTask = Task {
            do {
                let url = try await Task.detached(priority: .utility) {
                    try RecentFiles.resolve(entry)
                }.value
                try Task.checkCancellation()
                guard opening == request else { return }
                let bookmark = entry.inboxID == nil ? (securityScopedBookmark(for: url) ?? entry.bookmark) : nil
                await performOpen(
                    request: request, url: url, title: url.lastPathComponent,
                    inboxID: entry.inboxID, bookmark: bookmark
                )
            } catch is CancellationError {
            } catch {
                guard opening == request else { return }
                if isMissingFileError(error) {
                    RecentFiles.remove(id: entry.id)
                    recents = RecentFiles.current()
                    failure = Failure(message: "That recent file is no longer available.")
                } else {
                    failure = Failure(message: error.localizedDescription)
                }
            }
            if opening == request {
                opening = nil
                openTask = nil
                openingInboxID = nil
            }
        }
    }

    private func performOpen(request: UUID, url: URL, title: String, inboxID: UUID?, bookmark: Data?) async {
        do {
            let file = try await TextFile.open(url: url, validateFileType: true)
            try Task.checkCancellation()
            guard opening == request else { return }
            document = OpenDocument(title: title, file: file, inboxID: inboxID)
            if let inboxID {
                RecentFiles.rememberInbox(id: inboxID, title: title)
            } else if let bookmark {
                RecentFiles.rememberFile(path: url.path, title: title, bookmark: bookmark)
            }
            recents = RecentFiles.current()
        } catch is CancellationError {
        } catch {
            if opening == request { failure = Failure(message: error.localizedDescription) }
        }
        if opening == request {
            opening = nil
            openTask = nil
            openingInboxID = nil
        }
    }

    private func isMissingFileError(_ error: Error) -> Bool {
        let failure = error as NSError
        if failure.domain == NSCocoaErrorDomain,
           failure.code == NSFileNoSuchFileError || failure.code == NSFileReadNoSuchFileError {
            return true
        }
        if failure.domain == NSPOSIXErrorDomain, failure.code == Int(ENOENT) {
            return true
        }
        if let underlying = failure.userInfo[NSUnderlyingErrorKey] as? NSError, underlying !== failure {
            return isMissingFileError(underlying)
        }
        return false
    }

    private func applyInbox(_ items: [ShareInbox.Item]) {
        inbox = items
        let visible = RecentFiles.current().filter { entry in
            guard let id = entry.inboxID else { return true }
            return items.contains { $0.id == id }
        }
        if visible != RecentFiles.current() { RecentFiles.replace(visible) }
        recents = visible
        considerPendingShare(in: items)
    }

    private func considerPendingShare(in items: [ShareInbox.Item]) {
        let id = pendingShareID ?? ShareInbox.pendingOpenID()
        guard let id, let item = items.first(where: { $0.id == id }) else { return }
        if document?.inboxID == id || openingInboxID == id {
            ShareInbox.consumePendingOpen()
            pendingShareID = nil
            return
        }
        ShareInbox.consumePendingOpen()
        pendingShareID = nil
        open(item.url, inboxID: item.id)
    }

    private func securityScopedBookmark(for url: URL) -> Data? {
        let accessed = url.startAccessingSecurityScopedResource()
        defer { if accessed { url.stopAccessingSecurityScopedResource() } }
        return try? url.bookmarkData(options: .minimalBookmark)
    }

    private func dismissViewer() {
        close()
        considerPendingShare(in: inbox)
    }

    private func close() {
        openTask?.cancel()
        openTask = nil
        opening = nil
        openingInboxID = nil
        document = nil
    }
}

private struct PrivacyView: View {
    private var publishedPolicy: URL? {
        guard let raw = Bundle.main.object(forInfoDictionaryKey: "PlainPrivacyPolicyURL") as? String,
              let url = URL(string: raw), url.scheme == "https", url.host != nil else { return nil }
        return url
    }

    var body: some View {
        List {
            Section("Your documents") {
                Text("Plain reads the files you choose on this device. The developer collects no document contents, search terms, identifiers, or usage analytics. Plain has no advertising or third-party tracking.")
                Text("When you open a file from Files, its provider controls storage and may download a copy to your device. Closing the viewer releases Plain’s access for that session.")
            }
            Section("Shared copies and preferences") {
                Text("Sharing a file to Plain saves a local copy and opens it. Swipe left on a shared copy in Recent or Shared files and choose Delete to remove the saved file. Recently opened files and display preferences stay on this device.")
            }
            if let publishedPolicy {
                Link("Published privacy policy", destination: publishedPolicy)
            }
        }
        .navigationTitle("Privacy policy")
    }
}
