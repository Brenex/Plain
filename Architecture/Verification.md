# Performance and release verification

## Observed results · December 1, 2026

Xcode 27.2 built the iOS 17+ app and embedded Share extension into an unsigned arm64 Release archive. Both bundled privacy manifests, the processed document type declarations, and the Share extension entry point were present. Thirteen optimized Swift package tests passed on macOS. All 18 hosted tests passed on the iOS 18.5 iPhone 16 Pro simulator with the large fixtures enabled.

| Simulator measurement | Observed result |
| --- | --- |
| Open a 120,000-byte local log and return its first 40 rows | 6.89 ms p95 over 20 measured iterations |
| Fully index the allocated 4 GiB log, read sample viewports, and confirm the tail | 3.653 s and 3.658 s in the two measured iterations |
| XCTest peak physical memory during those 4 GiB iterations | 39,258,752 bytes (37.44 MiB) in both |
| Independent 5 ms physical-footprint samples while indexing 1 GiB and 4 GiB | Both peaks were 36,653,696 bytes (34.96 MiB), with 204 and 742 samples respectively |
| Shared-inbox transfer integrity | Copied 4 GiB through the extension’s production transfer code and verified the complete source and destination SHA-256 digests |
| Shared copy to UIKit | Opened a retained copy after changing the original and verified the visible numbered row and its Unicode text |

These measurements used the Debug hosted test binary and locally materialized files. They cover reader timing and shared copy code. End-to-end first frame, system share-host activation, real provider behavior, extension-process memory pressure and ProMotion frame pacing require the physical-device runs below.

## Fixtures

From the repository root, generate the files on a volume with at least 6 GiB free.

```sh
root="$(mktemp -d)/PlainPerformanceFixtures"
python3 Tools/fixtures.py generate "$root"
du -h "$root"/steady-*.log
```

The default produces physical 1 GiB and 4 GiB logs, a 128 KiB log, and an adversarial corpus. Pass `--sizes 1 2 3 4` to generate every size. Use `--adversarial-only` for the small log and edge cases. The generator writes every byte, checks the logical size and allocated block count, and refuses to overwrite fixtures. It uses 256-byte records, so the full line counts are exactly 4,194,304 for 1 GiB and 16,777,216 for 4 GiB.

For a simulator smoke run, install and launch Plain, then put the fixture directory inside its Documents folder. For a signed physical device, copy the same folder with Files to **On My iPhone → Plain → PlainPerformanceFixtures**. Use locally materialized files for the performance gates. Keep at least 10 GiB free on-device after fixture placement for the 4 GiB Share Sheet test and possible provider staging.

```sh
container="$(xcrun simctl get_app_container booted com.danielleiva.plain data)"
ditto "$root" "$container/Documents/PlainPerformanceFixtures"
```

## Hosted XCTest

Run the hosted suite in Release without code coverage, sanitizers, or a debugger. Record the device ID and build alongside the result bundle.

```sh
xcodebuild test \
  -project Plain.xcodeproj -scheme Plain -configuration Release \
  -destination "platform=iOS,id=$DEVICE_ID" \
  -parallel-testing-enabled NO -enableCodeCoverage NO \
  -only-testing:PlainTests/PlainPerformanceTests \
  -resultBundlePath /tmp/Plain-physical-performance.xcresult
```

| Case | Workload | Evidence and gates |
| --- | --- | --- |
| Small open | Open a local log under 256 KiB and load its first 40 rows, 20 measured iterations | `XCTClockMetric`, `XCTMemoryMetric`, and a reader-ready p95 of at most 75 ms on device. |
| Large scan and viewport | Open the 4 GiB fixture, check first rows before full index completion, scan to EOF, request 48 rows per 256 MiB, then read the last row and tail | `XCTClockMetric` and `XCTMemoryMetric`, plus content and progress assertions. Require at most 90 seconds for each measured iteration on the reference device. |
| Peak and scaling | Run the scan and viewport workload against 1 GiB and 4 GiB. Sample the test host’s physical footprint every 5 ms and at both endpoints | Require at most 160 MiB absolute peak and 48 MiB increase from idle baseline for each file, and at most 24 MiB additional absolute peak from 1 GiB to 4 GiB. |

