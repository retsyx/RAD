import Foundation
import XCTest
@testable import RAD

/// Native-geometry requests share one long-lived worker per engine.
final class EngineNativeWorkerTests: XCTestCase {
    private func requireRuntime() throws {
        guard ProcessInfo.processInfo.environment["RAD_RUN_ENGINE_TESTS"] == "1" else {
            throw XCTSkip("Set RAD_RUN_ENGINE_TESTS=1 for the long-lived native worker tests.")
        }
    }

    private func folder() throws -> URL {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("RAD-native-\(UUID())", isDirectory: true)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: false)
        addTeardownBlock { try? FileManager.default.removeItem(at: url) }
        return url
    }

    @MainActor
    func testMeasurementsAndExportsShareOneWorkerUntilItStops() async throws {
        try requireRuntime()
        let engine = EngineService()
        let spec = ModelSpec(title: "Two boxes", summary: "Separate solids for a distance.", units: "mm", script: """
        result = [box(1, center=(0.5, 0.5, 0.5)), box(1, center=(3.5, 0.5, 0.5))]
        """)
        let python = EngineService.defaultPython
        let preview = try await engine.buildPreview(spec, python: python, threads: 2)
        XCTAssertEqual(preview.solids, 2)
        for _ in 0..<2 {
            let report = try await engine.measure(preview, solids: [0, 1], python: python, threads: 2)
            let points = try XCTUnwrap(report.closestPoints)
            XCTAssertEqual(points[1][0] - points[0][0], 2, accuracy: 0.01)
        }
        let model = try await engine.export3MF(preview, solidIndices: [1], python: python, threads: 2)
        XCTAssertEqual(try EngineThreeMFExportTests.summary(model).volume, 1, accuracy: 0.02)
        var launches = await engine.native.launches
        XCTAssertEqual(launches, 1, "Measurements and exports reuse the same worker process.")

        await engine.native.stop()
        _ = try await engine.measure(preview, solids: [0, 1], python: python, threads: 2)
        launches = await engine.native.launches
        XCTAssertEqual(launches, 2, "A stopped worker restarts for the next request.")
    }

    func testIdleWorkerExitsAndCanceledCallersReturnPromptly() async throws {
        try requireRuntime()
        let python = try await CADRuntimeManager.resolvePython(EngineService.defaultPython)
        let worker = CADNativeWorker(temporaryDirectory: try folder(), idleTimeout: .milliseconds(300))
        func runtimeRequest() async throws -> EngineBuildArtifacts {
            let request = try await worker.requestFolder()
            try Data(#"{"operation":"runtime"}"#.utf8).write(to: request.folder.appendingPathComponent("request.json"))
            return request
        }
        let first = try await runtimeRequest()
        let reply = try await worker.perform(folder: first.folder, threads: 1, python: python)
        XCTAssertEqual(reply.status, "complete")
        XCTAssertTrue(FileManager.default.fileExists(atPath: first.folder.appendingPathComponent("result.json").path))
        var running = await worker.isRunning
        XCTAssertTrue(running)

        let abandoned = try await runtimeRequest()
        let canceled = Task { try await worker.perform(folder: abandoned.folder, threads: 1, python: python) }
        canceled.cancel()
        do { _ = try await canceled.value; XCTFail("A canceled request must not report a result.") }
        catch { XCTAssertTrue(error is CancellationError) }
        let second = try await runtimeRequest()
        let next = try await worker.perform(folder: second.folder, threads: 1, python: python)
        XCTAssertEqual(next.status, "complete", "A canceled request releases the worker for the next one.")
        XCTAssertTrue(FileManager.default.fileExists(atPath: second.folder.appendingPathComponent("result.json").path))
        withExtendedLifetime(abandoned) {}

        try await Task.sleep(for: .seconds(1.5))
        running = await worker.isRunning
        XCTAssertFalse(running, "An idle worker exits.")
        let launches = await worker.launches
        XCTAssertEqual(launches, 1)
    }

    /// Design programs write the solids this worker reads, so it runs in their
    /// sandbox: a request outside its own scratch root cannot be read, and
    /// nothing is written there.
    func testWorkerCanReachOnlyItsOwnScratchRoot() async throws {
        try requireRuntime()
        let python = try await CADRuntimeManager.resolvePython(EngineService.defaultPython)
        let worker = CADNativeWorker(temporaryDirectory: try folder())
        let request = Data(#"{"operation":"runtime"}"#.utf8)
        let inside = try await worker.requestFolder()
        try request.write(to: inside.folder.appendingPathComponent("request.json"))
        let reply = try await worker.perform(folder: inside.folder, threads: 1, python: python)
        XCTAssertEqual(reply.status, "complete", reply.message ?? "")
        XCTAssertTrue(FileManager.default.fileExists(atPath: inside.folder.appendingPathComponent("result.json").path))

        let outside = try EngineArtifact.canonicalDirectory(try folder())
        try request.write(to: outside.appendingPathComponent("request.json"))
        let denied = try await worker.perform(folder: outside, threads: 1, python: python)
        XCTAssertEqual(denied.status, "error")
        XCTAssertTrue(denied.message?.contains("Operation not permitted") == true, denied.message ?? "")
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: outside.path), ["request.json"])
        await worker.stop()
    }
}
