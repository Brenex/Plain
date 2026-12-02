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
                            Button("Close", systemImage: "chevron.backward") { close() }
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
                    Section("Shared files") {
                        if inbox.isEmpty {
                            Text("Files you share to Plain appear here.").foregroundStyle(.secondary)
                        }
                        ForEach(inbox, id: \.id) { item in
                            Button { open(item.url) } label: {
                                Label(item.url.lastPathComponent, systemImage: "doc.text")
                            }
                            .swipeActions {
                                Button("Delete", role: .destructive) { deletion = item }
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
                    Button("Cancel") { close() }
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
            guard url.isFileURL else { return }
            open(url)
        }
        .task(id: inboxRevision) {
            do {
                let items = try await Task.detached(priority: .utility) { try ShareInbox.pending() }.value
                try Task.checkCancellation()
                inbox = items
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
                        inboxRevision &+= 1
                    } catch { failure = Failure(message: error.localizedDescription) }
                }
            }
        }
    }

    private func open(_ url: URL) {
        close()
        let request = UUID()
        opening = request
        os_signpost(.event, log: logger, name: "OpenRequested")
        openTask = Task {
            do {
                let file = try await TextFile.open(url: url, validateFileType: true)
                try Task.checkCancellation()
                guard opening == request else { return }
                document = OpenDocument(title: url.lastPathComponent, file: file)
            } catch is CancellationError {
            } catch {
                if opening == request { failure = Failure(message: error.localizedDescription) }
            }
            if opening == request {
                opening = nil
                openTask = nil
            }
        }
    }

    private func close() {
        openTask?.cancel()
        openTask = nil
        opening = nil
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
                Text("Sharing a file to Plain saves a local copy. Swipe left on the copy in Shared files and choose Delete to remove it. Display preferences stay on this device.")
            }
            if let publishedPolicy {
                Link("Published privacy policy", destination: publishedPolicy)
            }
        }
        .navigationTitle("Privacy policy")
    }
}
