import AppKit
import Metal
import SceneKit
import XCTest
@testable import RAD

final class ViewportTranslucencyTests: XCTestCase {
    @MainActor
    func testProductionPhysicallyBasedFacesBlendTheirCompleteShading() async throws {
        let preview = nestedBoxes()
        let view = CADSceneView(frame: NSRect(x: 0, y: 0, width: 480, height: 360))
        view.update(mesh: preview, mode: .edges, grid: false, command: nil, selectedSolids: [], hiddenSolids: [])
        let deadline = ContinuousClock.now + .seconds(10)
        while view.isPreparingResources, ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(5)) }
        XCTAssertFalse(view.isPreparingResources)
        let opaque = try await CADAgentRenderer.capturePNG(view: view)
        try opaque.write(to: URL(fileURLWithPath: "/tmp/rad-translucency-pbr-opaque.png"))
        view.update(mesh: preview, mode: .translucent, grid: false, command: nil, selectedSolids: [], hiddenSolids: [])
        let translucent = try await CADAgentRenderer.capturePNG(view: view)
        try translucent.write(to: URL(fileURLWithPath: "/tmp/rad-translucency-pbr-translucent.png"))
        let before = try XCTUnwrap(NSBitmapImageRep(data: opaque)), after = try XCTUnwrap(NSBitmapImageRep(data: translucent))
        for (x, y) in [(0, 0), (before.pixelsWide - 1, 0),
                       (0, before.pixelsHigh - 1), (before.pixelsWide - 1, before.pixelsHigh - 1)] {
            let a = try XCTUnwrap(before.colorAt(x: x, y: y)?.usingColorSpace(.sRGB))
            let b = try XCTUnwrap(after.colorAt(x: x, y: y)?.usingColorSpace(.sRGB))
            XCTAssertEqual(a.redComponent, b.redComponent, accuracy: 0.01)
            XCTAssertEqual(a.greenComponent, b.greenComponent, accuracy: 0.01)
            XCTAssertEqual(a.blueComponent, b.blueComponent, accuracy: 0.01)
            XCTAssertEqual(a.alphaComponent, b.alphaComponent, accuracy: 0.01,
                           "Translucent compositing must retain the scene background and its opacity.")
        }
        var sampleCount = 0, opaqueSum = 0.0, translucentSum = 0.0
        for y in stride(from: 0, to: before.pixelsHigh, by: 2) {
            for x in stride(from: 0, to: before.pixelsWide, by: 2) {
                let a = try XCTUnwrap(before.colorAt(x: x, y: y)?.usingColorSpace(.sRGB))
                let b = try XCTUnwrap(after.colorAt(x: x, y: y)?.usingColorSpace(.sRGB))
                let bright = (Double(a.redComponent) + Double(a.greenComponent) + Double(a.blueComponent)) / 3
                if bright > 0.65 {
                    sampleCount += 1; opaqueSum += bright
                    translucentSum += (Double(b.redComponent) + Double(b.greenComponent) + Double(b.blueComponent)) / 3
                }
            }
        }
        print("PBR bright face mean: opaque",opaqueSum / Double(sampleCount),"translucent",translucentSum / Double(sampleCount),"count",sampleCount)
        XCTAssertGreaterThan(sampleCount, 500)
        XCTAssertLessThan(translucentSum / Double(sampleCount), opaqueSum / Double(sampleCount) - 0.15,
            "Translucency must attenuate the complete physically based shaded face, including its highlights.")
        view.update(mesh: preview, mode: .edges, grid: false, command: nil, selectedSolids: [], hiddenSolids: [])
        let restoredPNG = try await CADAgentRenderer.capturePNG(view: view)
        let restored = try XCTUnwrap(NSBitmapImageRep(data: restoredPNG))
        for y in stride(from: 0, to: before.pixelsHigh, by: 15) {
            for x in stride(from: 0, to: before.pixelsWide, by: 15) {
                let a = try XCTUnwrap(before.colorAt(x: x, y: y)?.usingColorSpace(.sRGB))
                let b = try XCTUnwrap(restored.colorAt(x: x, y: y)?.usingColorSpace(.sRGB))
                XCTAssertEqual(a.redComponent, b.redComponent, accuracy: 0.01)
                XCTAssertEqual(a.greenComponent, b.greenComponent, accuracy: 0.01)
                XCTAssertEqual(a.blueComponent, b.blueComponent, accuracy: 0.01)
            }
        }
    }

    @MainActor
    func testProductionPhysicallyBasedShellRevealsEnclosedPart() async throws {
        let preview = nestedBoxes()
        let colors = [0: PartColor(red: 1, green: 0, blue: 0), 1: PartColor(red: 0, green: 0, blue: 1)]
        let view = CADSceneView(frame: NSRect(x: 0, y: 0, width: 320, height: 240))
        view.update(mesh: preview, mode: .translucent, grid: false, command: nil,
                    selectedSolids: [], hiddenSolids: [], solidColors: colors)
        let deadline = ContinuousClock.now + .seconds(10)
        while view.isPreparingResources, ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(5)) }
        XCTAssertFalse(view.isPreparingResources)
        let camera = try XCTUnwrap(view.pointOfView)
        camera.position = SCNVector3(0, 0, 10)
        camera.look(at: SCNVector3Zero)
        camera.camera?.usesOrthographicProjection = true
        camera.camera?.orthographicScale = 3
        camera.camera?.automaticallyAdjustsZRange = false
        camera.camera?.zNear = 0.1; camera.camera?.zFar = 100
        for solid in 0...1 {
            let material = try XCTUnwrap(view.scene.rootNode.childNode(withName: "solid:\(solid)", recursively: true)?.geometry?.firstMaterial)
            XCTAssertEqual(material.lightingModel, .physicallyBased,
                "This regression must exercise the production PBR lighting and specular path.")
        }
        func center() async throws -> NSColor {
            let png = try await CADAgentRenderer.capturePNG(view: view)
            let image = try XCTUnwrap(NSBitmapImageRep(data: png))
            return try XCTUnwrap(image.colorAt(x: image.pixelsWide / 2, y: image.pixelsHigh / 2)?.usingColorSpace(.sRGB))
        }
        let visible = try await center()
        view.update(mesh: preview, mode: .translucent, grid: false, command: nil,
                    selectedSolids: [], hiddenSolids: [1], solidColors: colors)
        let hidden = try await center()
        print("PBR enclosed blue: visible",visible.blueComponent,"hidden",hidden.blueComponent)
        XCTAssertGreaterThan(visible.blueComponent, hidden.blueComponent + 0.15,
            "The enclosed blue part must contribute through the production shaded red shell.")
        view.update(mesh: preview, mode: .translucent, grid: false, command: nil,
                    selectedSolids: [0], hiddenSolids: [], solidColors: colors)
        let selectedVisible = try await center()
        view.update(mesh: preview, mode: .translucent, grid: false, command: nil,
                    selectedSolids: [0], hiddenSolids: [1], solidColors: colors)
        let selectedHidden = try await center()
        XCTAssertGreaterThan(selectedVisible.blueComponent, selectedHidden.blueComponent + 0.15,
            "Selected gold PBR faces must remain translucent while preserving the enclosed part's custom color.")
    }

    @MainActor
    func testRepresentativePreviewUsesProductionTranslucency() async throws {
        guard let path = ProcessInfo.processInfo.environment["RAD_TRANSLUCENCY_PREVIEW"] else {
            throw XCTSkip("Set RAD_TRANSLUCENCY_PREVIEW to inspect a representative preview with production materials.")
        }
        let preview = try JSONDecoder().decode(PreviewMesh.self, from: Data(contentsOf: URL(fileURLWithPath: path)))
        for mode in [ViewportDisplayMode.edges, .translucent] {
            let png = try await CADAgentRenderer.renderPNG(preview: preview, display: mode, width: 1_024, height: 768)
            let prefix = ProcessInfo.processInfo.environment["RAD_TRANSLUCENCY_ARTIFACT_PREFIX"] ?? "/tmp/rad-translucency-representative"
            try png.write(to: URL(fileURLWithPath: "\(prefix)-\(mode.rawValue).png"))
        }
    }

    @MainActor
    func testTranslucentFacesRevealGeometryBehindThemAndRestoreOpaqueRendering() async throws {
        try await assertTranslucency(preview: layeredFaces())
    }

    @MainActor
    func testTranslucentClosedShellRevealsEnclosedPart() async throws {
        try await assertTranslucency(preview: nestedBoxes())
    }

    @MainActor
    private func assertTranslucency(preview: PreviewMesh) async throws {
        _ = try XCTUnwrap(MTLCreateSystemDefaultDevice())
        let view = CADSceneView(frame: NSRect(x: 0, y: 0, width: 320, height: 240))
        view.update(mesh: preview, mode: .edges, grid: false, command: nil,
                    selectedSolids: [], hiddenSolids: [])
        let deadline = ContinuousClock.now + .seconds(10)
        while view.isPreparingResources, ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(5))
        }
        XCTAssertFalse(view.isPreparingResources)
        let cameraNode = try XCTUnwrap(view.pointOfView)
        let camera = try XCTUnwrap(cameraNode.camera)
        cameraNode.position = SCNVector3(0, 0, 10)
        cameraNode.look(at: SCNVector3Zero)
        camera.usesOrthographicProjection = true
        camera.orthographicScale = 3
        camera.automaticallyAdjustsZRange = false
        camera.zNear = 0.1
        camera.zFar = 100
        view.scene.background.contents = NSColor.black

        func prepareColors() throws {
            for solid in 0...1 {
                let material = try XCTUnwrap(view.scene.rootNode.childNode(withName: "solid:\(solid)", recursively: true)?.geometry?.firstMaterial)
                material.lightingModel = .constant
                material.diffuse.contents = solid == 0 ? NSColor.red : NSColor.blue
                material.emission.contents = NSColor.black
            }
        }
        func centerPixel(_ name: String) async throws -> NSColor {
            try prepareColors()
            let png = try await CADAgentRenderer.capturePNG(view: view)
            try png.write(to: URL(fileURLWithPath: "/tmp/rad-translucency-\(name).png"))
            let image = try XCTUnwrap(NSBitmapImageRep(data: png))
            return try XCTUnwrap(image.colorAt(x: image.pixelsWide / 2, y: image.pixelsHigh / 2)?.usingColorSpace(.sRGB))
        }

        let opaque = try await centerPixel("opaque")
        XCTAssertGreaterThan(opaque.redComponent, 0.8)
        XCTAssertLessThan(opaque.blueComponent, 0.05)

        view.update(mesh: preview, mode: .translucent, grid: false, command: nil,
                    selectedSolids: [], hiddenSolids: [])
        let translucent = try await centerPixel("translucent")
        print("Translucent center RGBA:", translucent.redComponent, translucent.greenComponent, translucent.blueComponent, translucent.alphaComponent)
        XCTAssertGreaterThan(translucent.blueComponent, 0.15,
            "The blue face behind the red front face must be visible in the actual composited image, not merely have transparent material settings.")
        XCTAssertLessThan(translucent.redComponent, opaque.redComponent - 0.15,
            "The red front face must blend with the scene rather than remain opaque.")

        view.update(mesh: preview, mode: .edges, grid: false, command: nil,
                    selectedSolids: [], hiddenSolids: [])
        let restored = try await centerPixel("restored")
        XCTAssertEqual(restored.redComponent, opaque.redComponent, accuracy: 0.02)
        XCTAssertLessThan(restored.blueComponent, 0.05,
            "Returning to Edges must restore opaque depth-tested faces.")
    }

    /// Translucent display omits ordinary crease edges, which return with
    /// the edges display.
    @MainActor
    func testTranslucentDisplayDrawsNoEdges() async throws {
        _ = try XCTUnwrap(MTLCreateSystemDefaultDevice())
        let view = CADSceneView(frame: NSRect(x: 0, y: 0, width: 320, height: 240))
        view.layout()
        let preview = PreviewMesh(vertices: [[-2, -2, 0], [2, -2, 0], [2, 2, 0], [-2, 2, 0]],
                                  triangles: [[0, 1, 2], [0, 2, 3]], edges: [[-1.5, 0, 0, 1.5, 0, 0]],
                                  bounds: [-2, -2, 0, 2, 2, 0], volume: 0, area: 16, solids: 1,
                                  buildSeconds: 0, threads: 1, buildID: "/tmp/viewport-translucent-edges-test",
                                  triangleSolids: [0, 0], edgeSolids: [0])
        /// The darkest luminance across the stroke at a point on the edge,
        /// and on the plate to either side.
        func edgeAndFace(_ mode: ViewportDisplayMode) async throws -> (edge: Double, face: Double) {
            view.update(mesh: preview, mode: mode, grid: false, command: ViewportCommand(.top),
                        selectedSolids: [], hiddenSolids: [])
            let deadline = ContinuousClock.now + .seconds(10)
            while view.isPreparingResources, ContinuousClock.now < deadline {
                try await Task.sleep(for: .milliseconds(5))
            }
            XCTAssertFalse(view.isPreparingResources)
            let png = try await CADAgentRenderer.capturePNG(view: view)
            let image = try XCTUnwrap(NSBitmapImageRep(data: png))
            func darkest(_ position: SCNVector3) throws -> Double {
                let projected = view.projectPoint(position)
                let x = Int(projected.x.rounded()), y = image.pixelsHigh - 1 - Int(projected.y.rounded())
                return try (-3...3).map { offset in
                    let color = try XCTUnwrap(image.colorAt(x: x, y: y + offset)?.usingColorSpace(.sRGB))
                    return Double(color.redComponent + color.greenComponent + color.blueComponent) / 3
                }.min()!
            }
            // Lighting varies across the plate, so compare with both sides.
            let sides = (try darkest(SCNVector3(0.5, -0.25, 0)) + darkest(SCNVector3(0.5, 0.25, 0))) / 2
            return (try darkest(SCNVector3(0.5, 0, 0)), sides)
        }
        let edges = try await edgeAndFace(.edges)
        XCTAssertLessThan(edges.edge, edges.face - 0.2, "The edges display draws the crease.")
        let translucent = try await edgeAndFace(.translucent)
        XCTAssertEqual(translucent.edge, translucent.face, accuracy: 0.01, "The translucent display draws no crease.")
        let restored = try await edgeAndFace(.edges)
        XCTAssertEqual(restored.edge, edges.edge, accuracy: 0.02, "Leaving the translucent display restores the crease.")
    }

    private func layeredFaces() -> PreviewMesh {
        PreviewMesh(vertices: [[-2, -2, 1], [2, -2, 1], [2, 2, 1], [-2, 2, 1],
                               [-2, -2, 0], [2, -2, 0], [2, 2, 0], [-2, 2, 0]],
                    triangles: [[0, 1, 2], [0, 2, 3], [4, 5, 6], [4, 6, 7]], edges: [],
                    bounds: [-2, -2, 0, 2, 2, 1], volume: 1, area: 32, solids: 2,
                    buildSeconds: 0, threads: 1, buildID: "/tmp/viewport-translucency-test",
                    triangleSolids: [0, 0, 1, 1])
    }

    /// A finely triangulated plate whose halves are two planar faces, over a
    /// smaller square part beneath the first face.
    private func nestedBoxes() -> PreviewMesh {
        let triangles = [[0, 2, 1], [0, 3, 2], [4, 5, 6], [4, 6, 7],
                         [0, 1, 5], [0, 5, 4], [1, 2, 6], [1, 6, 5],
                         [2, 3, 7], [2, 7, 6], [3, 0, 4], [3, 4, 7]]
        func vertices(_ s: Double) -> [[Double]] {
            [[-s, -s, -s], [s, -s, -s], [s, s, -s], [-s, s, -s],
             [-s, -s, s], [s, -s, s], [s, s, s], [-s, s, s]]
        }
        return PreviewMesh(vertices: vertices(2) + vertices(1),
            triangles: triangles + triangles.map { $0.map { $0 + 8 } }, edges: [],
            bounds: [-2, -2, -2, 2, 2, 2], volume: 72, area: 120, solids: 2,
            buildSeconds: 0, threads: 1, buildID: "/tmp/viewport-translucency-boxes-test",
            triangleSolids: [Int](repeating: 0, count: 12) + [Int](repeating: 1, count: 12))
    }
}
