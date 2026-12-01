import AppKit
import IOKit.pwr_mgt
import XCTest
@testable import RAD

final class SystemSleepPreventionTests: XCTestCase {
    private static let designRequestReason = "Design request in progress"

    func testActiveStateHoldsOneIdleSleepAssertionWithoutKeepingTheDisplayAwake() {
        let reason = "RAD sleep prevention test \(UUID().uuidString)"
        let prevention = SystemSleepPrevention(reason: reason)
        XCTAssertTrue(Self.assertionTypes(named: reason).isEmpty)
        prevention.isActive = true
        prevention.isActive = true
        XCTAssertTrue(prevention.isActive)
        XCTAssertEqual(Self.assertionTypes(named: reason), [kIOPMAssertionTypePreventUserIdleSystemSleep])
        prevention.isActive = false
        XCTAssertFalse(prevention.isActive)
        XCTAssertTrue(Self.assertionTypes(named: reason).isEmpty)
    }

    func testReleasingTheOwnerEndsItsAssertion() {
        let reason = "RAD sleep prevention test \(UUID().uuidString)"
        var prevention: SystemSleepPrevention? = SystemSleepPrevention(reason: reason)
        prevention?.isActive = true
        XCTAssertEqual(Self.assertionTypes(named: reason).count, 1)
        prevention = nil
        XCTAssertTrue(Self.assertionTypes(named: reason).isEmpty)
    }

    @MainActor
    func testDesignRequestKeepsTheMacAwakeUntilItsResponse() async throws {
        let fixture = try RequestFixture(codex: FakeCodex(responseJSON: Self.messageResponse, delay: 1))
        defer { fixture.cleanUp() }
        let state = fixture.state()
        defer { state.cancel() }
        XCTAssertFalse(state.preventsSystemSleep)
        state.prompt = "How thick are the walls?"; state.submit()
        try await waitUntil("The request did not keep the Mac awake.") { state.preventsSystemSleep }
        XCTAssertTrue(state.isWorking)
        XCTAssertEqual(Self.assertionTypes(named: Self.designRequestReason), [kIOPMAssertionTypePreventUserIdleSystemSleep])
        try await waitUntil("The request did not finish.") { !state.isWorking }
        XCTAssertEqual(state.messages.last?.content, "The walls are 2 mm thick.")
        XCTAssertFalse(state.preventsSystemSleep)
        XCTAssertTrue(Self.assertionTypes(named: Self.designRequestReason).isEmpty)
    }

    @MainActor
    func testStoppingARequestLetsTheMacSleep() async throws {
        let fixture = try RequestFixture(codex: FakeCodex(responseJSON: Self.messageResponse, delay: 60))
        defer { fixture.cleanUp() }
        let state = fixture.state()
        defer { state.cancel() }
        state.prompt = "How thick are the walls?"; state.submit()
        try await waitUntil("The request did not keep the Mac awake.") { state.preventsSystemSleep }
        state.stopGeneration()
        XCTAssertFalse(state.isWorking)
        XCTAssertFalse(state.preventsSystemSleep)
        XCTAssertTrue(Self.assertionTypes(named: Self.designRequestReason).isEmpty)
    }

