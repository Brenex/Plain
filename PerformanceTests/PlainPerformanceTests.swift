import Darwin
import Foundation
import PlainCore
import XCTest

final class PlainPerformanceTests: XCTestCase {
    private static let mebibyte: UInt64 = 1_048_576
    private static let gibibyte = mebibyte * 1_024
    private static let peakLimit = 160 * mebibyte
    private static let workingGrowthLimit = 48 * mebibyte
    private static let sizeGrowthLimit = 24 * mebibyte

    func testSmallOpenAndFirstRows() throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("\(UUID().uuidString).log")
        let line = "2026-01-01T00:00:00Z INFO session=39 endpoint=/health café\n"
        let fixture = Data(String(repeating: line, count: 2_000).utf8)
        try fixture.write(to: url)
        defer { try? FileManager.default.removeItem(at: url) }

        var latencies: [Duration] = []
        let options = XCTMeasureOptions()
        options.iterationCount = 20
        measure(metrics: [XCTClockMetric(), XCTMemoryMetric()], options: options) {
            do {
                let latency = try runAsync(timeout: 10) {
                    let start = ContinuousClock.now
                    let reader = try await TextFile.open(url: url, validateFileType: true)
                    let rows = try await reader.rows(start: 0, count: 40)
                    guard rows.count == 40, rows.first?.text.contains("endpoint=/health") == true else {
                        throw Failure.wrongRows
                    }
                    return ContinuousClock.now - start
                }
                latencies.append(latency)
            } catch {
                XCTFail("Opening the small fixture failed: \(error)")
            }
        }

