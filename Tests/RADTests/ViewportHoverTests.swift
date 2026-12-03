import AppKit
import Metal
import SceneKit
import XCTest
@testable import RAD

final class ViewportHoverTests: XCTestCase {
    private let selected = CADSurfacePoint(solidIndex: 0, point: [-5, -5, 0], normal: [0, 0, 1])

    @MainActor
    func testTrackingIncludesMovementAndBoundaryEvents() throws {
        let view = try makeView()
        view.updateTrackingAreas()
        XCTAssertTrue(view.trackingAreas.contains {
            $0.options.contains(.mouseMoved) && $0.options.contains(.mouseEnteredAndExited) &&
            $0.options.contains(.inVisibleRect)
        })
    }

    @MainActor
    func testHoverShowsTheClickablePointMarkerWithoutChangingSelection() async throws {
        let view = try await readyView()
        var partChanges = 0, pointChanges = 0, clears = 0
        view.onSelectionChanged = { _ in partChanges += 1 }
        view.onPointSelectionChanged = { _ in pointChanges += 1 }
        view.onDeselectAll = { clears += 1 }

        view.mouseEntered(with: try event(.mouseEntered, at: point([0, 0, 0], in: view)))
        XCTAssertEqual(channels(in: view), [.hoveredVertex])
        view.mouseMoved(with: try event(.mouseMoved, at: point([5, 5, 0], in: view)))
        XCTAssertEqual(channels(in: view), [.hoveredVertex])
        XCTAssertEqual(view.cachedPointHighlightCount, 1, "Only the active hover marker keeps a buffer.")
        view.mouseMoved(with: try event(.mouseMoved, at: NSPoint(x: 2, y: 2)))
        XCTAssertEqual(channels(in: view), [], "Empty-space hover clears the marker.")

        view.mouseMoved(with: try event(.mouseMoved, at: point([1, 1, 0], in: view)))
        XCTAssertEqual(channels(in: view), [.hoveredVertex])
        view.mouseDragged(with: try event(.leftMouseDragged, at: NSPoint(x: 2, y: 2)))
        XCTAssertEqual(channels(in: view), [], "A button-held drag must not leave a hover marker behind.")
        view.mouseMoved(with: try event(.mouseMoved, at: point([1, 1, 0], in: view)))
        view.mouseExited(with: try event(.mouseExited, at: NSPoint(x: -1, y: -1)))
        XCTAssertEqual(channels(in: view), [])
        XCTAssertEqual(partChanges, 0)
        XCTAssertEqual(pointChanges, 0, "Preselection must not become a measurement selection.")
        XCTAssertEqual(clears, 0)
        XCTAssertEqual(view.cachedPointHighlightCount, 0)
    }

    @MainActor
    func testSelectedMarkersTakePrecedenceAndHoverOnAMarkerShowsNoNewPoint() async throws {
        let view = try makeView()
        let preview = mesh()
        view.update(mesh: preview, mode: .edges, grid: false, command: ViewportCommand(.top),
                    selectedSolids: [], hiddenSolids: [], selectedPoints: [selected])
        try await waitForPreparation(view)
        XCTAssertEqual(channels(in: view), [.selectedVertex])
        view.mouseMoved(with: try event(.mouseMoved, at: point(selected.point, in: view)))
        XCTAssertEqual(channels(in: view), [.selectedVertex], "A click there removes the point, so nothing new is previewed.")
        view.mouseMoved(with: try event(.mouseMoved, at: point([5, 5, 0], in: view)))
        XCTAssertEqual(channels(in: view), [.selectedVertex, .hoveredVertex])
        view.mouseExited(with: try event(.mouseExited, at: NSPoint(x: -1, y: -1)))
        XCTAssertEqual(channels(in: view), [.selectedVertex], "Exit clears only preselection.")

        view.mouseMoved(with: try event(.mouseMoved, at: point([5, 5, 0], in: view)))
        view.update(mesh: preview, mode: .edges, grid: false, command: nil,
                    selectedSolids: [0], hiddenSolids: [], selectedPoints: [selected])
        XCTAssertEqual(channels(in: view), [.selectedVertex, .hoveredVertex], "Selected parts still preview points on them.")
        XCTAssertEqual(view.makeFrame(width: 640, height: 480).batches.flatMap(\.masks).filter(\.selected).count, 1)
    }

