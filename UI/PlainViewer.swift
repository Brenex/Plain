import PlainCore
import SwiftUI

@MainActor
struct PlainViewer: View {
    @Environment(\.scenePhase) private var scenePhase
    @StateObject private var model: ViewerModel
    @AppStorage("viewer.wrapsLines") private var wraps = false
    @AppStorage("viewer.syntaxHighlighting") private var highlightsSyntax = true
    @AppStorage("viewer.textPointSize") private var textPointSize = 15.0
    @State private var showsJump = false
    @State private var showsSearch = false
    @State private var lineInput = ""
    @State private var pinchOrigin: Double?

    init(document: TextFile) {
        _model = StateObject(wrappedValue: ViewerModel(document: document))
    }

    var body: some View {
        LineViewport(
            rows: model.rows,
            version: model.version,
            target: model.target,
            followsTail: model.isFollowing,
            tailClipsBeginning: model.tailClipsBeginning,
            wraps: wraps,
            textPointSize: CGFloat(textPointSize),
            highlights: highlightsSyntax ? model.highlights : [:],
            onEdge: model.approachEdge,
            onContinuation: model.showContinuation,
            onTextPointSize: { textPointSize = Double($0) }
        )
        .accessibilityHidden(model.tailPreview != nil)
        .overlay {
            if let preview = model.tailPreview {
                VStack(alignment: .leading, spacing: 8) {
                    Text("Tail preview. Line numbers are available after indexing.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .padding(.horizontal)
                    ScrollView(wraps ? .vertical : [.vertical, .horizontal]) {
                        Text(verbatim: preview)
                            .font(.system(size: textPointSize, design: .monospaced))
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .padding(.horizontal)
                            .accessibilityIdentifier("tailPreview")
                    }
                    .defaultScrollAnchor(.bottom)
                }
                .padding(.top, 8)
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
                .background(Color(uiColor: .systemBackground))
                .gesture(
                    MagnifyGesture()
                        .onChanged { value in
                            if pinchOrigin == nil { pinchOrigin = textPointSize }
                            let next = min(32, max(11, (pinchOrigin ?? textPointSize) * value.magnification))
                            let rounded = (next * 2).rounded() / 2
                            if rounded != textPointSize { textPointSize = rounded }
                        }
                        .onEnded { _ in pinchOrigin = nil }
                )
                .onDisappear { pinchOrigin = nil }
            } else if model.rows.isEmpty {
                if model.snapshot?.isComplete == true, model.snapshot?.byteCount == 0 {
                    ContentUnavailableView("Empty file", systemImage: "doc")
                } else if model.error == nil {
                    ProgressView("Opening text…")
                }
            }
        }
        .safeAreaInset(edge: .bottom, spacing: 0) { controls }
        .task(id: scenePhase) {
            guard scenePhase == .active else { return }
            await model.run()
        }
        .onChange(of: scenePhase) { _, phase in
            if phase != .active { model.cancelNavigation() }
        }
        .task(id: HighlightRequest(version: model.version, enabled: highlightsSyntax)) {
            guard highlightsSyntax else { return }
            await model.highlightVisibleWindow()
        }
        .onDisappear { model.cancelNavigation() }
        .alert("Jump to Line", isPresented: $showsJump) {
            TextField("Line number", text: $lineInput)
                .keyboardType(.numberPad)
                .accessibilityIdentifier("jumpLineInput")
            Button("Jump") { model.jump(to: lineInput) }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("Enter a line number starting at 1.")
        }
        .sheet(isPresented: $showsSearch) {
            SearchPanel(model: model, isPresented: $showsSearch)
        }
        .alert("File viewer", isPresented: Binding(
            get: { model.error != nil },
            set: { if !$0 { model.error = nil } }
        )) {
            Button("OK", role: .cancel) { model.error = nil }
        } message: {
            Text(model.error ?? "")
        }
    }

    private var controls: some View {
        VStack(spacing: 0) {
            if let issue = model.fileIssue {
                Label(issue, systemImage: "exclamationmark.circle")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding([.horizontal, .top], 8)
            } else if let progressText = model.progressText {
                HStack(spacing: 8) {
                    ProgressView()
                        .controlSize(.small)
                        .accessibilityHidden(true)
                    Text(progressText)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    Spacer()
                }
                .padding(.horizontal, 16)
                .padding(.top, 8)
                .accessibilityIdentifier("viewerProgress")
            }
            HStack {
                Button {
                    showsSearch = true
                } label: {
                    Label("Find", systemImage: "magnifyingglass")
                        .frame(minWidth: 44, minHeight: 44)
                        .contentShape(Rectangle())
                }
                .accessibilityIdentifier("findInFile")
                Spacer()
                Button {
                    lineInput = ""
                    showsJump = true
                } label: {
                    Label("Jump to Line", systemImage: "number")
                        .frame(minWidth: 44, minHeight: 44)
                        .contentShape(Rectangle())
                }
                .accessibilityIdentifier("jumpToLine")
                Spacer()
                Button {
                    model.setFollowing(!model.isFollowing)
                } label: {
                    Label(model.isFollowing ? "Pause Tail" : "Follow Tail",
                          systemImage: model.isFollowing ? "pause.fill" : "arrow.down.to.line")
                        .frame(minWidth: 44, minHeight: 44)
                        .contentShape(Rectangle())
                }
                .tint(model.isFollowing ? .accentColor : .primary)
                .accessibilityIdentifier("followTail")
                Spacer()
                Menu {
                    Toggle("Wrap Lines", isOn: $wraps)
                    Toggle("Syntax Highlighting", isOn: $highlightsSyntax)
                    Button("Smaller Text", systemImage: "textformat.size.smaller") {
                        textPointSize = max(11, textPointSize - 2)
                    }
                    .accessibilityIdentifier("smallerText")
                    Button("Larger Text", systemImage: "textformat.size.larger") {
                        textPointSize = min(32, textPointSize + 2)
                    }
                    .accessibilityIdentifier("largerText")
                    Picker("Encoding", selection: Binding(get: { model.encoding }, set: { model.selectEncoding($0) })) {
                        Text("UTF-8").tag(TextEncoding.utf8)
                        Text("Windows-1252").tag(TextEncoding.windows1252)
                        Text("ISO Latin-1").tag(TextEncoding.isoLatin1)
                    }
                    Button("Reload", systemImage: "arrow.clockwise") { model.reload() }
                } label: {
                    Label("Viewer Options", systemImage: "ellipsis.circle")
                        .frame(minWidth: 44, minHeight: 44)
                        .contentShape(Rectangle())
                }
                .accessibilityIdentifier("viewerOptions")
            }
            .labelStyle(.iconOnly)
            .font(.title3)
            .buttonStyle(.plain)
            .padding(.horizontal, 16)
            .padding(.vertical, 4)
        }
        .background(.bar)
    }
}

private struct HighlightRequest: Equatable {
    let version: Int
    let enabled: Bool
}

@MainActor
private struct SearchPanel: View {
    @ObservedObject var model: ViewerModel
    @Binding var isPresented: Bool
    @State private var query = ""
    @State private var regex = false
    @State private var caseSensitive = false
    @State private var request: SearchRequest?

