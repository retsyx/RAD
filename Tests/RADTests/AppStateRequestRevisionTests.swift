import Foundation
import XCTest
@testable import RAD

final class AppStateRequestRevisionTests: XCTestCase {
    @MainActor
    func testRequestsRecordTheVersionShownAtSubmissionThroughQueueDispatchAndSave() async throws {
        let fixture = try Fixture()
        defer { fixture.cleanUp() }
        let state = fixture.state()
        let (first, second) = try installRevisions(in: state)
        state.selectRevision(first.id)
        state.isWorking = true
        state.prompt = "Add a fillet to the base"
        state.submit()
        let queued = try XCTUnwrap(state.queuedRequests.first)
        XCTAssertNil(queued.selection)
        XCTAssertEqual(queued.originRevisionID, first.id)

        state.cancel()
        state.selectedRevisionID = second.id
        state.resumeQueue()
        let message = try XCTUnwrap(state.messages.first(where: { $0.role == "user" }))
        XCTAssertEqual(message.originRevisionID, first.id,
                       "A queued request belongs to the version shown when it was submitted, not the one current at dispatch.")
        XCTAssertEqual(message.requestRevisionID, first.id)
        state.cancel()
        await state.prepareToQuit()
        let saved = try ProjectStore.read(from: XCTUnwrap(state.projectURL))
        XCTAssertEqual(saved.messages.first(where: { $0.id == message.id })?.originRevisionID, first.id)
    }

    @MainActor
    func testShowingARequestSelectsItsVersionAndRestoresItsSelection() async throws {
        let fixture = try Fixture()
        defer { fixture.cleanUp() }
        let state = fixture.state()
        let (first, second) = try installRevisions(in: state)
        let picks = try Picks(first.preview, lid: 1)
        let selection = try capture(first, solids: [0], picks: picks)
        let request = ChatMessage(role: "user", content: "Change these", selection: selection, originRevisionID: first.id)
        let plain = ChatMessage(role: "user", content: "Add a part", originRevisionID: first.id)
        state.messages = [request, plain]
        XCTAssertEqual(state.selectedRevisionID, second.id)

        state.showRequestRevision(messageID: request.id)
        XCTAssertEqual(state.selectedRevisionID, first.id, "The version menu shows the request's version.")
        XCTAssertEqual(state.selectedSolids, [0])
        XCTAssertEqual(state.selectedPoints, [picks.point])
        XCTAssertEqual(state.conversationFocus?.messageID, request.id)
        XCTAssertEqual(state.conversationFocus?.reveals, false,
                       "The pressed request stays in place rather than scrolling the conversation.")
        try await waitUntil("The request's edge and surface were not restored.") {
            state.selectedEdges == [picks.edge] && state.selectedPatches == [picks.patch]
        }
        XCTAssertEqual(state.selectedPoints, [picks.point])

        state.showRequestRevision(messageID: plain.id)
        XCTAssertEqual(state.selectedRevisionID, first.id)
        XCTAssertTrue(state.selectedSolids.isEmpty, "A request made without a selection shows none.")
        XCTAssertTrue(state.selectedPoints.isEmpty)
        XCTAssertTrue(state.selectedEdges.isEmpty)
        XCTAssertTrue(state.selectedPatches.isEmpty)
        state.cancel()
        await state.prepareToQuit()
    }

    @MainActor
    func testRestoredSelectionFollowsStablePartIdentitiesAndDropsMissingCreases() async throws {
        let fixture = try Fixture()
        defer { fixture.cleanUp() }
        let state = fixture.state()
        // The selection was captured on a build whose lid was solid 1; this
        // replay enumerated the named solids in the other order.
        let captured = try preview(owners: (base: 0, lid: 1))
        let (first, _) = try installRevisions(in: state, firstOwners: (base: 1, lid: 0))
        let picks = try Picks(captured, lid: 1)
        var selection = try capture(first, preview: captured, solids: [1], picks: picks)
        let moved = ProjectSelectedEdge(partID: "lid", name: "Lid", path: ["Case", "Lid"], solidIndex: 1, closed: false,
                                        length: picks.edge.length, landmarks: [[10, 0, 0], [10.5, 0.5, 0.25], [11, 1, 0]])
        selection.edges?.append(moved)
        let request = ChatMessage(role: "user", content: "Change the lid", selection: selection, originRevisionID: first.id)
        state.messages = [request]
        state.showRequestRevision(messageID: request.id)
        XCTAssertEqual(state.selectedSolids, [0])
        XCTAssertEqual(state.selectedPoints.map(\.solidIndex), [0])
        let shown = try Picks(XCTUnwrap(first.preview), lid: 0)
        try await waitUntil("The lid's crease and surface were not restored on its new solid.") {
            state.selectedEdges == [shown.edge] && state.selectedPatches == [shown.patch]
        }
        XCTAssertEqual(state.selectedEdges.count, 1, "A crease that is no longer present is not shown.")
        state.cancel()
        await state.prepareToQuit()
    }