        XCTAssertGreaterThanOrEqual(latencies.count, 20)
        let sorted = latencies.suffix(options.iterationCount).sorted()
        if !sorted.isEmpty {
            let p95 = sorted[(sorted.count * 95 + 99) / 100 - 1]
            let attachment = XCTAttachment(string: "Small local open and first 40 rows p95: \(p95)")
            attachment.name = "Reader-ready latency"
            attachment.lifetime = .keepAlways
            add(attachment)
            #if !targetEnvironment(simulator)
            XCTAssertLessThanOrEqual(p95, .milliseconds(75))
            #endif
        }
    }

    func testLargeScanAndViewportMetrics() throws {
        let fixture = try largeFixture(gibibytes: 4)
        let options = XCTMeasureOptions()
        options.iterationCount = 2
        var latencies: [Duration] = []
        measure(metrics: [XCTClockMetric(), XCTMemoryMetric()], options: options) {
            do {
                let latency = try runAsync(timeout: 300) {
                    let start = ContinuousClock.now
                    try await Self.scanAndReadViewport(fixture)
                    return ContinuousClock.now - start
                }
                latencies.append(latency)
            } catch {
                XCTFail("Large scan and viewport failed: \(error)")
            }
        }
        XCTAssertGreaterThanOrEqual(latencies.count, options.iterationCount)
        #if !targetEnvironment(simulator)
        for latency in latencies.suffix(options.iterationCount) {
            XCTAssertLessThanOrEqual(latency, .seconds(90))
        }
        #endif
    }

    func testLargeScanPhysicalFootprintPeakAndScaling() throws {
        let fixtures = try [1, 4].map(largeFixture(gibibytes:))
        var samples: [FootprintSample] = []
        for fixture in fixtures {
            let sampler = try FootprintSampler()
            try runAsync(timeout: 300) { try await Self.scanAndReadViewport(fixture) }
            let sample = try sampler.finish()
            samples.append(sample)
            let attachment = XCTAttachment(string: """
                Fixture \(fixture.byteCount) bytes
                Baseline \(sample.baseline) bytes
                Peak \(sample.peak) bytes
                Peak minus baseline \(sample.growth) bytes
                Samples \(sample.count)
                """)
            attachment.name = "Physical footprint"
            attachment.lifetime = .keepAlways
            add(attachment)
            XCTAssertGreaterThan(sample.count, 1)
            #if !targetEnvironment(simulator)
            XCTAssertLessThanOrEqual(sample.peak, Self.peakLimit)
            XCTAssertLessThanOrEqual(sample.growth, Self.workingGrowthLimit)
            #endif
        }
        #if !targetEnvironment(simulator)
        let extraPeak = samples[1].peak > samples[0].peak ? samples[1].peak - samples[0].peak : 0
        XCTAssertLessThanOrEqual(extraPeak, Self.sizeGrowthLimit)
        #endif
    }

    private struct Fixture: Sendable {
        let url: URL
        let byteCount: UInt64
    }

    private enum Failure: Error {
        case timedOut
        case wrongRows
        case incompleteScan
        case invalidFixture(URL)
        case taskInfo(kern_return_t)
    }

    private func largeFixture(gibibytes: UInt64) throws -> Fixture {
        let directory = try FileManager.default.url(
            for: .documentDirectory, in: .userDomainMask, appropriateFor: nil, create: true
        )
        let url = directory.appendingPathComponent("PlainPerformanceFixtures/steady-\(gibibytes)gib.log")
        guard FileManager.default.fileExists(atPath: url.path) else {
            throw XCTSkip("Copy Tools/fixtures.py output to Documents/PlainPerformanceFixtures for large tests.")
        }
        let expectedSize = gibibytes * Self.gibibyte
        var status = stat()
        guard lstat(url.path, &status) == 0,
              status.st_mode & S_IFMT == S_IFREG,
              status.st_size == Int64(expectedSize),
              status.st_blocks >= Int64(expectedSize / 512)
        else { throw Failure.invalidFixture(url) }
        return Fixture(url: url, byteCount: expectedSize)
    }

    private static func scanAndReadViewport(_ fixture: Fixture) async throws {
        let reader = try await TextFile.open(url: fixture.url, validateFileType: true)
        var snapshot = await reader.snapshot()
        guard snapshot.byteCount == Int64(fixture.byteCount), !snapshot.isComplete,
              !(try await reader.rows(start: 0, count: 40)).isEmpty
        else { throw Failure.incompleteScan }

        let step = Int64(256 * mebibyte)
        var nextViewport = step
        while !snapshot.isComplete {
            try Task.checkCancellation()
            let before = snapshot.indexedBytes
            snapshot = try await reader.index(maxBytes: 8 * Int(mebibyte))
            guard snapshot.indexedBytes > before else { throw Failure.incompleteScan }
            if snapshot.indexedBytes >= nextViewport {
                let first = max(0, snapshot.lineCount - 64)
                guard try await reader.rows(start: first, count: 48).count == 48 else {
                    throw Failure.wrongRows
                }
                nextViewport += step
            }
        }
        guard snapshot.indexedBytes == Int64(fixture.byteCount),
              snapshot.lineCount == Int64(fixture.byteCount / 256),
              (try await reader.rows(start: snapshot.lineCount - 1, count: 1)).count == 1,
              (try await reader.tailPreview()).contains("event=")
        else { throw Failure.incompleteScan }
    }

    private func runAsync<T: Sendable>(
        timeout: TimeInterval,
        operation: @escaping @Sendable () async throws -> T
    ) throws -> T {
        let completed = XCTestExpectation(description: "PlainCore workload")
        let result = ResultBox<T>()
        let task = Task.detached(priority: .userInitiated) {
            do {
                result.store(.success(try await operation()))
            } catch {
                result.store(.failure(error))
            }
            completed.fulfill()
        }
        guard XCTWaiter.wait(for: [completed], timeout: timeout) == .completed,
              let outcome = result.load()
        else {
            task.cancel()
            throw Failure.timedOut
        }
        return try outcome.get()
    }

    private final class ResultBox<T: Sendable>: @unchecked Sendable {
        private let lock = NSLock()
        private var result: Result<T, Error>?

        func store(_ value: Result<T, Error>) {
            lock.lock()
            defer { lock.unlock() }
            result = value
        }

        func load() -> Result<T, Error>? {
            lock.lock()
            defer { lock.unlock() }
            return result
        }
    }

    private struct FootprintSample {
        let baseline: UInt64
        var peak: UInt64
        var count = 1
        var growth: UInt64 { peak - baseline }
    }

    private final class FootprintSampler: @unchecked Sendable {
        private let queue = DispatchQueue(label: "Plain.Performance.Footprint", qos: .utility)
        private let timer: DispatchSourceTimer
        private var sample: FootprintSample
        private var error: Error?

        init() throws {
            let baseline = try Self.read()
            sample = FootprintSample(baseline: baseline, peak: baseline)
            timer = DispatchSource.makeTimerSource(queue: queue)
            timer.schedule(deadline: .now() + .milliseconds(5), repeating: .milliseconds(5), leeway: .milliseconds(1))
            timer.setEventHandler { [weak self] in self?.capture() }
            timer.resume()
        }

        deinit { timer.cancel() }

        func finish() throws -> FootprintSample {
            timer.cancel()
            return try queue.sync {
                capture()
                if let error { throw error }
                return sample
            }
        }

        private func capture() {
            do {
                sample.peak = max(sample.peak, try Self.read())
                sample.count += 1
            } catch {
                self.error = error
            }
        }

        private static func read() throws -> UInt64 {
            var info = task_vm_info_data_t()
            var count = mach_msg_type_number_t(MemoryLayout<task_vm_info_data_t>.size / MemoryLayout<integer_t>.size)
            let capacity = Int(count)
            let status = withUnsafeMutablePointer(to: &info) {
                $0.withMemoryRebound(to: integer_t.self, capacity: capacity) {
                    task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), $0, &count)
                }
            }
            guard status == KERN_SUCCESS else { throw Failure.taskInfo(status) }
            return info.phys_footprint
        }
    }
}