    var body: some View {
        NavigationStack {
            List {
                Section {
                    TextField("Find in file", text: $query)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                        .submitLabel(.search)
                        .onSubmit(startSearch)
                        .accessibilityIdentifier("searchQuery")
                    Toggle("Regular Expression", isOn: $regex)
                    Toggle("Match Case", isOn: $caseSensitive)
                    Button("Find", action: startSearch).disabled(query.isEmpty)
                }
                Section("Matches") {
                    if let status = model.searchStatus {
                        Text(status)
                            .font(.callout)
                            .foregroundStyle(.secondary)
                    }
                    if model.isSearching {
                        Button("Stop Search") { request = nil }
                    }
                    ForEach(model.matches, id: \.lineNumber) { row in
                        Button {
                            model.showSearchResult(row)
                            isPresented = false
                        } label: {
                            VStack(alignment: .leading, spacing: 3) {
                                Text("Line \(row.lineNumber + 1)")
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                                Text(row.text.prefix(160))
                                    .font(.system(.body, design: .monospaced))
                                    .lineLimit(2)
                            }
                        }
                    }
                }
            }
            .navigationTitle("Find in File")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Done") { isPresented = false }
                }
            }
            .task(id: request) {
                guard let request else { return }
                await model.search(request)
            }
            .onAppear { model.clearSearch() }
        }
    }

    private func startSearch() {
        guard !query.isEmpty else { return }
        request = SearchRequest(text: query, regex: regex, caseSensitive: caseSensitive)
    }
}