    @MainActor
    func testPrintingVersionSelectionShowsThePrintingVersionView() async throws {
        let fixture = try Fixture()
        defer { fixture.cleanUp() }
        let state = fixture.state()
        let (first, _) = try installRevisions(in: state)
        let picks = try Picks(first.preview, lid: 1)
        var printing = try capture(first, solids: [], picks: picks)
        printing.printVersion = true
        let design = try capture(first, solids: [1], picks: picks)
        let printRequest = ChatMessage(role: "user", content: "Change this edge", selection: printing, originRevisionID: first.id)
        let designRequest = ChatMessage(role: "user", content: "Change the lid", selection: design, originRevisionID: first.id)
        state.messages = [printRequest, designRequest]
        XCTAssertFalse(state.printVersionView)
        state.showRequestRevision(messageID: printRequest.id)
        XCTAssertTrue(state.printVersionView)
        XCTAssertEqual(state.selectedPoints, [picks.point])
        try await waitUntil("The printing version selection was not restored.") { state.selectedEdges == [picks.edge] }

        state.showRequestRevision(messageID: designRequest.id)
        XCTAssertFalse(state.printVersionView, "A design selection is shown on the design.")
        XCTAssertEqual(state.selectedSolids, [1])
        state.cancel()
        await state.prepareToQuit()
    }

    @MainActor
    func testChangingTheSelectionCancelsAPendingRestore() async throws {
        let fixture = try Fixture()
        defer { fixture.cleanUp() }
        let state = fixture.state()
        let (first, _) = try installRevisions(in: state)
        let picks = try Picks(first.preview, lid: 1)
        let request = ChatMessage(role: "user", content: "Change the lid", selection: try capture(first, solids: [], picks: picks),
                                  originRevisionID: first.id)
        state.messages = [request]
        state.showRequestRevision(messageID: request.id)
        state.selectParts([0])
        try await Task.sleep(for: .milliseconds(200))
        XCTAssertEqual(state.selectedSolids, [0])
        XCTAssertTrue(state.selectedEdges.isEmpty, "A newer selection replaces the request's selection.")
        XCTAssertTrue(state.selectedPatches.isEmpty)
        state.cancel()
        await state.prepareToQuit()
    }

    @MainActor
    func testVersionMenuRevealsTheRequestThatProducedTheVersion() async throws {
        let fixture = try Fixture()
        defer { fixture.cleanUp() }
        let state = fixture.state()
        let request = ChatMessage(role: "user", content: "Make it taller")
        let response = ChatMessage(role: "assistant", content: "Done", phase: "final_answer")
        state.messages = [request, response]
        let (first, second) = try installRevisions(in: state, firstMessages: (request.id, response.id))
        XCTAssertEqual(state.selectedRevisionID, second.id)
        state.selectRevisionRevealingRequest(first.id)
        XCTAssertEqual(state.selectedRevisionID, first.id)
        XCTAssertEqual(state.conversationFocus?.messageID, request.id)
        XCTAssertEqual(state.conversationFocus?.reveals, true)
        let focus = state.conversationFocus

        state.selectRevisionRevealingRequest(second.id)
        XCTAssertEqual(state.selectedRevisionID, second.id)
        XCTAssertEqual(state.conversationFocus, focus, "A version without a producing request leaves the conversation alone.")
        state.cancel()
        await state.prepareToQuit()
    }

    func testValidationRejectsInconsistentRequestVersions() throws {
        let revision = ProjectRevision(model: .bracket)
        let selection = ProjectSelectionContext(revisionID: revision.id,
            parts: [ProjectSelectedPart(partID: "base", name: "Base", path: ["Base"], solidIndex: 0)], points: [])
        let valid = ChatMessage(role: "user", content: "Change it", selection: selection, originRevisionID: revision.id)
        XCTAssertNoThrow(try ProjectStore.validate(RADProject(messages: [valid], revisions: [revision])))

        var otherVersion = valid
        otherVersion.originRevisionID = UUID()
        XCTAssertThrowsError(try ProjectStore.validate(RADProject(messages: [otherVersion], revisions: [revision])))
        let assistant = ChatMessage(role: "assistant", content: "Done", originRevisionID: revision.id)
        XCTAssertThrowsError(try ProjectStore.validate(RADProject(messages: [assistant], revisions: [revision])))
        var queued = RADProject(messages: [], revisions: [revision])
        queued.queuedRequests = [ProjectQueuedRequest(content: "Later", selection: selection, originRevisionID: UUID())]
        XCTAssertThrowsError(try ProjectStore.validate(queued))
    }

    // MARK: - Fixtures

    /// A point, crease and surface of the lid in a preview's viewport geometry.
    private struct Picks {
        let point: CADSurfacePoint
        let edge: CADCreaseEdge
        let patch: CADSurfacePatch