    @MainActor
    func testHidingMovingAndReplacingGeometryCannotRestoreAStaleHover() async throws {
        let view = try await readyView()
        view.mouseMoved(with: try event(.mouseMoved, at: point([0, 0, 0], in: view)))
        XCTAssertEqual(channels(in: view), [.hoveredVertex])
        view.update(mesh: mesh(), mode: .edges, grid: false, command: nil, selectedSolids: [], hiddenSolids: [0])
        XCTAssertEqual(channels(in: view), [])
        view.update(mesh: mesh(), mode: .edges, grid: false, command: nil, selectedSolids: [], hiddenSolids: [])
        XCTAssertEqual(channels(in: view), [], "Showing a part must not restore an old hover.")

        view.mouseMoved(with: try event(.mouseMoved, at: point([0, 0, 0], in: view)))
        XCTAssertEqual(channels(in: view), [.hoveredVertex])
        view.update(mesh: mesh(), mode: .edges, grid: false, command: nil, selectedSolids: [], hiddenSolids: [],
                    solidTransforms: [0: [1, 0, 0, 2, 0, 1, 0, 0, 0, 0, 1, 0, 0, 0, 0, 1]])
        XCTAssertEqual(channels(in: view), [], "Moving a part clears the hover over its old position.")

        view.mouseMoved(with: try event(.mouseMoved, at: point([2, 0, 0], in: view)))
        XCTAssertEqual(channels(in: view), [.hoveredVertex])
        var replacement = mesh()
        replacement.buildID = "viewport-hover-replacement"
        view.update(mesh: replacement, mode: .edges, grid: false, command: nil, selectedSolids: [], hiddenSolids: [])
        XCTAssertEqual(view.cachedPointHighlightCount, 0)
        view.update(mesh: nil, mode: .edges, grid: false, command: nil, selectedSolids: [], hiddenSolids: [])
        XCTAssertEqual(channels(in: view), [])
        XCTAssertNil(view.surfacePoint(at: NSPoint(x: 320, y: 240)))
    }

    @MainActor
    func testCameraAndViewportChangesClearHoverAndRefreshPickingCoordinates() async throws {
        let view = try await readyView()
        let preview = mesh()
        view.mouseMoved(with: try event(.mouseMoved, at: point([0, 0, 0], in: view)))
        XCTAssertEqual(channels(in: view), [.hoveredVertex])
        view.update(mesh: preview, mode: .edges, grid: false, command: ViewportCommand(.front),
                    selectedSolids: [], hiddenSolids: [])
        XCTAssertEqual(channels(in: view), [])
        view.update(mesh: preview, mode: .edges, grid: false, command: ViewportCommand(.top),
                    selectedSolids: [], hiddenSolids: [])
        view.mouseMoved(with: try event(.mouseMoved, at: point([0, 0, 0], in: view)))
        XCTAssertEqual(channels(in: view), [.hoveredVertex])
        view.setFrameSize(NSSize(width: 800, height: 600))
        view.layout()
        XCTAssertEqual(channels(in: view), [])
        let target = point([-8, -8, 0], in: view)
        let picked = try XCTUnwrap(view.surfacePoint(at: target), "A resized viewport picks with its new projection.")
        XCTAssertEqual(picked.point[0], -8, accuracy: 1e-3)
        XCTAssertEqual(picked.point[1], -8, accuracy: 1e-3)
        view.mouseMoved(with: try event(.mouseMoved, at: target))
        XCTAssertEqual(channels(in: view), [.hoveredVertex])
    }

