# Plain

Plain is a read-only iPhone and iPad viewer for text and log files. Open `Plain.xcodeproj`, choose the **Plain** scheme and an iOS 17 or later destination, and run. The project includes the app, an embedded Share extension, a local Swift package, and hosted XCTest cases. It has no external package dependencies.

**Open from Files** reads the selected document in place. **Share → Plain** saves a local copy, attempts to open Plain directly (falling back to a manual open prompt), and records opened items under **Recent** (with older unpinned shared copies remaining removable under **Shared files**). Open the original through Files to follow a writer. Select **Follow Tail** to track appended text, **Jump to Line** for a one-based line number, or **Viewer Options** (or pinch) to change wrapping, highlighting, text size, or encoding.

## Engineering contracts

Each role used GPT-6.2 Sol. The platform worker took the QA assignment after completing the platform contract. The integration layer owns the app lifecycle, project, signing settings, and the handoff tests.

| Role | Owns | Contract and acceptance |
| --- | --- | --- |
| Systems & I/O Architect | `PlainCore`, file generations, byte offsets, encoding and search cursors | Return a readable prefix after bounded initial I/O. Publish a block’s offsets after its write succeeds. Every row, read and search page has a bound. Report partial search coverage and mutation. [Systems specification](Architecture/Systems.md) |
| UI & Virtualized Rendering Engineer | `PlainViewer(document:)`, viewport, navigation, coloring and tail controls | Keep at most 128 logical rows in the window. Show provisional content while indexing. Preserve a visible anchor during window shifts, honor the latest navigation request, and publish search results for the current revision. [Rendering specification](Architecture/Rendering.md) |
| iOS Platform & App Store Specialist | Type registration, scoped URL entry, Share extension, App Group and privacy manifests | Read user-selected documents in place. Publish shared copies only after complete transfer. Surface unsupported inputs, cancellation and write failures. Validate host/provider combinations on device. [Platform specification](Architecture/Platform.md) |
| QA & Performance Verification Lead | Deterministic fixtures, hosted metrics, device traces and release criteria | Verify bytes and line numbers before judging speed. Record simulator evidence separately from release hardware. Require the specified latency, footprint, scaling and hitch results. [Verification specification](Architecture/Verification.md) |

## Data flow and ownership

```mermaid
flowchart LR
    F[Files or document open] --> O[Open scoped URL]
    H[Sharing host] --> E[Share extension]
    E -->|64 KiB copy and atomic rename| G[App Group inbox]
    G --> O
    O --> R[TextFile actor]
    R -->|64 KiB memchr scan| I[64-bit line offsets]
    I --> R
    R -->|Bounded TextRow fragments| V[MainActor window and UIKit cells]
    R -->|Immutable search context| S[Search worker actor]
    S -->|Matches and resume cursor| V
```

| Value | Meaning and lifetime |
| --- | --- |
| `ScopedSource`, `SourceFile` | The reader owns the security-scope lifetime and an open regular-file descriptor. A search retains its source generation until its bounded page finishes. Positional reads keep independent cursors. |
| `FileSnapshot` | `Int64` byte count, indexed high-water mark, exposed line count, completion, selected encoding and revision. A revision change invalidates outstanding UI/search work. UI line 1 corresponds to core line 0. |
| `LineOffsets` | Entry zero is 0. Each LF adds its succeeding byte’s offset. The index lives in RAM on the small path and in a private unlinked temporary file on the large path. Closing the final descriptor reclaims it. |
| `TextRow` | Logical line number, absolute first source-byte offset, decoded fragment, optional next byte offset. A line can span any number of fragments. The UI keeps one current fragment per visible logical row. |
| `SearchPage` | At most one hit per logical line, a resume line and optional intra-line byte offset, completion, and counts of skipped or timed-out regex subjects. Match coordinates used for coloring are UTF-16 ranges local to the decoded fragment. |

**Cost model.** Up to 256 KiB of source takes the in-memory path. Even an all-LF file at that cutoff needs only about 2 MiB of in-memory offsets plus array capacity. Above the cutoff the indexer reads 64 KiB at a time. Its densest input block produces at most 65,536 offsets, or 512 KiB of entries. Temporary storage for a complete large-file index is `8 × (LF count + 1)` bytes. A 4 GiB log with 256-byte LF-terminated records needs about 128 MiB of index space. Full indexing takes O(file bytes) work. Indexed jumps seek directly to the requested offset. A jump beyond the published prefix waits for the scan. Share imports also need disk space for a complete local copy.

**Concurrency.** File open and provider coordination run off the main actor. The reader serializes index writes, refreshes and page reads. A second serial worker evaluates user searches against a captured source and index. The renderer requests bounded windows, cancels stale navigation and colors a window on a utility task. UIKit layout, cell updates and accessibility run on the main actor. The Share extension is a separate process. Its only durable handoff is the published inbox directory.

**Search and mutation boundaries.** Literal search traverses oversized lines in overlapping windows. Unicode regexes run on complete lines up to 64 KiB, with a cooperative per-line time budget. The UI reports oversized and timed-out lines. LF and CRLF delimit records in UTF-8, Windows-1252 and ISO-8859-1. When a large file grows on the same inode, prefix samples let the reader reuse offsets for append-only logs. An unrelated rewrite outside those samples followed by growth can evade detection. **Reload** rebuilds from byte zero. Files providers control download latency and third-party Share Sheet eligibility.

## Build and verify

```sh
# Core correctness, including a sparse file with a line offset above UInt32.max.
PLAIN_LARGE_TESTS=1 swift test -c release

# Hosted correctness checks and XCTest metrics. Use an installed simulator's ID.
xcodebuild test -project Plain.xcodeproj -scheme Plain \
  -destination "platform=iOS Simulator,id=$SIMULATOR_ID" -parallel-testing-enabled NO
```

Generate and install the physical 1 GiB and 4 GiB fixtures as described in the verification specification before running the full performance suite. The ordinary simulator run skips fixture-dependent measurements when the files are absent. The hosted integration test publishes a shared copy, modifies its source, opens the copy, and verifies a numbered Unicode row through UIKit. A second integration test compares streaming SHA-256 digests after a 4 GiB inbox transfer. The verification specification includes the measured simulator results and outstanding device gates.

For distribution, select your signing team for both targets, register the bundle IDs and App Group, and configure the published HTTPS privacy-policy URL with the `PLAIN_PRIVACY_POLICY_URL` build setting. The library screen includes an offline policy. Supply the matching URL, support contact, review notes and screenshots in App Store Connect. Sign and validate the distribution archive and complete the real-device gates before submitting. [Apple App Review Guidelines](https://developer.apple.com/app-store/review/guidelines/)