private struct SearchRequest: Equatable {
    let id = UUID()
    let text: String
    let regex: Bool
    let caseSensitive: Bool
}

@MainActor
private final class ViewerModel: ObservableObject {
    private static let windowSize = 128
    private static let shift = 64
    private static let edgeDistance = 24
    private static let resultLimit = 100
    let document: TextFile

    @Published private(set) var rows: [TextRow] = []
    @Published private(set) var highlights: [Int: [TextHighlight]] = [:]
    @Published private(set) var version = 0
    @Published private(set) var target: Int?
    @Published private(set) var snapshot: FileSnapshot?
    @Published private(set) var tailPreview: String?
    @Published private(set) var tailClipsBeginning = false
    @Published private(set) var encoding: TextEncoding = .utf8
    @Published private(set) var isFollowing = false
    @Published private(set) var matches: [TextRow] = []
    @Published private(set) var searchStatus: String?
    @Published private(set) var isSearching = false
    @Published var error: String?
    @Published private(set) var fileIssue: String?

    private var windowStart: Int64 = 0
    private var pendingJump: Int64?
    private var navigationTask: Task<Void, Never>?
    private var navigationGeneration = 0
    private var isShiftScheduled = false
    private var reloadRequested = false
    private var refreshRequested = false
    private var reconciledRevision: Int64?
    private var tailWindowRevision: Int64?
    private var searchID: UUID?
    private var searchRevision: Int64?
    private var requestedEncoding: TextEncoding?
    private var idleTask: Task<Void, Never>?

    init(document: TextFile) {
        self.document = document
    }

    var progressText: String? {
        guard let snapshot, !snapshot.isComplete else { return nil }
        if let pendingJump { return "Indexing to line \(pendingJump + 1)…" }
        let percent = snapshot.byteCount > 0
            ? Int(100 * Double(snapshot.indexedBytes) / Double(snapshot.byteCount)) : 0
        return "Indexing \(min(100, percent))%"
    }

    func run() async {
        let clock = ContinuousClock()
        // The initial snapshot already owns a coordinated source. Refresh immediately on resume.
        var lastRefresh = reconciledRevision == nil ? clock.now : clock.now - .seconds(1)
        var retryDelay: Duration = .milliseconds(100)
        var current = await document.snapshot()
        guard !Task.isCancelled else { return }
        snapshot = current
        encoding = current.encoding
        var publishedAt = clock.now
        while !Task.isCancelled {
            do {
                let refresh = refreshRequested || reloadRequested || (lastRefresh.duration(to: clock.now) >= .seconds(1))
                let manualReload = reloadRequested
                if refresh {
                    refreshRequested = false
                    lastRefresh = clock.now
                    current = try await document.refresh(forceReindex: manualReload)
                    reloadRequested = false
                    try Task.checkCancellation()
                }
                if let requestedEncoding {
                    self.requestedEncoding = nil
                    current = await document.selectEncoding(requestedEncoding)
                    try Task.checkCancellation()
                    encoding = current.encoding
                }

                let revisionChanged = reconciledRevision != current.revision || manualReload
                // Index small live appends before updating the window so numbered tail follow does not flash tailPreview.
                if !revisionChanged || (isFollowing && !rows.isEmpty && !manualReload), !current.isComplete {
                    current = try await document.index(maxBytes: rows.isEmpty ? 16 * 1024 : 256 * 1024)
                    try Task.checkCancellation()
                    if rows.isEmpty || snapshot?.revision != current.revision
                        || snapshot?.isComplete != current.isComplete
                        || publishedAt.duration(to: clock.now) >= .milliseconds(100) {
                        snapshot = current
                        publishedAt = clock.now
                    }
                }

                if reconciledRevision != current.revision || manualReload {
                    try await reloadWindow(for: current)
                }

                if let pendingJump, pendingJump < current.lineCount {
                    self.pendingJump = nil
                    navigate(to: pendingJump)
                } else if let pendingJump, current.isComplete {
                    self.pendingJump = nil
                    error = "Line \(pendingJump + 1) is outside this file."
                }

                if navigationTask == nil, current.lineCount > 0 {
                    if isFollowing, !current.isComplete, tailPreview == nil {
                        try await updateTailPreview(revision: current.revision)
                    }
                    if isFollowing, current.isComplete,
                       tailPreview != nil || tailWindowRevision != current.revision
                        || rows.last?.lineNumber != current.lineCount - 1 {
                        try await load(
                            start: max(0, current.lineCount - Int64(Self.windowSize)),
                            targetLine: current.lineCount - 1,
                            expectedRevision: current.revision
                        )
                        tailPreview = nil
                    } else if !isFollowing,
                              let last = rows.last,
                              rows.count < Self.windowSize,
                              snapshot?.indexedBytes == current.indexedBytes,
                              last.lineNumber < current.lineCount - 1 || (rows.count == 1 && !current.isComplete) {
                        try await load(start: windowStart, expectedRevision: current.revision)
                    } else if rows.isEmpty {
                        try await load(start: 0, expectedRevision: current.revision)
                    }
                }

                retryDelay = .milliseconds(100)
                if refresh, fileIssue != nil { fileIssue = nil }
                if current.isComplete {
                    try await idleSleep(.milliseconds(250))
                } else {
                    await Task.yield()
                }
            } catch is CancellationError {
                return
            } catch TextFileError.fileChanged {
                refreshRequested = true
                do { try await Task.sleep(for: retryDelay) } catch { return }
                retryDelay = min(.seconds(1), retryDelay * 2)
            } catch {
                guard !Task.isCancelled else { return }
                reportFileIssue(error)
                do { try await Task.sleep(for: .seconds(1)) } catch { return }
            }
        }
    }