    @MainActor
    func testPermissionPromptLetsTheMacSleepUntilItIsAnswered() async throws {
        _ = NSApplication.shared
        guard !NSScreen.screens.isEmpty else { throw XCTSkip("A window server is required for the native permission prompt.") }
        let permissions = AgentPermissionController.shared
        let originalPolicy = UserDefaults.standard.object(forKey: AgentPermissionController.preferenceKey)
        defer {
            if let originalPolicy { UserDefaults.standard.set(originalPolicy, forKey: AgentPermissionController.preferenceKey) }
            else { UserDefaults.standard.removeObject(forKey: AgentPermissionController.preferenceKey) }
        }
        permissions.policy = .ask
        // The agent asks RAD's MCP server for permission, then keeps working
        // briefly after the decision before answering.
        let server = ResourcePaths.root.appendingPathComponent("Engine/agent_server.py").path
        let call = #"{"jsonrpc":"2.0","id":2,"method":"tools/call","params":{"name":"rad_request_permission","arguments":{"operation":"Install an optional analysis helper","reason":"Inspect a supplied reference"}}}"#
        let fixture = try RequestFixture(codex: FakeCodex(body: """
        printf '%s\\n' '{"jsonrpc":"2.0","id":1,"method":"initialize","params":{"protocolVersion":"2024-11-05"}}' \
            '\(call)' | /usr/bin/python3 -I '\(server)' --workspace "$RAD_WORKSPACE" > /dev/null
        sleep 1
        cat > "$output" <<'RAD_MODEL'
        \(Self.messageResponse)
        RAD_MODEL
        """))
        defer { fixture.cleanUp() }
        let state = fixture.state()
        defer { state.cancel() }
        state.prompt = "How thick are the walls?"; state.submit()
        try await waitUntil("The permission prompt did not appear.") { Self.permissionPanel() != nil }
        let panel = try XCTUnwrap(Self.permissionPanel())
        XCTAssertTrue(state.isWorking)
        XCTAssertFalse(state.preventsSystemSleep)
        XCTAssertTrue(Self.assertionTypes(named: Self.designRequestReason).isEmpty)
        let deny = try XCTUnwrap(Self.descendants(of: XCTUnwrap(panel.contentView)).compactMap { $0 as? NSButton }
            .first { $0.title == "Deny" })
        deny.performClick(nil)
        try await waitUntil("The answered request did not keep the Mac awake again.") { state.preventsSystemSleep }
        XCTAssertTrue(state.isWorking)
        XCTAssertEqual(Self.assertionTypes(named: Self.designRequestReason), [kIOPMAssertionTypePreventUserIdleSystemSleep])
        try await waitUntil("The request did not finish.") { !state.isWorking }
        XCTAssertEqual(state.messages.last?.content, "The walls are 2 mm thick.")
        XCTAssertFalse(state.preventsSystemSleep)
        XCTAssertTrue(Self.assertionTypes(named: Self.designRequestReason).isEmpty)
    }

    private static let messageResponse = #"{"status":"message","message":"The walls are 2 mm thick.","model":null,"assetIDs":[]}"#

    /// This process's power assertions with the given name, by type.
    private static func assertionTypes(named name: String) -> [String] {
        var copied: Unmanaged<CFDictionary>?
        guard IOPMCopyAssertionsByProcess(&copied) == kIOReturnSuccess,
              let byProcess = copied?.takeRetainedValue() as? [NSNumber: [[String: Any]]] else { return [] }
        return (byProcess[NSNumber(value: getpid())] ?? [])
            .filter { $0[kIOPMAssertionNameKey] as? String == name }
            .compactMap { $0[kIOPMAssertionTypeKey] as? String }
    }

    @MainActor
    private static func permissionPanel() -> NSWindow? {
        NSApplication.shared.windows.first { $0.title == "Agent Permission" && $0.isVisible }
    }

    @MainActor
    private static func descendants(of view: NSView) -> [NSView] {
        view.subviews + view.subviews.flatMap(descendants(of:))
    }

    @MainActor
    private func waitUntil(_ failure: String, _ condition: () -> Bool) async throws {
        // The first request may provision the CAD runtime.
        let deadline = ContinuousClock.now + .seconds(120)
        while !condition() {
            guard ContinuousClock.now < deadline else { throw RADError.message(failure) }
            try await Task.sleep(for: .milliseconds(10))
        }
    }

    @MainActor
    private struct RequestFixture {
        let codex: FakeCodex
        let autosaves: URL
        let oldCodex: Any?

        init(codex: FakeCodex) throws {
            self.codex = codex
            autosaves = codex.directory.appendingPathComponent("autosaves", isDirectory: true)
            try FileManager.default.createDirectory(at: autosaves, withIntermediateDirectories: false)
            oldCodex = UserDefaults.standard.object(forKey: "codexPath")
            UserDefaults.standard.set(codex.executable.path, forKey: "codexPath")
        }

        func state() -> AppState {
            let state = AppState(autosaveStore: ProjectAutosaveStore(rootDirectory: autosaves))
            state.newProject()
            state.selectAgentVendor(.codex)
            return state
        }

        func cleanUp() {
            if let oldCodex { UserDefaults.standard.set(oldCodex, forKey: "codexPath") }
            else { UserDefaults.standard.removeObject(forKey: "codexPath") }
            codex.remove()
        }
    }
}