`XCTMemoryMetric` records physical memory across the measure block. The tested Xcode version emitted both peak and change metrics. The separate Mach footprint sampling captures memory during work, including transient growth before the reader closes. Its 5 ms interval can miss shorter spikes. Verify the app alone in Instruments using the same memory gates. Missing large fixtures skip their cases. An incorrectly sized or sparse file fails setup. [XCTest performance tests](https://developer.apple.com/documentation/xctest/performance-tests) · [Wall-clock metric](https://developer.apple.com/documentation/xctest/xctclockmetric) · [Physical memory metric](https://developer.apple.com/documentation/xctest/xctmemorymetric)

## Instruments on a physical device

Use an iPhone 15 Pro or an agreed reference ProMotion iPhone. Record the model, iOS version, build ID, available disk, warm or cold state, and text size. Turn off Low Power Mode and Limit Frame Rate. Start at nominal thermal state, use Release via **Product → Profile**, and keep settings identical across comparisons. Use separate traces for timing, footprint, and scrolling to limit instrumentation overhead. [ProMotion pacing](https://developer.apple.com/documentation/quartzcore/optimizing-iphone-and-ipad-apps-to-support-promotion-displays)

1. **Open to visible text.** In Time Profiler, use the Points of Interest or OS Signpost track. Open the local `small-128k.log` twice to prime the app and cache, then close and reopen it 20 times. Pair the app’s `OpenRequested` signpost with the viewer’s `FirstVisibleText` for the same open. The latter marks the first nonempty cell’s display callback. Cross-check frame presentation where available. Require a p95 at or below 200 ms. Also record five cold-process launch/open runs and report their range. Measure picker interaction and remote downloads separately.
2. **Physical footprint.** Add VM Tracker to an Instruments recording, retain a two-second idle baseline, and open the local 1 GiB file. Scroll while indexing, use **Jump to Line** near 4,000,000, then toggle **Follow Tail** and wait for EOF. Close the file and stop recording. Repeat from a fresh app launch for 4 GiB, jumping near 16,000,000. Run each size at least three times. Use the worst peaks and baseline growth with the 160 MiB absolute, 48 MiB growth, and 24 MiB size-scaling gates. Inspect Allocations independently if the trace shows suspicious growth. [VM Tracker](https://developer.apple.com/documentation/xcode/analyzing-the-memory-usage-of-your-metal-app)
3. **Scrolling and hitches.** Use the Animation Hitches template for three 20-second passes per configuration on the 4 GiB file. Swipe repeatedly in one direction for 10 seconds, then reverse for the next 10. Run during indexing and once it completes. Use the default no-wrap view with highlighting on, then repeat with wrapping on. Select active scrolling intervals. Require a hitch rate at or below 10 ms/s for each run, zero hitches of 50 ms or more, and at most 8.33 ms p95 app-side update time in samples whose expected display interval is 120 Hz. Record other intervals separately and capture a valid 120 Hz segment before accepting the ProMotion gate. Inspect expensive main-thread work in Time Profiler. [Understanding hitches](https://developer.apple.com/documentation/xcode/understanding-hitches-in-your-app) · [Instruments Time Profiler workflow](https://developer.apple.com/tutorials/instruments/identifying-a-hang)
4. **Large Share Sheet and storage pressure.** Share each fixture from Files and save it into Plain. Record a separate memory trace for the extension process. Require a successful copy without termination, a readable entry under **Recent** (or **Shared files** when unlisted) removable via **Delete**, and a clean inbox after deletion. Check the source separately. Cancel a 4 GiB transfer before commit, check the inbox, then retry. On a dedicated test device with insufficient free space, require a visible copy or provider failure and an inbox free of partial entries. Also share log files, text files, extensionless text, unsupported inputs, and multiple selections where offered. Run across local Files, iCloud Drive, and a third-party app that vends file representations. For the local 1 GiB and 4 GiB transfers, capture a two-second extension idle baseline with the share panel open, then record through completion and a five-second settling window before returning to Plain. Repeat three times per size. Use the worst footprint per size and require at most 80 MiB absolute peak, 24 MiB increase above idle, and 8 MiB additional peak from 1 GiB to 4 GiB. Five seconds after completion, require footprint within 8 MiB of its own idle baseline. Failed and cancelled transfers must leave no published entry after Plain returns to the foreground and refreshes the list.

## Retained heap and main-thread attribution

**Allocations and Leaks.** Record a separate Release run with the Allocations and Leaks instruments. Prime one 4 GiB open-to-close cycle first. While on the library screen, mark a generation, open the same file, let indexing finish, scroll and jump to a late line, use search, close the viewer, and idle for ten seconds. Mark the next generation after settling. Repeat until five cycles are marked, then keep the process idle for one final Leaks snapshot before stopping. Select the five generations and inspect persistent heap bytes with allocation stacks from Plain, PlainCore, or framework allocations made on behalf of those stacks. Require at most 1 MiB of surviving heap from any one cycle, at most 4 MiB across the five cycles, and zero reported app-attributable leaks. Use the Memory Graph to investigate any surviving closed-document reader or retained row window. Use the separate VM Tracker trace to confirm that, ten seconds after close, footprint settles within 12 MiB of its pre-open baseline. [Apple’s memory use guide](https://developer.apple.com/documentation/xcode/gathering-information-about-memory-use) · [Heap analysis and Leaks](https://developer.apple.com/videos/play/wwdc2024/10173/)

**Time Profiler.** In a separate Release trace, configure a 1 ms sampling interval and leave idle-thread recording off. Collect three 20-second active scrolling windows on the 4 GiB fixture during indexing and three after it completes. Match the gesture and wrapping configurations used for the hitch traces. Keep the full call tree, enable **Separate by Thread**, and select **Main Thread**. In the Samples view, count each sample once when any frame belongs to Plain or PlainCore, including system calls below an app frame. Require app-attributable main-thread CPU weight at or below 20% of elapsed time in each active window (up to 4,000 one-ms samples in 20 seconds). In each window and each open-to-first-cell selection, require zero sampled main-thread stacks doing app-originated document reads or writes, file coordination, newline indexing, or whole-file search. Inspect the Hangs track as well because CPU samples can miss a main thread blocked waiting on I/O. The frame deadline still comes from the Animation Hitches trace. [Time Profiler sampling and attribution](https://developer.apple.com/tutorials/instruments/determining-execution-frequency)

## Correctness under mutation

Open a disposable copy of `adversarial/live.log` and enable **Follow Tail**. Run the writer from a separate process against the same file. For the simulator, use the file inside its real app container. On physical hardware, use a writable test source exposed by a Files provider and record any synchronization delay or loss of provider access. Start each mode from a fresh copy. Once the writer exits, allow up to three seconds for the app’s next refresh and retry. For a remote provider, start that clock at the provider’s local delivery of the final change. Open the exact same path anew to confirm the final checkpoint if provider timing is unclear.

```sh
python3 Tools/fixtures.py mutate "$LIVE_PATH" append --count 30 --interval 0.15
python3 Tools/fixtures.py mutate "$LIVE_PATH" rewrite --count 8 --interval 0.50
python3 Tools/fixtures.py mutate "$LIVE_PATH" truncate --count 8 --interval 0.50
python3 Tools/fixtures.py mutate "$LIVE_PATH" rotate --count 8 --interval 0.50
```

Pass append when the final sequence appears at the tail and prior rows remain intact. Pass truncation and rotation when only rows in the final file remain and the final sequence is visible. Pass same-inode rewrite when the changed initial bytes are visible after jumping to line 1 and prior line offsets remain valid. Fail any mode that still displays a prior generation, splices old and new rows, misses the final record, or reports a persistent change error once the source is stable. Start a search during mutation and check that the app discards stale results or reports the change. Disable following, scroll away, and check that new writes leave browsing anchored. Close during a scan or search and confirm the work stops.

Use the adversarial corpus to check empty files, BOM and CRLF removal, missing final newline, a UTF‑8 scalar crossing a 64 KiB boundary, malformed UTF‑8, single-byte encodings, a 64 MiB unbroken line, dense newlines, extensionless text versus binary, unsupported suffixes, and UTF‑16. Search for `(a+)+$` in `regex-adversarial.log` and verify responsiveness and cancellation. Find the literal `needle` in `boundary.log` and jump to it.

## Release rejection

Keep the result bundle, Instruments traces, allocated fixture sizes, and a short pass/fail log. Reject the release if a numeric gate fails, the app or extension crashes or is terminated on the reference workload, rows or follow state are wrong, or the recorded evidence is missing. Simulator runs verify integration and correctness. Physical performance gates require a signed device trace and completed hosted tests. Re-run failing scenarios on the same device and fixture after changes. Establish XCTest baselines only after the absolute gates pass on a known-good signed build. Gate submission on successful Xcode Organizer validation of the signed Release archive and a published HTTPS privacy policy accessible in the app through the `PLAIN_PRIVACY_POLICY_URL` build setting. [App Review Guidelines, section 5.1.1](https://developer.apple.com/app-store/review/guidelines/) · [Archive and validate](https://developer.apple.com/documentation/xcode/distributing-your-app-for-beta-testing-and-releases)