    private func reloadWindow(for current: FileSnapshot) async throws {
        snapshot = current
        cancelNavigation()
        if isFollowing, !current.isComplete {
            try await updateTailPreview(revision: current.revision)
            reconciledRevision = current.revision
            return
        }
        guard current.lineCount > 0 else {
            tailPreview = nil
            install([], start: 0, target: nil)
            reconciledRevision = current.revision
            return
        }
        let target = isFollowing ? current.lineCount - 1 : nil
        let start = target.map { max(0, $0 - Int64(Self.windowSize) + 1) }
            ?? min(windowStart, max(0, current.lineCount - Int64(Self.windowSize)))
        try await load(start: start, targetLine: target, expectedRevision: current.revision, preservingFragments: false)
        reconciledRevision = current.revision
    }

    private func reportFileIssue(_ failure: Error) {
        let message = failure.localizedDescription
        guard fileIssue != message else { return }
        fileIssue = message
        error = message
    }

    private func updateTailPreview(revision: Int64) async throws {
        let preview = try await document.tailPreview(maxBytes: 4 * 1024)
        guard !Task.isCancelled, isFollowing, snapshot?.revision == revision else { return }
        if preview != tailPreview { tailPreview = preview }
    }

    func approachEdge(first: Int, last: Int, movingDown: Bool) {
        guard !isFollowing, !isShiftScheduled, navigationTask == nil, let snapshot else { return }
        let start: Int64
        if !movingDown, first < Self.edgeDistance, windowStart > 0 {
            start = max(0, windowStart - Int64(Self.shift))
        } else if movingDown, rows.count - 1 - last < Self.edgeDistance,
                  let lastLine = rows.last?.lineNumber, lastLine < snapshot.lineCount - 1 {
            start = min(windowStart + Int64(min(first, Self.shift)), max(0, snapshot.lineCount - Int64(Self.windowSize)))
        } else {
            return
        }
        guard start != windowStart else { return }
        isShiftScheduled = true
        let generation = navigationGeneration
        // UIKit can report an edge during a layout pass. Publish after that pass.
        Task { [weak self] in
            guard let self else { return }
            self.isShiftScheduled = false
            guard !self.isFollowing, self.navigationTask == nil, self.navigationGeneration == generation else { return }
            self.startNavigation(start: start)
        }
    }

    func jump(to line: String) {
        guard let oneBased = Int64(line.trimmingCharacters(in: .whitespacesAndNewlines)), oneBased > 0 else {
            error = "Enter a positive line number."
            return
        }
        setFollowing(false)
        pendingJump = nil
        if let snapshot, oneBased <= snapshot.lineCount {
            navigate(to: oneBased - 1)
        } else if snapshot?.isComplete == true {
            error = "Line \(oneBased) is outside this file."
        } else {
            pendingJump = oneBased - 1
        }
    }

