import XCTest
@testable import Codenotch

/// The arithmetic behind the process list. The libproc calls are exercised by
/// running the app, not here.
final class SystemProcessSamplerTests: XCTestCase {
    private func reading(_ cpu: UInt64, _ name: String = "p", memory: UInt64 = 0) -> ProcessLoadMath.Reading {
        ProcessLoadMath.Reading(cpuNanoseconds: cpu, residentBytes: memory, name: name)
    }

    func testCPUPercentIsOfOneCoreOverTheElapsedSpan() {
        // 500 ms of CPU in a 1 s span is 50 %, a full core is 100 %.
        let before: [pid_t: ProcessLoadMath.Reading] = [7: reading(0, "busy")]
        let after: [pid_t: ProcessLoadMath.Reading] = [7: reading(500_000_000, "busy", memory: 42)]
        let top = ProcessLoadMath.top(before: before, after: after, elapsedNanoseconds: 1_000_000_000, count: 5)
        XCTAssertEqual(top.count, 1)
        XCTAssertEqual(top[0].cpuPercent, 50, accuracy: 1e-9)
        XCTAssertEqual(top[0].residentBytes, 42)
        XCTAssertEqual(top[0].name, "busy")
    }

    func testBusiestComesFirstAndTheListIsCapped() {
        let before: [pid_t: ProcessLoadMath.Reading] = [1: reading(0), 2: reading(0), 3: reading(0)]
        let after: [pid_t: ProcessLoadMath.Reading] = [
            1: reading(100_000_000, "low"),
            2: reading(900_000_000, "high"),
            3: reading(400_000_000, "mid"),
        ]
        let top = ProcessLoadMath.top(before: before, after: after, elapsedNanoseconds: 1_000_000_000, count: 2)
        XCTAssertEqual(top.map(\.name), ["high", "mid"])
    }

    func testProcessesSeenOnOneSideOnlyAndIdleOnesAreLeftOut() {
        let before: [pid_t: ProcessLoadMath.Reading] = [1: reading(10), 2: reading(10)]
        let after: [pid_t: ProcessLoadMath.Reading] = [1: reading(10), 3: reading(900)]
        // 1 used nothing, 2 quit, 3 started during the span.
        XCTAssertTrue(ProcessLoadMath.top(before: before, after: after,
                                          elapsedNanoseconds: 1_000_000_000, count: 5).isEmpty)
    }

    func testAProcessWhoseCounterWentBackwardsIsLeftOut() {
        // A reused pid can show less time than before; that is not a load.
        let before: [pid_t: ProcessLoadMath.Reading] = [1: reading(900)]
        let after: [pid_t: ProcessLoadMath.Reading] = [1: reading(100)]
        XCTAssertTrue(ProcessLoadMath.top(before: before, after: after,
                                          elapsedNanoseconds: 1_000_000_000, count: 5).isEmpty)
    }

    func testNoElapsedTimeOrNoRoomGivesNothing() {
        let before: [pid_t: ProcessLoadMath.Reading] = [1: reading(0)]
        let after: [pid_t: ProcessLoadMath.Reading] = [1: reading(10)]
        XCTAssertTrue(ProcessLoadMath.top(before: before, after: after, elapsedNanoseconds: 0, count: 5).isEmpty)
        XCTAssertTrue(ProcessLoadMath.top(before: before, after: after, elapsedNanoseconds: 1, count: 0).isEmpty)
    }
}

/// Reads the real kernel once, so the unit conversion of process CPU time is
/// checked against the machine it runs on. On Apple Silicon the raw counters
/// are not nanoseconds; a wrong conversion makes the total exceed the cores.
final class SystemProcessSamplerLiveTests: XCTestCase {
    func testLiveSampleCoversEveryCoreAndNoProcessesExceedTheMachine() async throws {
        let sampler = SystemProcessSampler()
        _ = await sampler.sample()
        try await Task.sleep(nanoseconds: 500_000_000)
        let snapshot = await sampler.sample()

        let cores = ProcessInfo.processInfo.activeProcessorCount
        XCTAssertEqual(snapshot.cores.count, cores)
        XCTAssertTrue(snapshot.cores.allSatisfy { (0...1).contains($0) })
        XCTAssertFalse(snapshot.processes.isEmpty)
        XCTAssertLessThanOrEqual(snapshot.processes.count, SystemProcessSampler.processCount)

        let total = snapshot.processes.reduce(0) { $0 + $1.cpuPercent }
        // Only the top few are listed, so the sum of all of them is at most the
        // machine's capacity. A broken timebase would blow past it.
        XCTAssertLessThanOrEqual(total, Double(cores) * 100 * 1.05)
    }
}
