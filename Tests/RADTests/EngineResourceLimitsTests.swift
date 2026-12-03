import Foundation
import XCTest
@testable import RAD

/// A sandboxed program is stopped once its build folder or memory footprint
/// outgrows the engine's limits. Tests lower the limits rather than exhaust
/// real disk or memory.
final class EngineResourceLimitsTests: XCTestCase {
    private var root: URL!

    override func setUpWithError() throws {
        root = FileManager.default.temporaryDirectory.appendingPathComponent("RAD-resource-limits-\(UUID())", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: root)
    }

    func testFolderMeasurementSkipsLinksAndStopsAboveItsCeiling() throws {
        let folder = root.appendingPathComponent("build", isDirectory: true)
        let elsewhere = root.appendingPathComponent("elsewhere", isDirectory: true)
        try FileManager.default.createDirectory(at: folder.appendingPathComponent("nested"), withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: elsewhere, withIntermediateDirectories: false)
        try Data(count: 1_000).write(to: elsewhere.appendingPathComponent("private.bin"))
        try Data(count: 10).write(to: folder.appendingPathComponent("a"))
        try Data(count: 20).write(to: folder.appendingPathComponent("b"))
        try Data(count: 30).write(to: folder.appendingPathComponent("nested/c"))
        try FileManager.default.createSymbolicLink(at: folder.appendingPathComponent("link"), withDestinationURL: elsewhere)
        XCTAssertEqual(EngineOutputUsage(of: folder), EngineOutputUsage(bytes: 60, entries: 5))
        XCTAssertEqual(EngineOutputUsage(of: folder, stoppingAbove: .init(bytes: 1_000, entries: 1)).entries, 2,
                       "Counting stops at the first entry over the ceiling.")
    }

    @MainActor
    func testAnExampleBuildsWithinTheStandardLimitsAndItsPreparedSuccessorIsWatched() async throws {
        try requireRuntime()
        let engine = EngineService()
        XCTAssertEqual(engine.resourceLimits, .standard)
        let source = ResourcePaths.root.appendingPathComponent("Examples/lofted-shell.json")
        let example = try JSONDecoder().decode(ModelSpec.self, from: Data(contentsOf: source))
        let preview = try await engine.buildPreview(example, python: EngineService.defaultPython, threads: 2)
        XCTAssertGreaterThan(preview.solids, 0)

        let deadline = ContinuousClock.now + .seconds(60)
        while !engine.hasPreparedBuildWorker, ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(20)) }
        XCTAssertTrue(engine.hasPreparedBuildWorker)
        engine.resourceLimits.outputEntries = 200
        try await assertStopped(engine, saying: "created more than 200 files", program: """
            import os, time
            folder = os.environ["RAD_MODEL_OUTPUT"]
            deadline = time.monotonic() + 60
            count = 0
            while time.monotonic() < deadline:
                open(os.path.join(folder, f"junk-{count}"), "w").close()
                count += 1
            result = box(1)
            """)
        XCTAssertEqual(engine.preparedBuilds, 1, "The prepared worker ran the stopped program.")
    }

    @MainActor
    func testAProgramWritingTooManyBytesIsStopped() async throws {
        try requireRuntime()
        let engine = EngineService()
        engine.resourceLimits.outputBytes = 64_000_000
        try await assertStopped(engine, saying: "wrote more than 64 MB of files", program: """
            import os, time
            folder = os.environ["RAD_MODEL_OUTPUT"]
            deadline = time.monotonic() + 60
            chunk = b"x" * 4_000_000
            count = 0
            while time.monotonic() < deadline:
                with open(os.path.join(folder, f"junk-{count}.bin"), "wb") as stream:
                    stream.write(chunk)
                count += 1
                time.sleep(0.02)
            result = box(1)
            """)
    }

    @MainActor
    func testAProgramUsingTooMuchMemoryIsStopped() async throws {
        try requireRuntime()
        let engine = EngineService()
        engine.resourceLimits.memoryBytes = 768 << 20
        try await assertStopped(engine, saying: "used more than 768 MB of memory", program: """
            import time
            chunks = []
            deadline = time.monotonic() + 60
            while time.monotonic() < deadline and len(chunks) < 64:
                chunks.append(bytearray(32_000_000))
                time.sleep(0.01)
            result = box(1)
            """)
    }

    /// macOS keeps the large blocks a process frees in its footprint unless
    /// told otherwise: 3.7 GB here, of which at most 248 MB is in use at once.
    @MainActor
    func testMemoryAProgramFreedDoesNotCountAgainstItsLimit() async throws {
        try requireRuntime()
        let engine = EngineService()
        engine.resourceLimits.memoryBytes = 1_500 << 20
        let spec = ModelSpec(title: "Churn", summary: "Frees what it allocates.", units: "mm", script: """
            for step in range(24):
                block = bytearray((64 + 8 * step) << 20)
                del block
            result = box(1)
            """)
        let preview = try await engine.buildPreview(spec, python: EngineService.defaultPython, threads: 1)
        XCTAssertEqual(preview.solids, 1)
    }

    @MainActor
    private func assertStopped(_ engine: EngineService, saying phrase: String, program: String,
                               file: StaticString = #filePath, line: UInt = #line) async throws {
        let spec = ModelSpec(title: "Runaway", summary: "Outgrows its resource limits.", units: "mm", script: program)
        do {
            _ = try await engine.buildPreview(spec, python: EngineService.defaultPython, threads: 1)
            XCTFail("A program over its limit must be stopped.", file: file, line: line)
        } catch let failure as EngineBuildFailure {
            XCTAssertEqual(failure.kind, .resources, failure.message, file: file, line: line)
            XCTAssertFalse(failure.isRepairable, file: file, line: line)
            XCTAssertEqual(failure.message, "The CAD engine stopped this design after it \(phrase). Simplify the design and try again.",
                           file: file, line: line)
        }
    }

    private func requireRuntime() throws {
        guard ProcessInfo.processInfo.environment["RAD_RUN_ENGINE_TESTS"] == "1" else {
            throw XCTSkip("Set RAD_RUN_ENGINE_TESTS=1 to run native CAD engine tests.")
        }
    }
}