    func setFollowing(_ enabled: Bool) {
        guard enabled != isFollowing else { return }
        cancelNavigation()
        pendingJump = nil
        isFollowing = enabled
        if !enabled {
            tailPreview = nil
            tailClipsBeginning = false
            tailWindowRevision = nil
        }
        if enabled, let snapshot, snapshot.isComplete, snapshot.lineCount > 0 {
            startNavigation(
                start: max(0, snapshot.lineCount - Int64(Self.windowSize)),
                targetLine: snapshot.lineCount - 1
            )
        }
        wakeRunLoop()
    }

    func reload() {
        reloadRequested = true
        wakeRunLoop()
    }

    func selectEncoding(_ encoding: TextEncoding) {
        guard encoding != self.encoding else { return }
        requestedEncoding = encoding
        wakeRunLoop()
    }

    private func wakeRunLoop() {
        idleTask?.cancel()
        idleTask = nil
    }

    private func idleSleep(_ duration: Duration) async throws {
        let sleep = Task<Void, Never> { _ = try? await Task.sleep(for: duration) }
        idleTask = sleep
        await withTaskCancellationHandler {
            await sleep.value
        } onCancel: {
            sleep.cancel()
        }
        idleTask = nil
        try Task.checkCancellation()
    }

    func cancelNavigation() {
        navigationGeneration &+= 1
        navigationTask?.cancel()
        navigationTask = nil
    }

    func showContinuation(_ row: TextRow) {
        guard let nextOffset = row.nextByteOffset, let snapshot else { return }
        setFollowing(false)
        pendingJump = nil
        cancelNavigation()
        let generation = navigationGeneration
        navigationTask = Task { [weak self] in
            guard let self else { return }
            defer { self.finishNavigation(generation) }
            do {
                guard let next = try await self.document.rowContinuation(line: row.lineNumber, atByteOffset: nextOffset) else {
                    return
                }
                try Task.checkCancellation()
                guard self.snapshot?.revision == snapshot.revision,
                      let index = self.rows.firstIndex(where: {
                          $0.lineNumber == row.lineNumber && $0.byteOffset == row.byteOffset
                      }) else { return }
                var updated = self.rows
                updated[index] = next
                self.install(updated, start: self.windowStart, target: index)
            } catch is CancellationError {
            } catch TextFileError.fileChanged {
                if !Task.isCancelled { self.refreshRequested = true }
            } catch {
                if !Task.isCancelled { self.reportFileIssue(error) }
            }
        }
    }

    func highlightVisibleWindow() async {
        let current = version
        let result = await SyntaxHighlighting.highlight(rows)
        guard !Task.isCancelled, current == version else { return }
        highlights = result
    }

    func clearSearch() {
        searchID = nil
        searchRevision = nil
        isSearching = false
        matches = []
        searchStatus = nil
    }

    func search(_ request: SearchRequest) async {
        searchID = request.id
        matches = []
        isSearching = true
        searchStatus = "Searching…"
        var line: Int64 = 0
        var nextByteOffset: Int64?
        var skipped = 0
        var timedOut = 0
        defer {
            if searchID == request.id {
                isSearching = false
                if Task.isCancelled { searchStatus = "Search stopped." }
            }
        }
        let revision = await document.snapshot().revision
        guard !Task.isCancelled, searchID == request.id else { return }
        searchRevision = revision
        let query = SearchQuery(
            request.text,
            mode: request.regex ? .regularExpression : .literal,
            caseSensitive: request.caseSensitive
        )
        do {
            while !Task.isCancelled, searchID == request.id {
                let current = await document.snapshot()
                guard current.revision == revision else {
                    searchStatus = "File changed. Run the search again."
                    return
                }
                if line >= current.lineCount, !current.isComplete {
                    searchStatus = "Searching as the file is indexed…"
                    try await Task.sleep(for: .milliseconds(150))
                    continue
                }
                let page = try await document.search(
                    query, fromLine: line, maxResults: Self.resultLimit - matches.count,
                    maxLines: 128, fromByteOffset: nextByteOffset
                )
                try Task.checkCancellation()
                guard searchID == request.id else { return }
                guard await document.snapshot().revision == revision else {
                    searchStatus = "File changed. Run the search again."
                    return
                }
                let advanced = page.nextLine != line || page.nextByteOffset != nextByteOffset
                matches += page.rows
                skipped += page.skippedLongLines
                timedOut += page.timedOutLines
                line = page.nextLine
                nextByteOffset = page.nextByteOffset
                if matches.count >= Self.resultLimit {
                    searchStatus = "Showing the first \(Self.resultLimit) matches."
                    return
                }
                if page.isComplete, current.isComplete {
                    let summary = matches.isEmpty ? "No matches found." : "\(matches.count) matching lines."
                    searchStatus = summary
                        + (skipped > 0 ? " Long lines with incomplete coverage: \(skipped)." : "")
                        + (timedOut > 0 ? " Lines exceeding the regex time limit: \(timedOut)." : "")
                    return
                }
                if advanced {
                    searchStatus = "Searched through line \(line.formatted())."
                    await Task.yield()
                } else {
                    searchStatus = "Searching as the file is indexed…"
                    try await Task.sleep(for: .milliseconds(150))
                }
            }
        } catch is CancellationError {
        } catch {
            guard searchID == request.id else { return }
            searchStatus = error.localizedDescription
        }
    }