    @MainActor
    func testHoverIgnoresThePointerOverAnotherRADWindow() async throws {
        let view = try await readyView()
        let screen = try XCTUnwrap(NSScreen.main).visibleFrame
        let window = NSWindow(contentRect: NSRect(origin: NSPoint(x: screen.midX - 320, y: screen.midY - 240), size: view.frame.size),
                              styleMask: [.borderless], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = view
        window.orderFrontRegardless()
        defer { window.orderOut(nil) }
        let location = point([0, 0, 0], in: view)
        view.mouseMoved(with: try event(.mouseMoved, at: location))
        XCTAssertEqual(channels(in: view), [.hoveredVertex])

        let center = window.convertPoint(toScreen: view.convert(location, to: nil))
        let cover = NSWindow(contentRect: NSRect(x: center.x - 20, y: center.y - 20, width: 40, height: 40),
                             styleMask: [.borderless], backing: .buffered, defer: false)
        cover.isReleasedWhenClosed = false
        cover.orderFrontRegardless()
        defer { cover.orderOut(nil) }
        let covered = try await frontWindow(at: center, becomes: cover.windowNumber)
        try XCTSkipUnless(covered, "Another application's window is in front of the test location.")
        view.mouseMoved(with: try event(.mouseMoved, at: location))
        XCTAssertEqual(channels(in: view), [], "A popover or panel over the viewport receives the pointer there.")
        cover.orderOut(nil)
        _ = try await frontWindow(at: center, becomes: window.windowNumber)
        view.mouseMoved(with: try event(.mouseMoved, at: location))
        XCTAssertEqual(channels(in: view), [.hoveredVertex])
    }

    /// The window server publishes window ordering asynchronously.
    @MainActor
    private func frontWindow(at point: NSPoint, becomes number: Int) async throws -> Bool {
        let deadline = Date().addingTimeInterval(5)
        while NSWindow.windowNumber(at: point, belowWindowWithWindowNumber: 0) != number, Date() < deadline {
            try await Task.sleep(for: .milliseconds(5))
        }
        return NSWindow.windowNumber(at: point, belowWindowWithWindowNumber: 0) == number
    }

    @MainActor
    func testWindowResignationAndDetachmentClearOnlyHover() async throws {
        let view = try makeView()
        let window = NSWindow(contentRect: view.frame, styleMask: [.borderless], backing: .buffered, defer: false)
        window.contentView = view
        view.update(mesh: mesh(), mode: .edges, grid: false, command: ViewportCommand(.top),
                    selectedSolids: [], hiddenSolids: [], selectedPoints: [selected])
        try await waitForPreparation(view)
        let hover = point([6, 6, 0], in: view)
        view.mouseMoved(with: try event(.mouseMoved, at: hover))
        XCTAssertEqual(channels(in: view), [.selectedVertex, .hoveredVertex])
        NotificationCenter.default.post(name: NSWindow.didResignKeyNotification, object: window)
        XCTAssertEqual(channels(in: view), [.selectedVertex])
        view.mouseMoved(with: try event(.mouseMoved, at: hover))
        XCTAssertEqual(channels(in: view), [.selectedVertex, .hoveredVertex])
        XCTAssertTrue(view.resignFirstResponder())
        XCTAssertEqual(channels(in: view), [.selectedVertex], "Moving keyboard focus to the composer must clear preselection too.")
        view.mouseMoved(with: try event(.mouseMoved, at: hover))
        XCTAssertEqual(channels(in: view), [.selectedVertex, .hoveredVertex])
        view.removeFromSuperview()
        XCTAssertEqual(channels(in: view), [.selectedVertex])
    }

    @MainActor
    func testExploringTheSurfaceRetainsOnlyActiveMarkerBuffers() async throws {
        let view = try makeView()
        view.update(mesh: mesh(), mode: .edges, grid: false, command: ViewportCommand(.top),
                    selectedSolids: [], hiddenSolids: [], selectedPoints: [selected])
        try await waitForPreparation(view)
        for index in 0..<81 {
            let position = [Double(index % 9) * 2 - 8, Double(index / 9) * 2 - 8, 0]
            view.mouseMoved(with: try event(.mouseMoved, at: point(position, in: view)))
        }
        XCTAssertLessThanOrEqual(view.cachedPointHighlightCount, 2,
                                 "Exploring the surface must not retain a marker for every point ever hovered.")
        XCTAssertEqual(channels(in: view).first, .selectedVertex, "The selected marker is retained.")
    }

    @MainActor
    func testOptionPreviewsThePartAnOptionClickTogglesWithoutChangingSelection() async throws {
        let view = try makeView()
        view.update(mesh: parts(), mode: .edges, grid: false, command: ViewportCommand(.top),
                    selectedSolids: [], hiddenSolids: [])
        try await waitForPreparation(view)
        var selections = [Set<Int>](), featureChanges = 0
        view.onSelectionChanged = { selections.append($0) }
        view.onPointSelectionChanged = { _ in featureChanges += 1 }
        view.onEdgeSelectionChanged = { _ in featureChanges += 1 }
        view.onPatchSelectionChanged = { _ in featureChanges += 1 }
        let left = point([-11, 0, 0], in: view), right = point([11, 0, 0], in: view)
        let finish = try partColor(0, in: view)
        let palette = CADSceneView.highlightPalette

        view.mouseMoved(with: try event(.mouseMoved, at: left, modifiers: []))
        XCTAssertEqual(patchMasks(in: view), [false], "A plain hover previews the surface under the pointer.")
        view.flagsChanged(with: try flags(.option))
        XCTAssertEqual(patchMasks(in: view), [], "Option replaces the surface preview with the part an Option-click toggles.")
        assertEqualColor(try partColor(0, in: view), palette.hover)
        assertEqualColor(try partColor(1, in: view), finish)
        XCTAssertEqual(partMasks(in: view), [false], "The hovered part projects a hover outline.")

        view.mouseMoved(with: try event(.mouseMoved, at: right, modifiers: .option))
        assertEqualColor(try partColor(0, in: view), finish)
        assertEqualColor(try partColor(1, in: view), palette.hover)
        XCTAssertEqual(partMasks(in: view), [false])
        XCTAssertEqual(selections, [])

        view.mouseDown(with: try event(.leftMouseDown, at: right, modifiers: .option, clickCount: 1))
        view.mouseUp(with: try event(.leftMouseUp, at: right, modifiers: .option, clickCount: 1))
        XCTAssertEqual(selections, [[1]])
        assertEqualColor(try partColor(1, in: view), palette.selected)
        XCTAssertEqual(partMasks(in: view), [true], "Selection takes precedence over the part hover.")
        view.mouseDown(with: try event(.leftMouseDown, at: right, modifiers: .option, clickCount: 1))
        view.mouseUp(with: try event(.leftMouseUp, at: right, modifiers: .option, clickCount: 1))
        XCTAssertEqual(selections, [[1], []])
        assertEqualColor(try partColor(1, in: view), palette.hover)
        XCTAssertEqual(partMasks(in: view), [false], "A deselected part under a held Option shows its preview again.")

        view.mouseMoved(with: try event(.mouseMoved, at: NSPoint(x: 2, y: 2), modifiers: .option))
        assertEqualColor(try partColor(1, in: view), finish)
        XCTAssertEqual(partMasks(in: view), [])

        view.mouseMoved(with: try event(.mouseMoved, at: right, modifiers: .option))
        view.flagsChanged(with: try flags([]))
        assertEqualColor(try partColor(1, in: view), finish)
        XCTAssertEqual(partMasks(in: view), [])
        XCTAssertEqual(patchMasks(in: view), [false], "Releasing Option previews the surface again.")

        view.flagsChanged(with: try flags(.option))
        assertEqualColor(try partColor(1, in: view), palette.hover)
        view.update(mesh: parts(), mode: .edges, grid: false, command: nil, selectedSolids: [], hiddenSolids: [1])
        XCTAssertEqual(partMasks(in: view), [])
        view.update(mesh: parts(), mode: .edges, grid: false, command: nil, selectedSolids: [], hiddenSolids: [])
        assertEqualColor(try partColor(1, in: view), finish)
        XCTAssertEqual(partMasks(in: view), [], "Showing a part must not restore an old part hover.")

        view.mouseMoved(with: try event(.mouseMoved, at: left, modifiers: .option))
        XCTAssertEqual(partMasks(in: view), [false])
        view.update(mesh: parts(), mode: .edges, grid: false, command: ViewportCommand(.front),
                    selectedSolids: [], hiddenSolids: [])
        assertEqualColor(try partColor(0, in: view), finish)
        XCTAssertEqual(partMasks(in: view), [], "Camera changes clear the part hover.")
        view.update(mesh: parts(), mode: .edges, grid: false, command: ViewportCommand(.top),
                    selectedSolids: [], hiddenSolids: [])
        view.mouseMoved(with: try event(.mouseMoved, at: left, modifiers: .option))
        XCTAssertEqual(partMasks(in: view), [false])
        view.mouseExited(with: try event(.mouseExited, at: NSPoint(x: -1, y: -1), modifiers: .option))
        assertEqualColor(try partColor(0, in: view), finish)
        XCTAssertEqual(partMasks(in: view), [])
        XCTAssertEqual(selections, [[1], []])
        XCTAssertEqual(featureChanges, 0)
    }

    @MainActor
    private func readyView() async throws -> CADSceneView {
        let view = try makeView()
        view.update(mesh: mesh(), mode: .edges, grid: false, command: ViewportCommand(.top),
                    selectedSolids: [], hiddenSolids: [])
        try await waitForPreparation(view)
        return view
    }

    @MainActor
    private func makeView() throws -> CADSceneView {
        _ = try XCTUnwrap(MTLCreateSystemDefaultDevice())
        let view = CADSceneView(frame: NSRect(x: 0, y: 0, width: 640, height: 480))
        view.layout()
        return view
    }

    @MainActor
    private func point(_ position: [Double], in view: CADSceneView) -> NSPoint {
        let projected = view.projectPoint(SCNVector3(position[0], position[1], position[2]))
        return NSPoint(x: CGFloat(projected.x), y: CGFloat(projected.y))
    }

    /// Shift previews precise points; other modifiers are passed explicitly.
    @MainActor
    private func event(_ type: NSEvent.EventType, at point: NSPoint, modifiers: NSEvent.ModifierFlags = .shift,
                       clickCount: Int = 0) throws -> NSEvent {
        if type == .mouseEntered || type == .mouseExited {
            return try XCTUnwrap(NSEvent.enterExitEvent(with: type, location: point, modifierFlags: modifiers, timestamp: 0,
                windowNumber: 0, context: nil, eventNumber: 1, trackingNumber: 0, userData: nil))
        }
        return try XCTUnwrap(NSEvent.mouseEvent(with: type, location: point, modifierFlags: modifiers, timestamp: 0,
            windowNumber: 0, context: nil, eventNumber: 1, clickCount: clickCount, pressure: 0))
    }

    @MainActor
    private func flags(_ modifiers: NSEvent.ModifierFlags) throws -> NSEvent {
        try XCTUnwrap(NSEvent.keyEvent(with: .flagsChanged, location: .zero, modifierFlags: modifiers, timestamp: 0,
            windowNumber: 0, context: nil, characters: "", charactersIgnoringModifiers: "", isARepeat: false, keyCode: 58))
    }

    /// Whether each whole-part outline mask in the next frame is selected.
    @MainActor
    private func partMasks(in view: CADSceneView) -> [Bool] {
        view.makeFrame(width: 640, height: 480).batches.flatMap(\.masks).filter { !$0.outlineClippedCoverage }.map(\.selected)
    }

    /// Whether each surface patch outline mask in the next frame is selected.
    @MainActor
    private func patchMasks(in view: CADSceneView) -> [Bool] {
        view.makeFrame(width: 640, height: 480).batches.flatMap(\.masks).filter(\.outlineClippedCoverage).map(\.selected)
    }

    @MainActor
    private func partColor(_ solid: Int, in view: CADSceneView) throws -> SIMD4<Float> {
        let material = try XCTUnwrap(view.scene.rootNode.childNode(withName: "solid:\(solid)", recursively: true)?.geometry?.firstMaterial)
        return CADHighlightPalette.linear(try XCTUnwrap(material.diffuse.contents as? NSColor))
    }

    private func assertEqualColor(_ actual: SIMD4<Float>, _ expected: SIMD4<Float>,
                                  file: StaticString = #filePath, line: UInt = #line) {
        for channel in 0..<3 { XCTAssertEqual(actual[channel], expected[channel], accuracy: 1e-5, file: file, line: line) }
    }

    /// Two separate one-surface parts, side by side in the top view.
    private func parts() -> PreviewMesh {
        PreviewMesh(vertices: [[-20, -10, 0], [-2, -10, 0], [-2, 10, 0], [-20, 10, 0],
                               [2, -10, 0], [20, -10, 0], [20, 10, 0], [2, 10, 0]],
                    triangles: [[0, 1, 2], [0, 2, 3], [4, 5, 6], [4, 6, 7]], edges: [],
                    bounds: [-20, -10, 0, 20, 10, 0], volume: 1, area: 720, solids: 2,
                    buildSeconds: 0, threads: 1, buildID: "viewport-hover-parts",
                    triangleSolids: [0, 0, 1, 1], edgeSolids: [])
    }

    @MainActor
    private func waitForPreparation(_ view: CADSceneView) async throws {
        let deadline = Date().addingTimeInterval(5)
        while view.isPreparingResources, Date() < deadline { try await Task.sleep(for: .milliseconds(5)) }
        XCTAssertFalse(view.isPreparingResources)
    }

    /// Seed channels the next frame draws for point markers.
    @MainActor
    private func channels(in view: CADSceneView) -> [CADViewportFrame.SeedChannel] {
        view.makeFrame(width: 640, height: 480).seeds.map(\.channel)
    }

    private func mesh() -> PreviewMesh {
        PreviewMesh(vertices: [[-10, -10, 0], [10, -10, 0], [10, 10, 0], [-10, 10, 0]],
                    triangles: [[0, 1, 2], [0, 2, 3]], edges: [[-10, -10, 0, 10, -10, 0]],
                    bounds: [-10, -10, 0, 10, 10, 0], volume: 1, area: 400, solids: 1,
                    buildSeconds: 0, threads: 1, buildID: "viewport-hover-points",
                    triangleSolids: [0, 0], edgeSolids: [0])
    }
}