        init(_ preview: PreviewMesh?, lid: Int) throws {
            let prepared = try XCTUnwrap(try CADViewportPreparedMesh.prepareShared(XCTUnwrap(preview)))
            edge = try XCTUnwrap(prepared.creaseEdges.first { $0.solidIndex == lid })
            patch = try XCTUnwrap(prepared.surfacePatches.patch(solid: lid, faceIndex: 1))
            point = CADSurfacePoint(solidIndex: lid, point: [10.25, 0.75, 0], normal: [0, 0, 1])
        }
    }

    private func capture(_ revision: ProjectRevision, preview: PreviewMesh? = nil, solids: Set<Int>,
                         picks: Picks) throws -> ProjectSelectionContext {
        let preview = try XCTUnwrap(preview ?? revision.preview)
        return try XCTUnwrap(ProjectSelectionContext.capture(revisionID: revision.id, preview: preview,
            nodes: try XCTUnwrap(preview.parts), selectedSolids: solids, selectedNodeIDs: [],
            selectedPoints: [picks.point], selectedEdges: [picks.edge], selectedPatches: [picks.patch]))
    }

    /// Two versions with session previews, so selecting either displays it
    /// without a CAD worker. The second is selected.
    @MainActor
    private func installRevisions(in state: AppState, firstOwners: (base: Int, lid: Int) = (0, 1),
                                  firstMessages: (user: UUID, response: UUID)? = nil) throws
        -> (ProjectRevision, ProjectRevision) {
        var first = ProjectRevision(model: .bracket, preview: try preview(owners: firstOwners),
                                    parts: parts(owners: firstOwners))
        first.userMessageID = firstMessages?.user
        first.responseMessageID = firstMessages?.response
        let second = ProjectRevision(model: .bracket, preview: try preview(owners: (0, 1)), parts: parts(owners: (0, 1)))
        state.revisions = [first, second]
        state.selectedRevisionID = second.id
        state.mesh = second.preview
        return (first, second)
    }

    private func parts(owners: (base: Int, lid: Int)) -> [PartNode] {
        [PartNode(id: "case", name: "Case", solidIndices: [], children: [
            PartNode(id: "base", name: "Base", solidIndices: [owners.base]),
            PartNode(id: "lid", name: "Lid", solidIndices: [owners.lid])
        ])]
    }

    /// The base is a flat square; the lid, beside it, is a square with a
    /// crease on its diagonal, so it has one crease and two surfaces.
    private func preview(owners: (base: Int, lid: Int)) throws -> PreviewMesh {
        let base = [[0.0, 0, 0], [1, 0, 0], [1, 1, 0], [0, 0, 0], [1, 1, 0], [0, 1, 0]]
        let lid = base.map { [$0[0] + 10, $0[1], $0[2]] }
        let squares = owners.base == 0 ? [base, lid] : [lid, base]
        let stats = (0..<2).map { solid in
            let x = solid == owners.base ? 0.0 : 10
            return CADPart(solidIndex: solid, area: 1, volume: 0, bounds: [x, 0, 0, x + 1, 1, 0], centroid: [x + 0.5, 0.5, 0],
                           triangles: 2, components: 1)
        }
        return PreviewMesh(vertices: squares[0] + squares[1], triangles: [[0, 1, 2], [3, 4, 5], [6, 7, 8], [9, 10, 11]],
                           edges: [[10, 0, 0, 11, 1, 0]], bounds: [0, 0, 0, 11, 1, 0], volume: 0, area: 2, solids: 2,
                           buildSeconds: 0, threads: 1, buildID: "request-version-\(UUID().uuidString)",
                           triangleSolids: [0, 0, 1, 1], edgeSolids: [owners.lid], parts: parts(owners: owners),
                           partStats: stats)
    }

    @MainActor
    private func waitUntil(_ failure: String, _ condition: () -> Bool) async throws {
        let deadline = ContinuousClock.now + .seconds(10)
        while !condition() {
            guard ContinuousClock.now < deadline else { return XCTFail(failure) }
            try await Task.sleep(for: .milliseconds(10))
        }
    }

    @MainActor
    private struct Fixture {
        let directory: URL
        private let originalCodex: Any?

        init() throws {
            directory = FileManager.default.temporaryDirectory.appendingPathComponent("RAD-request-version-\(UUID())", isDirectory: true)
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
            originalCodex = UserDefaults.standard.object(forKey: "codexPath")
            UserDefaults.standard.set(directory.appendingPathComponent("missing-codex").path, forKey: "codexPath")
        }

        func state() -> AppState {
            let state = AppState(autosaveStore: ProjectAutosaveStore(rootDirectory: directory.appendingPathComponent("Design")))
            state.newProject()
            return state
        }

        func cleanUp() {
            if let originalCodex { UserDefaults.standard.set(originalCodex, forKey: "codexPath") }
            else { UserDefaults.standard.removeObject(forKey: "codexPath") }
            try? FileManager.default.removeItem(at: directory)
        }
    }
}