    func showSearchResult(_ row: TextRow) {
        guard let snapshot, snapshot.revision == searchRevision else {
            jump(to: String(row.lineNumber + 1))
            return
        }
        setFollowing(false)
        pendingJump = nil
        navigate(to: row.lineNumber, targetOffset: row.byteOffset)
    }

    private func navigate(to line: Int64, targetOffset: Int64? = nil) {
        startNavigation(start: max(0, line - Int64(Self.edgeDistance)), targetLine: line, targetOffset: targetOffset)
    }

    private func startNavigation(start: Int64, targetLine: Int64? = nil, targetOffset: Int64? = nil) {
        guard let revision = snapshot?.revision else { return }
        cancelNavigation()
        let generation = navigationGeneration
        navigationTask = Task { [weak self] in
            guard let self else { return }
            defer { self.finishNavigation(generation) }
            do {
                try await self.load(
                    start: start, targetLine: targetLine, targetOffset: targetOffset, expectedRevision: revision
                )
            } catch is CancellationError {
            } catch TextFileError.fileChanged {
                if !Task.isCancelled {
                    if let targetLine, !self.isFollowing { self.pendingJump = targetLine }
                    self.refreshRequested = true
                }
            } catch {
                if !Task.isCancelled { self.reportFileIssue(error) }
            }
        }
    }

    private func finishNavigation(_ generation: Int) {
        if navigationGeneration == generation { navigationTask = nil }
    }

    private func load(
        start: Int64, targetLine: Int64? = nil, targetOffset: Int64? = nil,
        expectedRevision: Int64, preservingFragments: Bool = true
    ) async throws {
        let generation = navigationGeneration
        var next = try await document.rows(start: start, count: Self.windowSize)
        let target = targetLine.flatMap { line in next.firstIndex(where: { $0.lineNumber == line }) }
        var clipsBeginning = false
        var capturedTail = false
        if let target, let targetLine {
            if isFollowing, let tail = try await document.tailRow(), tail.lineNumber == targetLine {
                clipsBeginning = tail.byteOffset > next[target].byteOffset
                capturedTail = true
                next[target] = tail
            } else if let targetOffset, targetOffset > next[target].byteOffset,
                      let fragment = try await document.rowContinuation(line: targetLine, atByteOffset: targetOffset) {
                next[target] = fragment
            }
        }
        try Task.checkCancellation()
        guard generation == navigationGeneration, snapshot?.revision == expectedRevision else { return }
        if targetLine == nil, preservingFragments {
            let previous = Dictionary(uniqueKeysWithValues: rows.map { ($0.lineNumber, $0) })
            for index in next.indices {
                let row = next[index]
                if let old = previous[row.lineNumber], old.byteOffset > row.byteOffset { next[index] = old }
            }
        }
        if target == nil, rows.count == next.count, zip(rows, next).allSatisfy({ pair in
            let (old, new) = pair
            return old.byteOffset == new.byteOffset && old.text == new.text && old.nextByteOffset == new.nextByteOffset
        }) { return }
        tailClipsBeginning = clipsBeginning
        if capturedTail { tailWindowRevision = expectedRevision }
        install(next, start: start, target: target)
    }

    private func install(_ rows: [TextRow], start: Int64, target: Int?) {
        windowStart = start
        highlights = [:]
        self.target = target
        self.rows = rows
        version &+= 1
    }
}
