import AppKit
import SceneKit
import SwiftUI
import simd

enum ViewportProjectionMode: String, Codable, Sendable, CaseIterable, Identifiable {
    case perspective, isometric
    var id: String { rawValue }
}

enum ViewportDisplayMode: String, Codable, Sendable, CaseIterable, Identifiable {
    case shaded, edges, translucent, wireframe
    var id: String { rawValue }
    var title: String {
        switch self {
        case .shaded: return "Shaded"
        case .edges: return "Shaded + edges"
        case .translucent: return "Translucent"
        case .wireframe: return "Wireframe"
        }
    }
    /// Whether ordinary crease edges are drawn and can be hovered or picked.
    var showsEdges: Bool { self == .edges || self == .wireframe }
}

struct ViewportCommand: Equatable {
    enum Action { case fit, isometric, front, back, left, right, top, bottom }
    let id = UUID()
    let action: Action
    init(_ action: Action) { self.action = action }
}

/// A selected point's marker remains clickable even through nearer geometry.
enum ViewportPointPicking {
    /// Screen distance in points within which a click or hover belongs to a
    /// selected point's marker.
    static let markerTolerance = 8.0

    /// The index of the selected point whose marker is nearest the cursor,
    /// within the marker tolerance.
    static func marker(at cursor: SIMD2<Double>, in selection: [CADSurfacePoint],
                       screen: (CADSurfacePoint) -> SIMD2<Double>?) -> Int? {
        var nearest: (index: Int, distance: Double)?
        for (index, point) in selection.enumerated() {
            guard let position = screen(point) else { continue }
            let distance = simd_length(position - cursor)
            if distance <= markerTolerance, distance < (nearest?.distance ?? .infinity) { nearest = (index, distance) }
        }
        return nearest?.index
    }
}

enum CADViewportPick: Equatable {
    case marker(Int)
    case edge(CADCreaseEdge)
    case patch(CADSurfacePatch)
    case point(CADSurfacePoint)
}

struct CADViewport: NSViewRepresentable {
    var mesh: PreviewMesh?
    var displayMode: ViewportDisplayMode
    var projectionMode: ViewportProjectionMode
    var showGrid: Bool
    var command: ViewportCommand?
    var selectedSolids: Set<Int>
    var hiddenSolids: Set<Int>
    /// Solids the display leaves out entirely, such as reference parts on
    /// the 3D printing plate: never drawn, picked or framed.
    var omittedSolids: Set<Int> = []
    var solidColors: [Int: PartColor] = [:]
    /// Parts whose color is being edited show it rather than the selection fill.
    var colorEditedSolids: Set<Int> = []
    var selectedPoints: [CADSurfacePoint] = []
    var selectedEdges: [CADCreaseEdge] = []
    var selectedPatches: [CADSurfacePatch] = []
    var solidTransforms: [Int: [Double]] = [:]
    /// Replacing the mesh under the same key keeps the camera.
    var cameraKey: String? = nil
    var onSelectionChanged: ((Set<Int>) -> Void)? = nil
    var onPointSelectionChanged: (([CADSurfacePoint]) -> Void)? = nil
    var onEdgeSelectionChanged: (([CADCreaseEdge]) -> Void)? = nil
    var onPatchSelectionChanged: (([CADSurfacePatch]) -> Void)? = nil
    var onDeselectAll: (() -> Void)? = nil
    var onHideSelected: (() -> Void)? = nil
    var onShowAll: (() -> Void)? = nil
    var onViewReady: ((CADSceneView) -> Void)? = nil
    var assemblyGrabbingEnabled = false
    var onAssemblyGrabBegan: ((Int, [Double], AssemblyGrabProjection) -> Bool)? = nil
    var onAssemblyGrabMoved: (([Double]) -> Void)? = nil
    var onAssemblyGrabEnded: (() -> Void)? = nil
    var onAssemblyGrabCancelled: (() -> Void)? = nil

    func makeNSView(context: Context) -> CADSceneView {
        CADSceneView(frame: .zero)
    }

    func updateNSView(_ view: CADSceneView, context: Context) {
        view.onSelectionChanged = onSelectionChanged
        view.onPointSelectionChanged = onPointSelectionChanged
        view.onEdgeSelectionChanged = onEdgeSelectionChanged
        view.onPatchSelectionChanged = onPatchSelectionChanged
        view.onDeselectAll = onDeselectAll
        view.onHideSelected = onHideSelected
        view.onShowAll = onShowAll
        view.onActivated = onViewReady
        view.onAssemblyGrabBegan = onAssemblyGrabBegan
        view.onAssemblyGrabMoved = onAssemblyGrabMoved
        view.onAssemblyGrabEnded = onAssemblyGrabEnded
        view.onAssemblyGrabCancelled = onAssemblyGrabCancelled
        view.assemblyGrabbingEnabled = assemblyGrabbingEnabled
        view.update(mesh: mesh, mode: displayMode, grid: showGrid, command: command,
                    selectedSolids: selectedSolids, hiddenSolids: hiddenSolids, omittedSolids: omittedSolids,
                    projection: projectionMode, solidColors: solidColors, colorEditedSolids: colorEditedSolids,
                    selectedPoints: selectedPoints,
                    selectedEdges: selectedEdges, selectedPatches: selectedPatches, solidTransforms: solidTransforms, cameraKey: cameraKey)
        onViewReady?(view)
    }
}

final class CADSceneView: NSView {
    /// The shader argument holding a translucent face's opacity: the display's
    /// fixed translucency, or a part's color alpha in shaded and edge displays.
    static let opacityKey = "cadOpacity"
    // CAD translucency fades the whole lit face, including PBR specular
    // reflections, as premultiplied color accumulated without testing other
    // translucent faces' depth.
    private static let translucentFragment = """
    #pragma opaque
    #pragma arguments
    float cadOpacity;
    #pragma body
    _output.color *= cadOpacity;
    """
    private static let opaqueFragment = """
    #pragma opaque
    #pragma body
    _output.color.a = 1.0;
    """
    /// Each translucent face layer multiplies the remaining transmittance.
    private static let revealageFragment = """
    #pragma arguments
    float cadOpacity;
    #pragma body
    _output.color = float4(1.0 - cadOpacity);
    """
    private static let visibilityCopyName = "visibility"
    private static let revealageCopyName = "revealage"
    private static let selectionColor = NSColor(srgbRed: 0.92, green: 0.61, blue: 0.24, alpha: 1)
    private static let selectionEmission = NSColor(srgbRed: 0.12, green: 0.05, blue: 0.005, alpha: 1)
    private static let edgeInk = NSColor(srgbRed: 0.025, green: 0.035, blue: 0.05, alpha: 1)
    private static let hoverColor = selectionColor.blended(withFraction: 0.25, of: .white) ?? selectionColor
    private static let hoverHalo = selectionColor.blended(withFraction: 0.70, of: .white) ?? selectionColor
    /// The viewport's constant background, also composited under translucent faces.
    static let sceneBackgroundColor = NSColor(srgbRed: 0.071, green: 0.086, blue: 0.106, alpha: 1)
    static let highlightPalette = CADHighlightPalette(selected: selectionColor, hover: hoverColor,
        hoverHalo: hoverHalo, ink: edgeInk, background: sceneBackgroundColor)

    let scene = SCNScene()
    private let cameraNode = SCNNode()
    private let modelNode = SCNNode()
    private let edgeNode = SCNNode()
    private let gridNode = SCNNode()
    private var sceneSource: CADViewportSceneSource!
    /// The design camera. Rendering never changes it.
    var pointOfView: SCNNode? { cameraNode }
    private let device = MTLCreateSystemDefaultDevice()
    /// Shared with the render thread, which is its only renderer. Main-thread
    /// use is limited to asynchronous resource preparation.
    private lazy var renderer: SCNRenderer = {
        let renderer = SCNRenderer(device: device, options: nil)
        renderer.scene = scene
        renderer.pointOfView = cameraNode
        renderer.usesReverseZ = true
        renderer.autoenablesDefaultLighting = false
        return renderer
    }()
    private var renderLoop: ViewportRenderLoop?
    private var windowVisibilityObservation: NSKeyValueObservation?
    /// The studio lights are the scene's only illumination.
    var autoenablesDefaultLighting: Bool { renderer.autoenablesDefaultLighting }
    private var rig = CameraRig()
    private var cameraTransitionTask: Task<Void, Never>?
    private var cameraTransitionID: UUID?
    var isAnimatingCamera: Bool { cameraTransitionID != nil }
    private var loadedBuildID: String?
    private var meshBounds: [Double] = [-40, -40, 0, 40, 40, 60]
    private var lastCommand: UUID?
    private var mode: ViewportDisplayMode = .edges
    private var tracking: NSTrackingArea?
    private var zoomAnchor: SIMD3<Double>?
    private var gridVisible = true
    private var hasModel = false
    /// The camera key of the last installed model, retained while no model
    /// is shown, and whether the model being installed shares it.
    private var installedCameraKey: String?
    private var installingCameraKey: String?
    private var installKeepsCamera = false
    private var needsInitialFit = false
    private var selectedSolids = Set<Int>()
    private var selectedPoints = [CADSurfacePoint]()
    private var selectedEdges = [CADCreaseEdge]()
    private var selectedPatches = [CADSurfacePatch]()
    private var surfacePatches: CADSurfacePatches?
    private var hoveredFeature: CADViewportPick?
    /// The part an Option-click would toggle, previewed while Option is held.
    private var hoveredSolid: Int?
    private var creaseEdges = [CADCreaseEdge]()
    private var creaseProjection: CADCreaseProjection?
    private var cameraProjection: CameraRig.Projection?
    /// Every solid that is not drawn: the user's hidden parts and the omitted solids.
    private var hiddenSolids = Set<Int>()
    private var userHiddenSolids = Set<Int>()
    /// Omitted solids are also left out of the framed bounds.
    private var omittedSolids = Set<Int>()
    private var solidColors: [Int: PartColor] = [:]
    private var colorEditedSolids = Set<Int>()
    /// How far opaque depth copies sit behind their surfaces in partial opacity passes.
    private var depthRecess: Float = 0.01
    private var ownedEdgeSolids = Set<Int>()
    private var hasOwnedEdges = false
    private struct RightMouseGesture {
        let start: NSPoint
        var previous: NSPoint
        var isDragging = false
    }
    private var rightGesture: RightMouseGesture?
    private var otherDragPoint: NSPoint?
    private struct AssemblyGrabGesture {
        var solid: Int
        var start: NSPoint
        var lastDelivered: NSPoint?
    }
    private var commandGrabGesture = false
    private var assemblyGrab: AssemblyGrabGesture?
    private var pointerPoint: NSPoint?
    private var pointerModifiers: NSEvent.ModifierFlags = []
    private var commandPressed: Bool { pointerModifiers.contains(.command) }
    private var commandCursorSet = false
    private var modifierMonitor: Any?
    var isGrabbingAssembly: Bool { assemblyGrab != nil }
    private var solidTransforms: [Int: [Double]] = [:]
    private var solidMatrices: [Int: simd_double4x4] = [:]
    private var solidBounds: [Int: [Double]] = [:]
    private var originalMeshBounds: [Double] = []
    private var meshSources = [SCNGeometrySource]()
    private var solidNodes = [Int: SCNNode]()
    /// Exact faces of the installed model, and their GPU resources once prepared.
    private var installedField: CADFieldGeometry?
    private var fieldResources: CADFieldResources?
    private var fieldLights = CADFieldLights()
    /// Exact or display-mesh faces while navigating, from measured GPU times.
    var navigationPolicy = ViewportNavigationPolicy()
    private var wheelSettle: Task<Void, Never>?
    /// Whether the newest published frame asked for display meshes because
    /// the user was navigating.
    private var publishedNavigationMeshes = false
    /// Revision of everything frames show besides exact or display-mesh
    /// faces: until exact layers are complete, the render thread shows a
    /// newer revision with display meshes.
    private var presentationRevision: UInt64 = 0
    /// Shader diagnostics for measurements (CADFieldFrame.debug).
    var fieldDebugMode = 0
    /// The parts drawn with exact faces. Diagnostics and tests read it.
    var exactSolids: Set<Int> { fieldResources == nil ? [] : Set(installedField?.parts.keys ?? [:].keys) }
    /// Highlight geometry for the unoccluded overlay, created on first use.
    private var meshPositions: (any MTLBuffer)?
    private var partMasks = [Int: CADHighlightBuffers.Mask]()
    /// Marker buffers of the highlighted points only; inactive markers are
    /// released at once.
    private var pointSeeds = [CADSurfacePoint: CADHighlightBuffers.Seeds]()
    /// Retained point marker buffers. Regression tests compare it.
    var cachedPointHighlightCount: Int { pointSeeds.count }
    private var highlightedPoints = [CADSurfacePoint]()
    private var highlightedHover: CADSurfacePoint?
    private var edgeSeeds = [CADCreaseEdge: CADHighlightBuffers.Seeds]()
    private var highlightedPatches = [CADSurfacePatch]()
    private var highlightedHoverPatch: CADSurfacePatch?
    private var patchMasks = [CADSurfacePatch: CADHighlightBuffers.Mask]()
    private var highlightedEdges = [CADCreaseEdge]()
    private var highlightedHoverEdge: CADCreaseEdge?
    private var projectionSize = NSSize.zero
    private struct RenderStyle: Equatable {
        let mode: ViewportDisplayMode
        let selected: Set<Int>
        /// A visible, unselected part under an Option hover.
        let hovered: Int?
        let hidden: Set<Int>
        let colors: [Int: PartColor]
        /// Selected solids drawn in their color rather than the selection fill.
        let untinted: Set<Int>
        /// Solids whose color alpha is below 1. Shaded and edge displays draw
        /// them over the opaque scene; the other displays ignore alpha.
        let partialSolids: Set<Int>
        /// Whether a visible solid is partially opaque.
        let composesPartialOpacity: Bool

        init(mode: ViewportDisplayMode, selected: Set<Int>, hovered: Int?, hidden: Set<Int>, colors: [Int: PartColor],
             colorEdited: Set<Int>) {
            self.mode = mode
            self.selected = selected
            self.hovered = hovered.flatMap { selected.contains($0) || hidden.contains($0) ? nil : $0 }
            self.hidden = hidden
            self.colors = colors
            untinted = selected.intersection(colorEdited)
            partialSolids = mode == .shaded || mode == .edges ? Set(colors.compactMap { $0.value.alpha < 1 ? $0.key : nil }) : []
            composesPartialOpacity = !partialSolids.subtracting(hidden).isEmpty
        }

        func opacity(of solid: Int) -> Double { colors[solid]?.alpha ?? 1 }
        func tintsSelection(of solid: Int) -> Bool { selected.contains(solid) && !untinted.contains(solid) }
    }
    private var appliedStyle: RenderStyle?
    private var resourcePreparationID = UUID()
    private var meshPreparationTask: Task<Void, Never>?
    private var pendingMesh: PreviewMesh?
    private var requestedSolidTransforms: [Int: [Double]] = [:]
    private enum PendingCamera {
        case command(ViewportCommand.Action)
        case orientation(yaw: Double, elevation: Double)
        case agent(name: String, camera: CADAgentCamera)
    }
    private var pendingCamera: PendingCamera?
    private var framePublicationScheduled = false
    private var publishedGeneration: UInt64 = 0
    /// The newest frame generation the GPU has completed in this view.
    private(set) var renderedGeneration: UInt64 = 0
    /// Frames this view has completed. Diagnostics and tests compare it.
    private(set) var renderedFrameCount = 0
    /// The design camera's world transform in the newest completed frame.
    private(set) var renderedCameraTransform: simd_float4x4?
    /// Whether the newest completed frame drew the model.
    private(set) var renderedShowsModel = false
    /// Whether the newest completed frame drew exact faces.
    private(set) var renderedExactFaces = false
    private var publishedCameraTransforms: [(generation: UInt64, transform: simd_float4x4, showsModel: Bool,
                                             pixels: Int)] = []
    /// A model replaced by another display ready to install, such as the
    /// design and its 3D printing version, stays on screen in the last
    /// presented frame until the replacement and its highlights are prepared.
    /// Publishing meanwhile would present an empty interim frame.
    private var holdsFramesForReplacement = false
    private var hasHeldFrame = false
    /// True until the GPU has completed a frame showing the latest change.
    var hasPendingFrames: Bool { framePublicationScheduled || hasHeldFrame || renderedGeneration < publishedGeneration }
    var onFrameRendered: (() -> Void)?
    private(set) var isPreparingResources = false {
        didSet { resumeCaptureWaitersIfReady() }
    }
    /// A detached surface that only builds scenes for independent captures.
    /// Each capture prepares its cloned scene on its own renderer, so this
    /// view does not also prepare its unused renderer's resources.
    var preparesRendererResources = true
    var hasRenderableGeometry: Bool { hasModel }
    private var captureWaiters: [UUID: CheckedContinuation<Void, Never>] = [:]

    /// Waits without polling until capture resources are prepared. Returns
    /// false at the deadline, and throws if the waiting task is canceled.
    func waitForCaptureResources(until deadline: ContinuousClock.Instant) async throws -> Bool {
        while isPreparingResources {
            try Task.checkCancellation()
            guard ContinuousClock.now < deadline else { return false }
            let waiter = UUID()
            let timeout = Task { @MainActor [weak self] in
                try? await Task.sleep(until: deadline, clock: .continuous)
                self?.resumeCaptureWaiter(waiter)
            }
            await withTaskCancellationHandler {
                await withCheckedContinuation { continuation in
                    if Task.isCancelled { continuation.resume() } else { captureWaiters[waiter] = continuation }
                }
            } onCancel: {
                Task { @MainActor [weak self] in self?.resumeCaptureWaiter(waiter) }
            }
            timeout.cancel()
        }
        try Task.checkCancellation()
        return true
    }

    private func resumeCaptureWaiter(_ waiter: UUID) {
        captureWaiters.removeValue(forKey: waiter)?.resume()
    }

    /// `isPreparingResources` reports its changes here. Waiters recheck when
    /// they resume, so intermediate states are harmless.
    private func resumeCaptureWaitersIfReady() {
        guard !captureWaiters.isEmpty, !isPreparingResources else { return }
        let waiters = Array(captureWaiters.values)
        captureWaiters.removeAll()
        for waiter in waiters { waiter.resume() }
    }

    /// Public capture facts, read directly from the camera node that will be
    /// cloned by the renderer. Reading them never changes the user's view.
    var agentCaptureMetadata: [String: Any] {
        let pointOfView = cameraNode
        let transform = pointOfView.simdWorldTransform
        let values = (0..<4).flatMap { column in (0..<4).map { row in Double(transform[column][row]) } }
        let camera = pointOfView.camera
        return [
            "cameraTransform": values,
            "cameraTransformLayout": "column-major",
            "cameraPosition": [Double(pointOfView.simdWorldPosition.x), Double(pointOfView.simdWorldPosition.y), Double(pointOfView.simdWorldPosition.z)],
            "cameraTarget": [rig.target.x, rig.target.y, rig.target.z],
            "cameraDistance": rig.distance,
            "usesOrthographicProjection": camera?.usesOrthographicProjection ?? false,
            "orthographicScale": camera.map { Double($0.orthographicScale) } ?? rig.orthographicScale,
            "fieldOfViewDegrees": camera.map { Double($0.fieldOfView) } ?? rig.fieldOfView,
            "viewportSize": [Double(bounds.width), Double(bounds.height)],
            "backingScaleFactor": Double(window?.backingScaleFactor ?? 1),
            "display": mode.rawValue,
            "gridVisible": gridVisible,
            "hiddenSolidIndices": hiddenSolids.sorted(),
            "selectedSolidIndices": selectedSolids.sorted(),
            "solidTransformLayout": "row-major",
            "solidTransforms": solidTransforms.keys.sorted().map { ["solid": $0, "matrix": solidTransforms[$0]!] as [String: Any] },
            // Built (unposed) part coordinates; `solidTransforms` pose them.
            "selectedPatches": selectedPatches.map {
                ["solidIndex": $0.solidIndex, "index": $0.index, "area": $0.area, "centroid": $0.centroid, "bounds": $0.bounds,
                 "point": $0.point, "normal": $0.normal] as [String: Any]
            },
            "selectedEdges": selectedEdges.map {
                ["solidIndex": $0.solidIndex, "index": $0.index, "length": $0.length,
                 "closed": $0.points.first == $0.points.last, "landmarks": $0.selectionLandmarks] as [String: Any]
            },
            "selectedPoints": selectedPoints.map {
                ["solidIndex": $0.solidIndex, "point": $0.point, "normal": $0.normal] as [String: Any]
            }
        ]
    }
    var onSelectionChanged: ((Set<Int>) -> Void)?
    var onPointSelectionChanged: (([CADSurfacePoint]) -> Void)?
    var onEdgeSelectionChanged: (([CADCreaseEdge]) -> Void)?
    var onPatchSelectionChanged: (([CADSurfacePatch]) -> Void)?
    var onDeselectAll: (() -> Void)?
    var onHideSelected: (() -> Void)?
    var onShowAll: (() -> Void)?
    var onActivated: ((CADSceneView) -> Void)?
    var assemblyGrabbingEnabled = false {
        didSet {
            guard assemblyGrabbingEnabled != oldValue else { return }
            if !assemblyGrabbingEnabled { cancelAssemblyGrab() }
            refreshPointerFeedback()
        }
    }
    var onAssemblyGrabBegan: ((Int, [Double], AssemblyGrabProjection) -> Bool)?
    var onAssemblyGrabMoved: (([Double]) -> Void)?
    var onAssemblyGrabEnded: (() -> Void)?
    var onAssemblyGrabCancelled: (() -> Void)?
    private(set) var gridSpacing: Double = 0
    var onGridSpacingChanged: ((Double) -> Void)? {
        didSet { onGridSpacingChanged?(gridSpacing) }
    }
    var onCameraOrientationChanged: ((SIMD3<Double>, SIMD3<Double>, SIMD3<Double>) -> Void)? {
        didSet { notifyCameraOrientation() }
    }

    var cameraOrientation: (right: SIMD3<Double>, up: SIMD3<Double>, backward: SIMD3<Double>) {
        let transform = cameraNode.simdTransform
        return (SIMD3<Double>(SIMD3(transform.columns.0.x, transform.columns.0.y, transform.columns.0.z)),
                SIMD3<Double>(SIMD3(transform.columns.1.x, transform.columns.1.y, transform.columns.1.z)),
                SIMD3<Double>(SIMD3(transform.columns.2.x, transform.columns.2.y, transform.columns.2.z)))
    }

    private func notifyCameraOrientation() {
        guard let onCameraOrientationChanged else { return }
        let orientation = cameraOrientation
        onCameraOrientationChanged(orientation.right, orientation.up, orientation.backward)
    }

    override var acceptsFirstResponder: Bool { true }
    override var isFlipped: Bool { false }
    override var isOpaque: Bool { true }
    deinit {
        meshPreparationTask?.cancel()
        wheelSettle?.cancel()
        renderLoop?.stop()
        if let modifierMonitor { NSEvent.removeMonitor(modifierMonitor) }
    }

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        setup()
    }

    required init?(coder: NSCoder) { super.init(coder: coder); setup() }

    override func makeBackingLayer() -> CALayer {
        let layer = CAMetalLayer()
        layer.device = device
        layer.pixelFormat = CADViewportPasses.colorFormat
        layer.colorspace = CGColorSpace(name: CGColorSpace.sRGB)
        layer.framebufferOnly = true
        layer.isOpaque = true
        layer.maximumDrawableCount = 3
        layer.displaySyncEnabled = true
        layer.backgroundColor = Self.sceneBackgroundColor.cgColor
        layer.needsDisplayOnBoundsChange = false
        return layer
    }

    private func setup() {
        wantsLayer = true
        // The render thread owns the layer's contents.
        layerContentsRedrawPolicy = .never
        scene.background.contents = Self.sceneBackgroundColor
        cameraNode.camera = SCNCamera()
        cameraNode.camera?.fieldOfView = rig.fieldOfView
        cameraNode.camera?.projectionDirection = .vertical
        // Fit the clipping planes to the scene on every frame instead of
        // excluding geometry beyond an application-defined draw distance.
        cameraNode.camera?.automaticallyAdjustsZRange = true
        cameraNode.camera?.wantsHDR = false
        cameraNode.camera?.exposureOffset = 0
        scene.rootNode.addChildNode(cameraNode)
        sceneSource = CADViewportSceneSource.install(in: scene, camera: cameraNode)
        scene.rootNode.addChildNode(modelNode)
        scene.rootNode.addChildNode(edgeNode)
        scene.rootNode.addChildNode(gridNode)
        modelNode.categoryBitMask = CADViewportCategory.faces
        edgeNode.categoryBitMask = CADViewportCategory.decorations
        gridNode.categoryBitMask = CADViewportCategory.decorations
        addLight(type: .ambient, intensity: 480, color: NSColor(srgbRed: 0.63, green: 0.70, blue: 0.82, alpha: 1), parent: scene.rootNode)
        // Camera-local studio lights keep the main illumination above-right
        // and the softer fill above-left throughout orbit, pan, and zoom.
        // Surface normals still produce natural highlights on curved parts.
        addLight(type: .directional, intensity: 1_350, color: NSColor(srgbRed: 1, green: 0.96, blue: 0.87, alpha: 1),
                 parent: cameraNode, rotation: SCNVector3(-0.4, 0.35, 0))
        addLight(type: .directional, intensity: 700, color: NSColor(srgbRed: 0.62, green: 0.76, blue: 1, alpha: 1),
                 parent: cameraNode, rotation: SCNVector3(-0.15, -0.85, 0))
        fieldLights = CADFieldLights.rig(scene: scene, camera: cameraNode)
        rebuildGrid()
        applyCamera()
    }

    private func addLight(type: SCNLight.LightType, intensity: CGFloat, color: NSColor, parent: SCNNode, rotation: SCNVector3 = SCNVector3Zero) {
        let node = SCNNode()
        let light = SCNLight()
        light.type = type
        light.intensity = intensity
        light.color = color
        node.light = light
        node.eulerAngles = rotation
        parent.addChildNode(node)
    }

    func update(mesh: PreviewMesh?, mode: ViewportDisplayMode, grid: Bool, command: ViewportCommand?,
                selectedSolids: Set<Int>, hiddenSolids userHidden: Set<Int>, omittedSolids: Set<Int> = [],
                projection: ViewportProjectionMode = .perspective,
                solidColors: [Int: PartColor] = [:], colorEditedSolids: Set<Int> = [], selectedPoints: [CADSurfacePoint] = [],
                selectedEdges: [CADCreaseEdge] = [], selectedPatches: [CADSurfacePatch] = [],
                solidTransforms: [Int: [Double]] = [:], cameraKey: String? = nil) {
        let hiddenSolids = userHidden.union(omittedSolids)
        let orthographic = projection == .isometric
        let projectionChanged = rig.usesOrthographicProjection != orthographic
        let gridChanged = gridVisible != grid
        let meshChanged = mesh?.buildID != loadedBuildID
        let visibilityChanged = self.hiddenSolids != hiddenSolids
        let omissionChanged = self.omittedSolids != omittedSolids
        let modeChanged = self.mode != mode
        if meshChanged || projectionChanged {
            cancelAssemblyGrab()
            cancelCameraTransition()
        }
        if let grab = assemblyGrab, hiddenSolids.contains(grab.solid) { cancelAssemblyGrab() }
        rig.usesOrthographicProjection = orthographic
        // Selection and visibility belong to the project state, including when
        // a sidebar selection arrives before a newly installed mesh.
        self.mode = mode
        gridVisible = grid
        self.selectedSolids = selectedSolids
        var seenPoints = Set<CADSurfacePoint>()
        self.selectedPoints = selectedPoints.filter { $0.isValid && seenPoints.insert($0).inserted }
        var seenEdges = Set<CADCreaseEdge>()
        self.selectedEdges = selectedEdges.filter { $0.isValid && seenEdges.insert($0).inserted }
        var seenPatches = Set<CADSurfacePatch>()
        self.selectedPatches = selectedPatches.filter { $0.isValid && seenPatches.insert($0).inserted }
        self.hiddenSolids = hiddenSolids
        userHiddenSolids = userHidden
        self.omittedSolids = omittedSolids
        if visibilityChanged { creaseProjection = nil }
        if visibilityChanged || modeChanged { hoveredFeature = nil; hoveredSolid = nil }
        var finishes = PartColorState.solidColors(in: mesh?.parts ?? [], overrides: [:])
        finishes.merge(solidColors.filter { (0..<4_096).contains($0.key) && $0.value.isValid },
                       uniquingKeysWith: { _, override in override })
        self.solidColors = finishes
        self.colorEditedSolids = colorEditedSolids
        requestedSolidTransforms = solidTransforms
        if gridChanged { gridNode.isHidden = !grid }
        var installedModel = false
        if meshChanged {
            let replacing = hasModel
            holdsFramesForReplacement = false
            loadedBuildID = mesh?.buildID
            invalidateResourcePreparation()
            modelNode.isHidden = true
            edgeNode.isHidden = true
            appliedStyle = nil
            if let mesh {
                // Another display of the model last shown under the same camera
                // key, even after an empty interim, keeps the user's camera.
                installKeepsCamera = cameraKey != nil && cameraKey == installedCameraKey
                installingCameraKey = cameraKey
                // Copies of a preview share its converted buffers, so a version
                // or image another view already prepared installs directly.
                let shared = CADViewportPreparedMesh.shared(for: mesh)
                if shared == nil, CADViewportPreparedMesh.requiresBackgroundPreparation(mesh) {
                    prepareMesh(mesh)
                } else if let prepared = try? shared ?? CADViewportPreparedMesh.prepareShared(mesh) {
                    install(prepared)
                    installedModel = hasModel
                    holdsFramesForReplacement = replacing && installedModel
                } else { clearModel() }
            } else {
                clearModel()
            }
        }
        if pendingMesh != nil {
            if let command, command.id != lastCommand {
                lastCommand = command.id
                pendingCamera = .command(command.action)
            }
            if projectionChanged { applyCamera() }
            if meshChanged || projectionChanged || visibilityChanged || modeChanged || gridChanged { requestRedraw() }
            return
        }
        let poseChanged = updateSolidTransforms(solidTransforms, reinstalling: meshChanged,
                                                omissionChanged: omissionChanged)
        let styleChanged = applyStyle()
        let highlightsChanged = updateFeatureHighlights()
        if let command, command.id != lastCommand {
            lastCommand = command.id
            perform(command.action)
        } else if projectionChanged {
            applyCamera()
        }
        // Colors and selection change existing material uniforms. They do not
        // need a new preparation pass or invalidate the one already running.
        if installedModel || (styleChanged && isPreparingResources && modeChanged) {
            prepareModelResources()
        } else {
            updateModelVisibility()
        }
        if meshChanged || poseChanged || styleChanged || highlightsChanged || gridChanged { requestRedraw() }
    }

    /// Moving a rigid body changes node poses only. Display buffers, selected
    /// points (in part coordinates), and materials stay attached to the
    /// original preview.
    @discardableResult
    private func updateSolidTransforms(_ requested: [Int: [Double]], reinstalling: Bool,
                                       omissionChanged: Bool = false) -> Bool {
        if !reinstalling, !omissionChanged, requested == solidTransforms { return false }
        var matrices: [Int: simd_double4x4] = [:]
        let valid = requested.count <= 4_096 && requested.allSatisfy { solid, values in
            guard solidBounds[solid] != nil, let matrix = ViewportRigidTransform.matrix(values) else { return false }
            matrices[solid] = matrix
            return true
        }
        let next = valid ? requested : [:]
        guard reinstalling || omissionChanged || next != solidTransforms else { return false }
        solidTransforms = next
        solidMatrices = valid ? matrices : [:]
        hoveredFeature = nil
        hoveredSolid = nil
        creaseProjection = nil
        zoomAnchor = nil
        let sceneMatrices = solidMatrices.mapValues(ViewportRigidTransform.sceneMatrix)
        func apply(_ node: SCNNode, solid: Int) {
            let matrix = sceneMatrices[solid] ?? matrix_identity_float4x4
            if node.simdTransform != matrix { node.simdTransform = matrix }
        }
        SCNTransaction.begin()
        SCNTransaction.disableActions = true
        for node in modelNode.childNodes {
            if let solid = solidIndex(of: node) { apply(node, solid: solid) }
        }
        for node in edgeNode.childNodes {
            if let solid = solidIndex(of: node, prefix: "edges:") { apply(node, solid: solid) }
        }
        SCNTransaction.commit()
        // Placed and omitted solids change the framed bounds.
        let reframed = !next.isEmpty || !omittedSolids.isEmpty
        if reframed {
            let bounds = solidBounds.compactMap { solid, bounds -> [Double]? in
                guard !omittedSolids.contains(solid) else { return nil }
                return ViewportRigidTransform.bounds(bounds, matrix: solidMatrices[solid] ?? matrix_identity_double4x4)
            }
            if !bounds.isEmpty {
                meshBounds = (0..<3).map { axis in bounds.map { $0[axis] }.min()! }
                    + (0..<3).map { axis in bounds.map { $0[axis + 3] }.max()! }
            } else if !originalMeshBounds.isEmpty { meshBounds = originalMeshBounds }
        } else if !originalMeshBounds.isEmpty { meshBounds = originalMeshBounds }
        if reinstalling, reframed {
            if installKeepsCamera { rig.adoptBounds(meshBounds) }
            else { rig.fit(bounds: meshBounds, width: bounds.width, height: bounds.height) }
            rebuildGrid()
            applyCamera()
        }
        return true
    }

    private func install(_ prepared: CADViewportPreparedMesh) {
        let mesh = prepared.mesh
        appliedStyle = nil
        func makeSource(_ data: Data, semantic: SCNGeometrySource.Semantic) -> SCNGeometrySource {
            SCNGeometrySource(data: data, semantic: semantic, vectorCount: prepared.vertexCount,
                usesFloatComponents: true, componentsPerVector: 3, bytesPerComponent: MemoryLayout<Float>.size,
                dataOffset: 0, dataStride: 3 * MemoryLayout<Float>.size)
        }
        let source = makeSource(prepared.vertexData, semantic: .vertex)
        let normalSource = makeSource(prepared.normalData, semantic: .normal)
        resetHighlightResources()
        surfacePatches = prepared.surfacePatches
        creaseEdges = prepared.creaseEdges
        meshSources = [source, normalSource]
        let elements = prepared.elements
        modelNode.childNodes.forEach { $0.removeFromParentNode() }
        modelNode.geometry = nil
        solidNodes.removeAll()
        installedField = prepared.field
        fieldResources = nil
        let exact = Set(prepared.field?.parts.keys ?? [:].keys)
        for solid in elements.keys.sorted() {
            let indices = elements[solid]!
            let element = SCNGeometryElement(data: indices, primitiveType: .triangles,
                                             primitiveCount: indices.count / (3 * MemoryLayout<Int32>.size),
                                             bytesPerIndex: MemoryLayout<Int32>.size)
            let geometry = SCNGeometry(sources: [source, normalSource], elements: [element])
            // The part's own bounds. Otherwise SceneKit scans the whole shared
            // vertex source for every geometry that uses it.
            if let box = prepared.solidBounds[solid], box.count == 6 {
                geometry.boundingBox = (SCNVector3(box[0], box[1], box[2]), SCNVector3(box[3], box[4], box[5]))
            }
            let material = SCNMaterial()
            material.lightingModel = .physicallyBased
            material.diffuse.contents = NSColor(srgbRed: 0.70, green: 0.75, blue: 0.80, alpha: 1)
            material.metalness.contents = 0.28
            material.roughness.contents = 0.42
            material.isDoubleSided = false
            geometry.materials = [material]
            let node = SCNNode(geometry: geometry)
            node.name = "solid:\(solid)"
            // Solids with exact faces keep their display meshes for mesh
            // frames, hit testing and automatic clipping.
            let isExact = exact.contains(solid)
            node.categoryBitMask = isExact ? CADViewportCategory.meshFaces : CADViewportCategory.faces
            modelNode.addChildNode(node)
            solidNodes[solid] = node
            // Translucent passes draw the same shared buffers with their own
            // fixed materials. Children follow the solid's pose and hiding.
            for category in [CADViewportCategory.visibility, CADViewportCategory.revealage] {
                let copy = Self.translucentCopy(of: geometry, category: category, visible: mode == .translucent)
                if isExact {
                    copy.categoryBitMask = category == CADViewportCategory.visibility
                        ? CADViewportCategory.meshVisibility : CADViewportCategory.meshRevealage
                }
                node.addChildNode(copy)
            }
        }
        solidBounds = prepared.solidBounds
        originalMeshBounds = mesh.bounds
        depthRecess = CADTranslucency.depthRecess(mesh)
        installEdges(prepared)
        edgeNode.renderingOrder = 1
        meshBounds = mesh.bounds
        let first = !hasModel
        hasModel = true
        installedCameraKey = installingCameraKey
        if installKeepsCamera {
            rig.adoptBounds(meshBounds)
        } else {
            needsInitialFit = bounds.width < 10 || bounds.height < 10
            rig.fit(bounds: meshBounds, width: bounds.width, height: bounds.height)
            if first {
                rig.yaw = -.pi / 4
                rig.elevation = 0.6154797087
                rig.roll = 0
            }
        }
        rebuildGrid()
        applyCamera()
    }

    private func clearModel() {
        invalidateResourcePreparation()
        resetHighlightResources()
        modelNode.geometry = nil
        modelNode.childNodes.forEach { $0.removeFromParentNode() }
        solidNodes.removeAll()
        installedField = nil
        fieldResources = nil
        edgeNode.geometry = nil
        edgeNode.childNodes.forEach { $0.removeFromParentNode() }
        ownedEdgeSolids.removeAll()
        hasOwnedEdges = false
        hasModel = false
        solidBounds.removeAll()
        originalMeshBounds.removeAll()
        solidTransforms.removeAll()
        solidMatrices.removeAll()
        appliedStyle = nil
        updateModelVisibility()
    }

    /// A depth-only or transmittance copy of a solid's faces, sharing its
    /// geometry buffers. Shown in translucent mode, and while shaded and edge
    /// displays draw partially opaque solids over the opaque scene.
    static func translucentCopy(of geometry: SCNGeometry, category: Int, visible: Bool) -> SCNNode {
        let copy = SCNGeometry(sources: geometry.sources, elements: geometry.elements)
        copy.boundingBox = geometry.boundingBox
        let material = SCNMaterial()
        material.lightingModel = .constant
        material.isDoubleSided = true
        let visibility = category == CADViewportCategory.visibility || category == CADViewportCategory.meshVisibility
        if visibility {
            // Nearest solid depth belongs only to ordinary decorations, and
            // to partially opaque faces behind opaque solids.
            material.colorBufferWriteMask = []
            material.writesToDepthBuffer = true
            material.readsFromDepthBuffer = true
        } else {
            // Multiplicative transmittance is independent of draw order and
            // never rejected by another translucent face's depth.
            material.shaderModifiers = [.fragment: Self.revealageFragment]
            material.setValue(NSNumber(value: CADTranslucency.alpha), forKey: opacityKey)
            material.blendMode = .multiply
            material.writesToDepthBuffer = false
            material.readsFromDepthBuffer = false
        }
        copy.materials = [material]
        let node = SCNNode(geometry: copy)
        node.name = visibility ? visibilityCopyName : revealageCopyName
        node.categoryBitMask = category
        node.isHidden = !visible
        return node
    }

    /// Translucent mode shows every solid's copies with its fixed opacity
    /// (`exact` solids' copies only in mesh frames). Shaded and edge displays
    /// use a partially opaque solid's copies with its color alpha, depth
    /// tested against opaque solids, whose depth-only copies then draw first
    /// in each of those passes, `recess` behind their surfaces.
    private static func styleCopies(of node: SCNNode, exact: Bool, translucent: Bool, partial: Bool, layered: Bool,
                                    opacity: Float, recess: Float) {
        for copy in node.childNodes {
            switch copy.name {
            case visibilityCopyName:
                let shown = translucent || layered
                if copy.isHidden == shown { copy.isHidden = !shown }
                let opaqueDepth = layered && !partial
                copy.categoryBitMask = !layered ? (exact ? CADViewportCategory.meshVisibility : CADViewportCategory.visibility)
                    : partial ? CADViewportCategory.partialVisibility : CADViewportCategory.opaqueVisibility
                copy.renderingOrder = opaqueDepth ? CADTranslucency.opaqueDepthRenderingOrder : 0
                if let material = copy.geometry?.firstMaterial {
                    CADTranslucency.recess(material, by: opaqueDepth ? recess : nil)
                }
            case revealageCopyName:
                let shown = translucent || partial
                if copy.isHidden == shown { copy.isHidden = !shown }
                copy.categoryBitMask = partial ? CADViewportCategory.partialRevealage
                    : exact ? CADViewportCategory.meshRevealage : CADViewportCategory.revealage
                if let material = copy.geometry?.firstMaterial {
                    material.setValue(NSNumber(value: opacity), forKey: opacityKey)
                    material.readsFromDepthBuffer = partial
                }
            default:
                break
            }
        }
    }

    /// Switches a solid's face material between opaque shading and additive
    /// translucent accumulation. Convex-only dual-layer sorting changes with
    /// the view on CAD shells. Translucent faces instead add premultiplied
    /// color without testing each other's depth, so every contribution is
    /// independent of object and triangle submission order; depth-only and
    /// transmittance copies supply decoration occlusion and coverage.
    /// Partially opaque faces in shaded and edge displays read the depth of
    /// opaque solids, which their accumulation pass draws first.
    static func configureFaceMaterial(_ material: SCNMaterial, translucent: Bool,
                                      opacity: Float = CADTranslucency.alpha, readsDepth: Bool = false) {
        material.transparency = 1
        material.shaderModifiers = [.fragment: translucent ? translucentFragment : opaqueFragment]
        if translucent { material.setValue(NSNumber(value: opacity), forKey: opacityKey) }
        material.transparencyMode = .aOne
        material.blendMode = translucent ? .add : .alpha
        material.writesToDepthBuffer = !translucent
        material.readsFromDepthBuffer = !translucent || readsDepth
        material.isDoubleSided = translucent
    }

    private func invalidateResourcePreparation() {
        meshPreparationTask?.cancel()
        meshPreparationTask = nil
        pendingMesh = nil
        pendingCamera = nil
        resourcePreparationID = UUID()
        isPreparingResources = false
    }

    private func prepareMesh(_ mesh: PreviewMesh) {
        let token = UUID()
        resourcePreparationID = token
        pendingMesh = mesh
        isPreparingResources = true
        updateModelVisibility()
        meshPreparationTask = Task { @MainActor [weak self] in
            do {
                let prepared = try await CADViewportPreparedMesh.prepareSharedInBackground(mesh)
                guard !Task.isCancelled, let self, self.resourcePreparationID == token else { return }
                self.meshPreparationTask = nil
                self.pendingMesh = nil
                guard let prepared else { self.clearModel(); self.requestRedraw(); return }
                self.install(prepared)
                _ = self.updateSolidTransforms(self.requestedSolidTransforms, reinstalling: true)
                _ = self.applyStyle()
                _ = self.updateFeatureHighlights()
                let camera = self.pendingCamera
                self.pendingCamera = nil
                switch camera {
                case .command(let action): self.perform(action)
                case .orientation(let yaw, let elevation):
                    var destination = self.rig
                    destination.yaw = yaw; destination.elevation = elevation
                    self.fitOrientationCubeView(destination)
                case .agent(let name, let camera): try self.configureAgentView(named: name, camera: camera)
                case nil: break
                }
                self.prepareModelResources()
                self.requestRedraw()
            } catch {
                guard let self, self.resourcePreparationID == token else { return }
                self.clearModel()
                self.requestRedraw()
            }
        }
    }

    private func prepareModelResources() {
        guard pendingMesh == nil, hasModel else { return }
        let token = UUID()
        resourcePreparationID = token
        var remaining = 0
        func finished() {
            remaining -= 1
            guard remaining == 0, resourcePreparationID == token else { return }
            isPreparingResources = false
            // Even if preparation fails, let SceneKit attempt its normal
            // rendering path rather than leaving the model hidden.
            updateModelVisibility()
            requestRedraw()
        }
        // Exact faces need their buffers and pipelines on every surface,
        // including detached capture surfaces, before the model is revealed.
        if let field = installedField, fieldResources == nil, let device {
            remaining += 1
            Task { @MainActor [weak self] in
                let resources = await field.gpu.resources(for: field, device: device)
                guard let self, self.installedField?.gpu === field.gpu else { return }
                self.fieldResources = resources
                if self.resourcePreparationID == token { finished() }
            }
        }
        if preparesRendererResources {
            remaining += 1
            // Upload geometry and prepare the material/light pipelines before the
            // model is revealed, rather than compiling on the first orbit frame.
            // The renderer's asynchronous overload performs this work off the UI
            // thread, on the renderer the render thread draws with. Including the
            // scene root gives it the complete light setup. Keep the view alive
            // through completion, then release its final capture on the main
            // queue even if the containing SwiftUI view has been removed.
            renderer.prepare([scene.rootNode], completionHandler: { [self] _ in
                DispatchQueue.main.async {
                    guard self.resourcePreparationID == token else { return }
                    finished()
                }
            })
        }
        isPreparingResources = remaining > 0
        updateModelVisibility()
    }

    private func updateModelVisibility() {
        let hidden = !hasModel || isPreparingResources
        if modelNode.isHidden != hidden { modelNode.isHidden = hidden }
        let edgesHidden = hidden || !mode.showsEdges
        if edgeNode.isHidden != edgesHidden { edgeNode.isHidden = edgesHidden }
    }

    private func resetHighlightResources() {
        hoveredFeature = nil
        hoveredSolid = nil
        surfacePatches = nil
        patchMasks.removeAll()
        highlightedPatches.removeAll()
        highlightedHoverPatch = nil
        creaseEdges.removeAll()
        creaseProjection = nil
        edgeSeeds.removeAll()
        highlightedEdges.removeAll()
        highlightedHoverEdge = nil
        pointSeeds.removeAll()
        highlightedPoints.removeAll()
        highlightedHover = nil
        partMasks.removeAll()
        meshPositions = nil
        meshSources.removeAll()
    }

    /// Cache buffers for the active highlights, including a feature hovered
    /// for the first time. Selecting that feature reuses the same buffer.
    @discardableResult
    private func updateFeatureHighlights() -> Bool {
        var hover: CADSurfacePoint?
        var hoverEdge: CADCreaseEdge?
        var hoverPatch: CADSurfacePatch?
        switch hoveredFeature {
        case .point(let point) where !selectedPoints.contains(point): hover = point
        case .edge(let edge) where !selectedEdges.contains(edge): hoverEdge = edge
        case .patch(let patch) where !selectedPatches.contains(patch): hoverPatch = patch
        default: break
        }
        guard highlightedPoints != selectedPoints || highlightedHover != hover ||
                highlightedEdges != selectedEdges || highlightedHoverEdge != hoverEdge ||
                highlightedPatches != selectedPatches || highlightedHoverPatch != hoverPatch else { return false }
        highlightedPatches = selectedPatches
        highlightedHoverPatch = hoverPatch
        let activePatches = Set(selectedPatches + (hoverPatch.map { [$0] } ?? []))
        patchMasks = patchMasks.filter { activePatches.contains($0.key) }
        highlightedPoints = selectedPoints
        highlightedHover = hover
        highlightedEdges = selectedEdges
        highlightedHoverEdge = hoverEdge
        let activeEdges = Set(selectedEdges + (hoverEdge.map { [$0] } ?? []))
        edgeSeeds = edgeSeeds.filter { activeEdges.contains($0.key) }
        if let device {
            for edge in activeEdges where edgeSeeds[edge] == nil {
                var line = [SIMD3<Float>]()
                line.reserveCapacity(2 * max(0, edge.points.count - 1))
                var previous: SIMD3<Float>?
                for point in edge.points {
                    let next = SIMD3(Float(point[0]), Float(point[1]), Float(point[2]))
                    if let previous {
                        line.append(previous)
                        line.append(next)
                    }
                    previous = next
                }
                edgeSeeds[edge] = CADHighlightBuffers.Seeds(device: device, points: line, primitive: .line)
            }
        }
        let active = Set(selectedPoints + (hover.map { [$0] } ?? []))
        pointSeeds = pointSeeds.filter { active.contains($0.key) }
        if let device {
            // Overlay buffers need no renderer preparation.
            for point in active where pointSeeds[point] == nil {
                let center = SIMD3(Float(point.point[0]), Float(point.point[1]), Float(point.point[2]))
                pointSeeds[point] = CADHighlightBuffers.Seeds(device: device, points: [center], primitive: .point)
            }
        }
        return true
    }

    /// The preview's positions, uploaded once for projected outline masks.
    private func highlightPositions() -> (any MTLBuffer)? {
        if let meshPositions { return meshPositions }
        guard let device, let data = meshSources.first?.data, !data.isEmpty else { return nil }
        meshPositions = data.withUnsafeBytes { raw in
            raw.baseAddress.flatMap { device.makeBuffer(bytes: $0, length: data.count, options: .storageModeShared) }
        }
        return meshPositions
    }

    /// The patch shares the part's positions and references only its triangles.
    private func patchMask(_ patch: CADSurfacePatch) -> CADHighlightBuffers.Mask? {
        if let mask = patchMasks[patch] { return mask }
        guard let device, let indices = surfacePatches?.triangleIndices(for: patch), let positions = highlightPositions(),
              let mask = CADHighlightBuffers.Mask(device: device, positions: positions, triangleIndices: indices) else { return nil }
        patchMasks[patch] = mask
        return mask
    }

    /// A selected part's filled projection, sharing its scene geometry indices.
    private func partMask(_ solid: Int) -> CADHighlightBuffers.Mask? {
        if let mask = partMasks[solid] { return mask }
        guard let device, let positions = highlightPositions(),
              let element = solidNodes[solid]?.geometry?.elements.first, element.bytesPerIndex == MemoryLayout<Int32>.size,
              let mask = CADHighlightBuffers.Mask(device: device, positions: positions, triangleIndices: element.data) else { return nil }
        partMasks[solid] = mask
        return mask
    }

    /// Highlight geometry, exact faces and parameters for one frame of
    /// `width`×`height` pixels. Captures call this with their own output size.
    func makeFrame(width: Int, height: Int) -> CADViewportFrame {
        var frame = CADViewportFrame(width: width, height: height, referenceHeight: Double(bounds.height),
                                     translucent: mode == .translucent, palette: Self.highlightPalette)
        guard hasModel, !isPreparingResources, width > 0, height > 0 else { return frame }
        let style = appliedStyle
        if let style, style.composesPartialOpacity {
            frame.partialOpacity = true
            frame.partialEdges = style.mode == .edges && hasOwnedEdges
                && style.partialSolids.contains { !hiddenSolids.contains($0) && ownedEdgeSolids.contains($0) }
        }
        if mode != .wireframe, let resources = fieldResources {
            var instances: [CADFieldInstance] = []
            for solid in resources.parts.keys.sorted() where !hiddenSolids.contains(solid) {
                let highlight = partHighlight(selected: tintsSelection(of: solid), hovered: hoveredPart == solid)
                let color = highlight ?? assignedColor(for: solid) ?? NSColor(srgbRed: 0.70, green: 0.75, blue: 0.80, alpha: 1)
                let albedo = CADHighlightPalette.linear(color), glow = CADHighlightPalette.linear(Self.selectionEmission)
                let partial = style?.partialSolids.contains(solid) == true
                instances.append(CADFieldInstance(
                    solid: solid, model: ViewportRigidTransform.sceneMatrix(solidMatrices[solid] ?? matrix_identity_double4x4),
                    albedo: SIMD3(albedo.x, albedo.y, albedo.z),
                    emission: highlight != nil ? SIMD3(glow.x, glow.y, glow.z) : .zero,
                    alpha: partial ? Float(style?.opacity(of: solid) ?? 1) : 1))
            }
            let visible = solidNodes.keys.filter { !hiddenSolids.contains($0) }.count
            let field = CADFieldFrame(resources: resources, instances: instances, lights: fieldLights,
                                      complete: instances.count == visible, debug: fieldDebugMode)
            // Stored partially opaque layers are depth tested only against
            // exact opaque parts: with parts drawn from display meshes, the
            // frame draws every part from its display mesh.
            if !frame.partialOpacity || field.complete { frame.field = field }
        }
        if let field = frame.field {
            let camera = cameraNode.camera
            let orthographic = camera?.usesOrthographicProjection ?? false
            let extent = Float(orthographic ? camera?.orthographicScale ?? 1 : Double(camera?.fieldOfView ?? 0))
            frame.key = CADExactKey(field: field, camera: cameraNode.simdWorldTransform,
                                    projection: SIMD2(extent, orthographic ? 1 : 0), width: width, height: height,
                                    translucent: frame.translucent)
        }
        let projection = assemblyGrabProjection(viewportSize: CGSize(width: width, height: height))
        let pixels = SIMD2(Double(width), Double(height))
        var area: CADSilhouetteBatching.Rect?
        func include(_ rect: CADSilhouetteBatching.Rect) { area = area.map { $0.union(rect) } ?? rect }
        func model(_ solid: Int) -> simd_float4x4 {
            ViewportRigidTransform.sceneMatrix(solidMatrices[solid] ?? matrix_identity_double4x4)
        }
        // A missing projection conservatively covers the whole frame; a box
        // entirely behind the eye or outside the frame contributes nothing.
        func project(_ bounds: [Double], _ transform: simd_float4x4) -> CADSilhouetteBatching.Rect? {
            guard let projection else { return .full }
            return CADSilhouetteBatching.project(bounds: bounds, transform: transform, projection: projection, pixels: pixels)
        }
        func highlight(_ solid: Int, _ seeds: CADHighlightBuffers.Seeds?, _ channel: CADViewportFrame.SeedChannel) {
            guard !hiddenSolids.contains(solid), solidNodes[solid] != nil, let seeds else { return }
            let transform = model(solid)
            guard let rect = project(seeds.bounds, transform) else { return }
            include(rect)
            frame.seeds.append(.init(buffer: seeds, channel: channel, model: transform))
        }
        for point in highlightedPoints { highlight(point.solidIndex, pointSeeds[point], .selectedVertex) }
        if let point = highlightedHover { highlight(point.solidIndex, pointSeeds[point], .hoveredVertex) }
        frame.verticesEnabled = !frame.seeds.isEmpty
        for edge in highlightedEdges { highlight(edge.solidIndex, edgeSeeds[edge], .selectedEdge) }
        if let edge = highlightedHoverEdge { highlight(edge.solidIndex, edgeSeeds[edge], .hoveredEdge) }
        var masks = [CADViewportFrame.Mask](), rectangles = [CADSilhouetteBatching.Rect?]()
        for solid in selectedSolids.sorted() where !hiddenSolids.contains(solid) {
            guard let mask = partMask(solid) else { continue }
            let transform = model(solid)
            var item = CADViewportFrame.Mask(buffer: mask, selected: true, model: transform)
            if let field = frame.field, field.resources.parts[solid] != nil { item.field = (field.resources, solid) }
            masks.append(item)
            rectangles.append(project(solidBounds[solid] ?? originalMeshBounds, transform))
        }
        // Keep the stored coverage of exact parts independent of part and
        // patch hover. Touching masks of either kind need separate contours.
        func appendBatches() {
            for batch in CADSilhouetteBatching.make(rectangles) {
                include(batch.rect)
                frame.batches.append(.init(rect: batch.rect, masks: batch.items.map { masks[$0] }))
            }
            masks.removeAll(keepingCapacity: true)
            rectangles.removeAll(keepingCapacity: true)
        }
        appendBatches()
        if let solid = hoveredPart, let mask = partMask(solid) {
            let transform = model(solid)
            var item = CADViewportFrame.Mask(buffer: mask, selected: false, model: transform)
            if let field = frame.field, field.resources.parts[solid] != nil { item.field = (field.resources, solid) }
            masks.append(item)
            rectangles.append(project(solidBounds[solid] ?? originalMeshBounds, transform))
            appendBatches()
        }
        func appendPatch(_ patch: CADSurfacePatch, selected: Bool) {
            guard !hiddenSolids.contains(patch.solidIndex) else { return }
            let transform = model(patch.solidIndex)
            guard let rect = project(patch.bounds, transform), let mask = patchMask(patch) else { return }
            masks.append(.init(buffer: mask, selected: selected, model: transform, outlineClippedCoverage: true))
            rectangles.append(rect)
        }
        for patch in highlightedPatches { appendPatch(patch, selected: true) }
        if let patch = highlightedHoverPatch { appendPatch(patch, selected: false) }
        appendBatches()
        frame.highlightBounds = area
        return frame
    }

    /// This view's own scene, not a copy, rendered offscreen in its current
    /// state through the viewport's passes. Tests use it to check the live
    /// scene's own nodes and delegates.
    func imageOfLiveScene(width: Int, height: Int) throws -> CGImage {
        sceneSource.synchronizeCameras()
        SCNTransaction.flush()
        return try CADViewportCapture.image(of: makeFrame(width: width, height: height), source: sceneSource)
    }

    private func installEdges(_ prepared: CADViewportPreparedMesh) {
        edgeNode.geometry = nil
        edgeNode.childNodes.forEach { $0.removeFromParentNode() }
        ownedEdgeSolids.removeAll()
        hasOwnedEdges = prepared.hasOwnedEdges
        for solid in prepared.edges.keys.sorted() {
            let node = SCNNode(geometry: CADStrokeGeometry.make(prepared.edges[solid]!, color: Self.edgeInk,
                viewportHeight: bounds.height))
            node.name = solid < 0 ? "legacy-edges" : "edges:\(solid)"
            // Strokes of exact faces may lie this far behind them (1.5 times
            // the display mesh's deviation bound, which covers chord sagitta).
            if let part = prepared.field?.parts[solid], let geometry = node.geometry {
                CADStrokeGeometry.setDepthAllowance(1.5 * part.deviation, on: geometry)
            }
            node.categoryBitMask = CADViewportCategory.decorations
            node.renderingOrder = 1
            node.geometry?.firstMaterial?.writesToDepthBuffer = false
            node.geometry?.firstMaterial?.isDoubleSided = true
            edgeNode.addChildNode(node)
            if solid >= 0 { ownedEdgeSolids.insert(solid) }
        }
    }

    @discardableResult
    private func applyStyle() -> Bool {
        let style = RenderStyle(mode: mode, selected: selectedSolids, hovered: hoveredSolid, hidden: hiddenSolids, colors: solidColors,
                                colorEdited: colorEditedSolids)
        guard appliedStyle != style else { return false }
        let previous = appliedStyle
        appliedStyle = style
        let translucent = mode == .translucent
        // Partially opaque solids are drawn over the opaque scene, which
        // then supplies their occluding depth.
        let partialSolids = style.partialSolids, layered = style.composesPartialOpacity
        let previousPartial = previous?.partialSolids ?? [], previousLayered = previous?.composesPartialOpacity ?? false
        let exactSolids = Set(installedField?.parts.keys ?? [:].keys)
        let coloredLegacyWire = !hasOwnedEdges && mode == .wireframe && !solidColors.isEmpty
        for node in edgeNode.childNodes {
            let solid = solidIndex(of: node, prefix: "edges:")
            let hidden = solid.map { hiddenSolids.contains($0) } ?? (!hiddenSolids.isEmpty || coloredLegacyWire)
            let partial = solid.map(partialSolids.contains) ?? false
            if let previous, previous.mode == mode,
               (solid.map { previous.hidden.contains($0) } ?? (!previous.hidden.isEmpty ||
                    (!hasOwnedEdges && previous.mode == .wireframe && !previous.colors.isEmpty))) == hidden,
               (solid.map(previousPartial.contains) ?? false) == partial,
               mode != .wireframe || solid.map({ previous.colors[$0]?.opaque == solidColors[$0]?.opaque }) != false {
                continue
            }
            // Older projects have one combined edge buffer. Never keep that
            // buffer visible after hiding a part, since its lines include it.
            node.isHidden = hidden
            node.categoryBitMask = partial ? CADViewportCategory.partialDecorations : CADViewportCategory.decorations
            node.geometry?.firstMaterial?.diffuse.contents = mode == .wireframe ? solid.flatMap { assignedColor(for: $0) } ?? NSColor(srgbRed: 0.70, green: 0.75, blue: 0.80, alpha: 1)
                : Self.edgeInk
            node.geometry?.firstMaterial?.readsFromDepthBuffer = mode != .wireframe
        }
        for node in modelNode.childNodes {
            guard let solid = solidIndex(of: node) else { continue }
            let selected = style.tintsSelection(of: solid)
            let hovered = style.hovered == solid
            let highlight = partHighlight(selected: selected, hovered: hovered)
            let partial = partialSolids.contains(solid)
            if let previous, previous.mode == mode,
               previous.tintsSelection(of: solid) == selected,
               previous.hidden.contains(solid) == hiddenSolids.contains(solid),
               previousPartial.contains(solid) == partial, previousLayered == layered,
               previous.colors[solid] == solidColors[solid] || ((selected || hovered || previous.hovered == solid)
                    && previous.opacity(of: solid) == style.opacity(of: solid)),
               hasOwnedEdges || (previous.hidden.isEmpty == hiddenSolids.isEmpty && previous.colors.isEmpty == solidColors.isEmpty) {
                // A part hover only retints the existing material.
                if partHighlight(selected: selected, hovered: previous.hovered == solid) != highlight
                    || (highlight == nil && previous.colors[solid] != solidColors[solid]) {
                    tint(node.geometry?.firstMaterial, solid: solid, highlight: highlight)
                }
                continue
            }
            // Native analytic wire edges are preferred. Fall back to each
            // solid's triangle wireframe when edge ownership is unavailable,
            // so hidden legacy solids cannot leave ghost edges behind.
            let needsTriangleWire = hasOwnedEdges ? !ownedEdgeSolids.contains(solid)
                : !hiddenSolids.isEmpty || coloredLegacyWire || edgeNode.childNodes.isEmpty
            node.isHidden = hiddenSolids.contains(solid) || (mode == .wireframe && !needsTriangleWire)
            let exact = exactSolids.contains(solid)
            node.categoryBitMask = partial ? CADViewportCategory.partialFaces
                : exact ? CADViewportCategory.meshFaces : CADViewportCategory.faces
            node.geometry?.firstMaterial?.fillMode = mode == .wireframe ? .lines : .fill
            // Let interior parts show through the filled surfaces. Restore
            // depth writing and opaque materials when leaving this mode.
            let opacity = translucent ? CADTranslucency.alpha : Float(style.opacity(of: solid))
            if let material = node.geometry?.firstMaterial {
                Self.configureFaceMaterial(material, translucent: translucent || partial, opacity: opacity, readsDepth: partial)
            }
            Self.styleCopies(of: node, exact: exact, translucent: translucent, partial: partial, layered: layered,
                             opacity: opacity, recess: depthRecess)
            tint(node.geometry?.firstMaterial, solid: solid, highlight: highlight)
        }
        return true
    }

    /// Selected parts show the selection fill, except while their color is edited.
    private func tintsSelection(of solid: Int) -> Bool {
        selectedSolids.contains(solid) && !colorEditedSolids.contains(solid)
    }

    /// The visible, unselected part under an Option hover.
    private var hoveredPart: Int? {
        hoveredSolid.flatMap { selectedSolids.contains($0) || hiddenSolids.contains($0) || solidNodes[$0] == nil ? nil : $0 }
    }

    /// A selected or hovered part's color in place of its finish. Wireframe
    /// outlines highlighted parts only.
    private func partHighlight(selected: Bool, hovered: Bool) -> NSColor? {
        mode == .wireframe ? nil : selected ? Self.selectionColor : hovered ? Self.hoverColor : nil
    }

    private func tint(_ material: SCNMaterial?, solid: Int, highlight: NSColor?) {
        material?.diffuse.contents = highlight
            ?? assignedColor(for: solid) ?? NSColor(srgbRed: 0.70, green: 0.75, blue: 0.80, alpha: 1)
        material?.emission.contents = highlight != nil ? Self.selectionEmission : NSColor.black
    }

    private func assignedColor(for solid: Int) -> NSColor? {
        guard let color = solidColors[solid] else { return nil }
        return NSColor(srgbRed: CGFloat(color.red), green: CGFloat(color.green), blue: CGFloat(color.blue), alpha: 1)
    }

    private func solidIndex(of node: SCNNode, prefix: String = "solid:") -> Int? {
        guard let name = node.name, name.hasPrefix(prefix) else { return nil }
        return Int(name.dropFirst(prefix.count))
    }

    private func lineGeometry(_ segments: [[Double]], color: NSColor) -> SCNGeometry {
        var vertices = [SCNVector3]()
        vertices.reserveCapacity(segments.count * 2)
        for s in segments {
            vertices.append(SCNVector3(s[0], s[1], s[2]))
            vertices.append(SCNVector3(s[3], s[4], s[5]))
        }
        let element = SCNGeometryElement(indices: Array(0..<Int32(vertices.count)), primitiveType: .line)
        let geometry = SCNGeometry(sources: [SCNGeometrySource(vertices: vertices)], elements: [element])
        let material = SCNMaterial()
        material.lightingModel = .constant
        material.diffuse.contents = color
        // Only solid faces write visibility depth; guides read it.
        material.writesToDepthBuffer = false
        geometry.materials = [material]
        return geometry
    }

    private func rebuildGrid() {
        gridNode.childNodes.forEach { $0.removeFromParentNode() }
        let extent = max(rig.radius * 2.8, 1)
        let ideal = extent / 16
        let scale = pow(10, floor(log10(ideal)))
        let step = (ideal / scale < 2 ? 1.0 : ideal / scale < 5 ? 2.0 : 5.0) * scale
        let count = Int(ceil(extent / step))
        // The view's reference frame follows the model's geometric center.
        // This only positions guides; CAD vertices and part coordinates stay
        // untouched, including models imported far from CAD world zero.
        let center = rig.orbitCenter
        let centerX = center.x
        let centerY = center.y
        let z = meshBounds[2] - max(rig.radius * 0.0005, 0.0001)
        var minor = [[Double]]()
        var major = [[Double]]()
        for i in -count...count {
            let p = Double(i) * step
            let lines = [[centerX + p, centerY - extent, z, centerX + p, centerY + extent, z],
                         [centerX - extent, centerY + p, z, centerX + extent, centerY + p, z]]
            if i % 5 == 0 { major.append(contentsOf: lines) } else { minor.append(contentsOf: lines) }
        }
        gridNode.addChildNode(SCNNode(geometry: lineGeometry(minor, color: NSColor(srgbRed: 0.13, green: 0.16, blue: 0.19, alpha: 1))))
        gridNode.addChildNode(SCNNode(geometry: lineGeometry(major, color: NSColor(srgbRed: 0.18, green: 0.21, blue: 0.25, alpha: 1))))
        // Guides must not intercept solid selection or cursor zoom hit tests.
        // They draw after the faces whose depth they read.
        for node in gridNode.childNodes {
            node.categoryBitMask = CADViewportCategory.decorations
            node.renderingOrder = 1
        }
        gridNode.isHidden = !gridVisible
        if gridSpacing != step {
            gridSpacing = step
            onGridSpacingChanged?(step)
        }
    }

    private func perform(_ action: ViewportCommand.Action) {
        if pendingMesh != nil { pendingCamera = .command(action); return }
        cancelCameraTransition()
        if action != .fit { rig.roll = 0 }
        switch action {
        case .fit:
            zoomAnchor = nil
            rig.fit(bounds: meshBounds, width: bounds.width, height: bounds.height)
            // Guides follow the placed parts, such as a 3D printing plate.
            if hasModel { rebuildGrid() }
        case .isometric: rig.yaw = -.pi / 4; rig.elevation = 0.6154797087
        case .front: rig.yaw = -.pi / 2; rig.elevation = 0
        case .back: rig.yaw = .pi / 2; rig.elevation = 0
        case .left: rig.yaw = .pi; rig.elevation = 0
        case .right: rig.yaw = 0; rig.elevation = 0
        case .top: rig.yaw = -.pi / 2; rig.elevation = .pi / 2 - 0.00001
        case .bottom: rig.yaw = -.pi / 2; rig.elevation = -.pi / 2 + 0.00001
        }
        applyCamera()
    }

    func selectOrientationCubeFace(_ face: ViewportCubeFace) {
        var destination = rig
        switch face {
        case .front: destination.yaw = -.pi / 2; destination.elevation = 0
        case .back: destination.yaw = .pi / 2; destination.elevation = 0
        case .left: destination.yaw = .pi; destination.elevation = 0
        case .right: destination.yaw = 0; destination.elevation = 0
        case .top: destination.yaw = -.pi / 2; destination.elevation = .pi / 2 - 0.00001
        case .bottom: destination.yaw = -.pi / 2; destination.elevation = -.pi / 2 + 0.00001
        }
        fitOrientationCubeView(destination)
    }

    func selectOrientationCubeCorner(_ corner: ViewportCubeCorner) {
        var destination = rig
        let direction = corner.direction
        destination.yaw = atan2(direction.y, direction.x)
        destination.elevation = asin(direction.z)
        fitOrientationCubeView(destination)
    }

    private func fitOrientationCubeView(_ destination: CameraRig) {
        cancelAssemblyGrab()
        window?.makeKeyAndOrderFront(nil)
        window?.makeFirstResponder(self)
        cancelCameraTransition()
        if pendingMesh != nil {
            pendingCamera = .orientation(yaw: destination.yaw, elevation: destination.elevation)
            return
        }
        zoomAnchor = nil
        var destination = destination
        destination.roll = 0
        destination.fit(bounds: meshBounds, width: bounds.width, height: bounds.height)
        // Activation and occlusion notifications can lag the click that
        // brings a design window forward. Do not let those bits skip motion.
        guard let window, window.isVisible, !window.isMiniaturized, !isHiddenOrHasHiddenAncestor,
              !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion else {
            rig = destination
            applyCamera()
            return
        }
        let transition = CameraTransition(from: rig, to: destination)
        let token = UUID()
        cameraTransitionID = token
        beginNavigation(.transition)
        cameraTransitionTask = Task { @MainActor [weak self] in
            let started = ProcessInfo.processInfo.systemUptime
            while !Task.isCancelled {
                let progress = min((ProcessInfo.processInfo.systemUptime - started) / 0.32, 1)
                // The rig, picker and cube all follow the same pose, rather
                // than diverging from a SceneKit-only presentation animation.
                guard self?.advanceCameraTransition(transition, token: token, progress: progress) == true else { return }
                do { try await Task.sleep(for: .milliseconds(16)) }
                catch { return }
            }
        }
        requestRedraw()
    }

    private func advanceCameraTransition(_ transition: CameraTransition, token: UUID, progress: Double) -> Bool {
        guard cameraTransitionID == token else { return false }
        rig = transition.rig(at: progress)
        applyCamera()
        // An orientation observer may have started another transition.
        guard cameraTransitionID == token else { return false }
        if progress >= 1 {
            cameraTransitionID = nil
            cameraTransitionTask = nil
            endNavigation(.transition)
            return false
        }
        return true
    }

    private func cancelCameraTransition() {
        if case .orientation = pendingCamera { pendingCamera = nil }
        cameraTransitionID = nil
        cameraTransitionTask?.cancel()
        cameraTransitionTask = nil
        endNavigation(.transition)
    }

    // MARK: Navigation and exact faces

    /// Direct navigation of a heavy design draws display meshes until it ends.
    private func beginNavigation(_ source: ViewportNavigationPolicy.Source) {
        navigationPolicy.begin(source)
    }

    /// Ending navigation publishes the state again when the last frame asked
    /// for display meshes, so its exact faces are drawn.
    private func endNavigation(_ source: ViewportNavigationPolicy.Source) {
        if navigationPolicy.end(source), publishedNavigationMeshes { requestRedraw(changesContent: false) }
    }

    /// Wheel scrolling reports no end: one deferred publish follows its last event.
    private func settleWheelNavigation() {
        beginNavigation(.wheel)
        wheelSettle?.cancel()
        wheelSettle = Task { @MainActor [weak self] in
            try? await Task.sleep(for: ViewportNavigationPolicy.wheelSettle)
            guard !Task.isCancelled, let self else { return }
            self.wheelSettle = nil
            self.endNavigation(.wheel)
        }
    }

    /// Trackpad scrolling and magnification report their phases.
    private func trackGesturePhase(_ event: NSEvent, source: ViewportNavigationPolicy.Source) {
        let phase = event.phase, momentum = event.momentumPhase
        if phase.isEmpty && momentum.isEmpty {
            settleWheelNavigation()
        } else if phase.contains(.ended) || phase.contains(.cancelled) || momentum.contains(.ended)
                    || momentum.contains(.cancelled) {
            endNavigation(source)
        } else {
            beginNavigation(source)
        }
    }

    /// Used only by an independent offscreen tool view. The live viewport's
    /// camera and project display preferences are never changed by rendering.
    func configureAgentView(named name: String, camera: CADAgentCamera = CADAgentCamera()) throws {
        cancelAssemblyGrab()
        cancelCameraTransition()
        if let pendingMesh {
            // Preserve callers that configure an independent view immediately
            // after supplying a large preview. Resolve the final pose only once
            // validated bounds and current rigid placements have been installed.
            _ = try camera.resolved(view: name, bounds: pendingMesh.bounds, width: Double(bounds.width),
                                    height: Double(bounds.height), orthographic: rig.usesOrthographicProjection)
            pendingCamera = .agent(name: name, camera: camera)
            return
        }
        var fittingBounds = meshBounds
        if !hiddenSolids.isEmpty {
            let visible = solidBounds.compactMap { solid, bounds -> [Double]? in
                guard !hiddenSolids.contains(solid) else { return nil }
                return ViewportRigidTransform.bounds(bounds, matrix: solidMatrices[solid] ?? matrix_identity_double4x4)
            }
            if !visible.isEmpty {
                fittingBounds = (0..<3).map { axis in visible.map { $0[axis] }.min()! }
                    + (0..<3).map { axis in visible.map { $0[axis + 3] }.max()! }
            }
        }
        let pose = try camera.resolved(view: name, bounds: fittingBounds, width: Double(bounds.width),
                                       height: Double(bounds.height), orthographic: rig.usesOrthographicProjection)
        creaseProjection = nil
        cameraProjection = nil
        rig = pose.rig
        needsInitialFit = false
        clearHover()
        SCNTransaction.begin()
        SCNTransaction.animationDuration = 0
        SCNTransaction.disableActions = true
        cameraNode.simdTransform = simd_float4x4(columns: (
            SIMD4(SIMD3<Float>(pose.right), 0), SIMD4(SIMD3<Float>(pose.up), 0),
            SIMD4(SIMD3<Float>(pose.backward), 0), SIMD4(SIMD3<Float>(pose.position), 1)))
        cameraNode.camera?.usesOrthographicProjection = rig.usesOrthographicProjection
        cameraNode.camera?.orthographicScale = pose.orthographicScale
        sceneSource.synchronizeCameras()
        SCNTransaction.commit()
        notifyCameraOrientation()
        requestRedraw()
    }

    private func applyCamera() {
        creaseProjection = nil
        cameraProjection = nil
        cancelAssemblyGrab()
        clearHover()
        let right = SIMD3<Float>(rig.right)
        let up = SIMD3<Float>(rig.up)
        let backward = SIMD3<Float>(rig.backward)
        let position = SIMD3<Float>(rig.position)
        // Commit the camera atomically without implicit animation. This
        // keeps pointer motion immediate without flushing unrelated changes.
        SCNTransaction.begin()
        SCNTransaction.animationDuration = 0
        SCNTransaction.disableActions = true
        cameraNode.simdTransform = simd_float4x4(columns: (
            SIMD4(right, 0), SIMD4(up, 0), SIMD4(backward, 0), SIMD4(position, 1)))
        if cameraNode.camera?.usesOrthographicProjection != rig.usesOrthographicProjection {
            cameraNode.camera?.usesOrthographicProjection = rig.usesOrthographicProjection
        }
        if cameraNode.camera?.orthographicScale != rig.orthographicScale {
            cameraNode.camera?.orthographicScale = rig.orthographicScale
        }
        sceneSource?.synchronizeCameras()
        SCNTransaction.commit()
        notifyCameraOrientation()
        requestRedraw()
    }

    override func layout() {
        super.layout()
        let sizeChanged = projectionSize != bounds.size
        if sizeChanged {
            cancelAssemblyGrab()
            cancelCameraTransition()
            creaseProjection = nil
            cameraProjection = nil
            projectionSize = bounds.size
            clearHover()
            updateStrokeViewportHeight()
        }
        if needsInitialFit, bounds.width >= 10, bounds.height >= 10 {
            cancelCameraTransition()
            needsInitialFit = false
            rig.fit(bounds: meshBounds, width: bounds.width, height: bounds.height)
            applyCamera()
        }
        if sizeChanged { requestRedraw() }
    }

    override func viewDidChangeBackingProperties() {
        super.viewDidChangeBackingProperties()
        layer?.contentsScale = window?.backingScaleFactor ?? 1
        requestRedraw()
    }

    /// Publishes the view's state to the render thread once per main-queue
    /// turn, however many changes that turn made. The render thread draws
    /// exactly the frames published; nothing renders while nothing changes.
    /// Redraws for the end of navigation, visibility, activation and wake
    /// change no content.
    private func requestRedraw(changesContent: Bool = true) {
        if changesContent { presentationRevision &+= 1 }
        guard !framePublicationScheduled else { return }
        framePublicationScheduled = true
        DispatchQueue.main.async { [weak self] in self?.publishFrame() }
    }

    private func publishFrame() {
        framePublicationScheduled = false
        // Preparation completion requests the held frame.
        hasHeldFrame = holdsFramesForReplacement && isPreparingResources
        guard !hasHeldFrame else { return }
        holdsFramesForReplacement = false
        // Changes made while the window cannot draw are published when it is
        // revealed or deminiaturized.
        guard canDrawViewport, let loop = renderLoop ?? startRenderLoop() else { return }
        let size = convertToBacking(bounds).size
        let width = Int(size.width.rounded()), height = Int(size.height.rounded())
        guard width > 0, height > 0 else { return }
        // Pass cameras follow the design camera however it was changed.
        sceneSource.synchronizeCameras()
        // Commit this turn's implicit scene changes before the render thread
        // reads the scene, so the frame shows all of them together.
        SCNTransaction.flush()
        publishedGeneration &+= 1
        let interval = 1 / Double(max(window?.screen?.maximumFramesPerSecond ?? 60, 1))
        navigationPolicy.setContext(resources: fieldResources.map(ObjectIdentifier.init), pixels: width * height)
        var frame = makeFrame(width: width, height: height)
        frame.navigating = navigationPolicy.isNavigating
        frame.exactFitsBudget = navigationPolicy.exactFits(pixels: width * height, interval: interval)
        frame.presentation = presentationRevision
        publishedNavigationMeshes = frame.field != nil && frame.navigating && !frame.exactFitsBudget
        publishedCameraTransforms.append((publishedGeneration, cameraNode.simdWorldTransform, !modelNode.isHidden,
                                          width * height))
        if publishedCameraTransforms.count > 64 { publishedCameraTransforms.removeFirst() }
        let traced = publishedGeneration
        ViewportFrameTrace.shared.update(traced) { $0.published = ViewportFrameTrace.now }
        loop.submit(.init(frame: frame, source: sceneSource, generation: publishedGeneration))
    }

    private func startRenderLoop() -> ViewportRenderLoop? {
        guard renderLoop == nil, let layer = layer as? CAMetalLayer else { return renderLoop }
        renderLoop = ViewportRenderLoop(layer: layer, renderer: renderer) { [weak self] generation, seconds, outcome in
            MainActor.assumeIsolated { self?.frameCompleted(generation, gpuSeconds: seconds, outcome: outcome) }
        }
        return renderLoop
    }

    /// A presented frame's GPU completion. Display meshes standing in for
    /// exact layers in progress leave the frame pending until its exact
    /// composite completes.
    private func frameCompleted(_ generation: UInt64, gpuSeconds: Double, outcome: ViewportRenderLoop.Outcome) {
        renderedFrameCount += 1
        if let published = publishedCameraTransforms.last(where: { $0.generation == generation }) {
            renderedCameraTransform = published.transform
            renderedShowsModel = published.showsModel
            renderedExactFaces = outcome.exact
            if published.showsModel, fieldResources != nil {
                navigationPolicy.record(exact: outcome.exact, gpuSeconds: outcome.geometrySeconds ?? gpuSeconds,
                                        pixels: published.pixels, geometry: outcome.geometrySeconds != nil)
            }
        }
        if outcome.final {
            renderedGeneration = max(renderedGeneration, generation)
            publishedCameraTransforms.removeAll { $0.generation < generation }
        }
        onFrameRendered?()
    }

    /// Exact work the render thread has encoded (diagnostics and tests).
    var exactStatistics: CADViewportPasses.Statistics? { renderLoop?.statistics }

    private var canDrawViewport: Bool {
        guard let window, window.isVisible, !window.isMiniaturized, !isHiddenOrHasHiddenAncestor else { return false }
        // Direct input and window captures can arrive while AppKit's occlusion
        // state is stale, so occlusion alone never suppresses a frame.
        return true
    }

    private func updateStrokeViewportHeight() {
        for node in edgeNode.childNodes {
            if let geometry = node.geometry { CADStrokeGeometry.setViewportHeight(bounds.height, on: geometry) }
        }
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let tracking { removeTrackingArea(tracking) }
        let area = NSTrackingArea(rect: .zero, options: [.activeInKeyWindow, .inVisibleRect, .cursorUpdate, .mouseMoved, .mouseEnteredAndExited], owner: self, userInfo: nil)
        tracking = area
        addTrackingArea(area)
    }

    override func cursorUpdate(with event: NSEvent) {
        trackPointer(with: event)
        updatePointerCursor()
    }
    override func flagsChanged(with event: NSEvent) {
        super.flagsChanged(with: event)
        updateModifiers(with: event)
    }
    override func resignFirstResponder() -> Bool {
        let resigned = super.resignFirstResponder()
        if resigned { cancelAssemblyGrab(); clearHover() }
        return resigned
    }
    override func viewWillMove(toWindow newWindow: NSWindow?) {
        if let modifierMonitor { NSEvent.removeMonitor(modifierMonitor) }
        modifierMonitor = nil
        clearPointerFeedback()
        cancelAssemblyGrab()
        NotificationCenter.default.removeObserver(self, name: NSWindow.didResignKeyNotification, object: window)
        NotificationCenter.default.removeObserver(self, name: NSWindow.didBecomeKeyNotification, object: window)
        NotificationCenter.default.removeObserver(self, name: NSWindow.didChangeOcclusionStateNotification, object: window)
        NotificationCenter.default.removeObserver(self, name: NSWindow.didDeminiaturizeNotification, object: window)
        NotificationCenter.default.removeObserver(self, name: NSApplication.didBecomeActiveNotification, object: NSApp)
        NotificationCenter.default.removeObserver(self, name: NSApplication.didChangeScreenParametersNotification, object: NSApp)
        NSWorkspace.shared.notificationCenter.removeObserver(self, name: NSWorkspace.didWakeNotification, object: nil)
        NSWorkspace.shared.notificationCenter.removeObserver(self, name: NSWorkspace.screensDidWakeNotification, object: nil)
        windowVisibilityObservation = nil
        clearHover()
        resetNavigationGesture()
        cancelCameraTransition()
        if newWindow == nil {
            // Drop unstarted frames, exact work and the stored exact layers.
            renderLoop?.releaseResources()
            if pendingMesh != nil {
                // Retain the requested input for reattachment, but discard work
                // and completions owned by the detached rendering surface.
                resourcePreparationID = UUID()
                meshPreparationTask?.cancel()
                meshPreparationTask = nil
            }
        }
        super.viewWillMove(toWindow: newWindow)
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        if let window {
            layer?.contentsScale = window.backingScaleFactor
            if let pendingMesh, meshPreparationTask == nil { prepareMesh(pendingMesh) }
            window.acceptsMouseMovedEvents = true
            // Modifier events go to the first responder, which may be the
            // composer even while the pointer is over this viewport.
            modifierMonitor = NSEvent.addLocalMonitorForEvents(matching: .flagsChanged) { [weak self] event in
                MainActor.assumeIsolated { self?.updateModifiers(with: event) }
                return event
            }
            NotificationCenter.default.addObserver(self, selector: #selector(windowResignedKey),
                                                   name: NSWindow.didResignKeyNotification, object: window)
            NotificationCenter.default.addObserver(self, selector: #selector(windowBecameKey),
                                                   name: NSWindow.didBecomeKeyNotification, object: window)
            NotificationCenter.default.addObserver(self, selector: #selector(windowVisibilityChanged),
                                                   name: NSWindow.didChangeOcclusionStateNotification, object: window)
            // Ordering a window in or out changes this synchronously, while
            // occlusion notifications arrive later through the event loop.
            windowVisibilityObservation = window.observe(\.isVisible) { [weak self] window, _ in
                MainActor.assumeIsolated {
                    if window.isVisible { self?.requestRedraw(changesContent: false) }
                }
            }
            NotificationCenter.default.addObserver(self, selector: #selector(windowDeminiaturized),
                                                   name: NSWindow.didDeminiaturizeNotification, object: window)
            NotificationCenter.default.addObserver(self, selector: #selector(viewportEnvironmentWoke),
                                                   name: NSApplication.didBecomeActiveNotification, object: NSApp)
            NotificationCenter.default.addObserver(self, selector: #selector(viewportEnvironmentWoke),
                                                   name: NSApplication.didChangeScreenParametersNotification, object: NSApp)
            NSWorkspace.shared.notificationCenter.addObserver(self, selector: #selector(viewportEnvironmentWoke),
                                                              name: NSWorkspace.didWakeNotification, object: nil)
            NSWorkspace.shared.notificationCenter.addObserver(self, selector: #selector(viewportEnvironmentWoke),
                                                              name: NSWorkspace.screensDidWakeNotification, object: nil)
            if window.isKeyWindow { onActivated?(self) }
            requestRedraw()
        } else {
            renderLoop?.cancelPending()
        }
    }

    @objc private func windowResignedKey() {
        clearPointerFeedback()
        cancelAssemblyGrab()
        cancelCameraTransition()
        clearHover()
        resetNavigationGesture()
    }
    @objc private func windowBecameKey() {
        onActivated?(self)
        requestRedraw(changesContent: false)
    }
    @objc private func windowDeminiaturized() { requestRedraw(changesContent: false) }

    @objc private func windowVisibilityChanged() {
        if window?.occlusionState.contains(.visible) == true {
            requestRedraw(changesContent: false)
        } else {
            cancelAssemblyGrab()
            cancelCameraTransition()
        }
    }

    /// Display and color changes, activation and wake redraw the current
    /// state once; idle views otherwise draw nothing.
    @objc private func viewportEnvironmentWoke() {
        cancelAssemblyGrab()
        guard window != nil else { return }
        requestRedraw(changesContent: false)
    }

    override func mouseEntered(with event: NSEvent) { updateHover(with: event) }
    override func mouseMoved(with event: NSEvent) { updateHover(with: event) }
    override func mouseExited(with event: NSEvent) { clearPointerFeedback() }

    private func ownsPointer(_ point: NSPoint) -> Bool {
        guard point.x.isFinite, point.y.isFinite, bounds.contains(point) else { return false }
        guard let window else { return true }
        guard let content = window.contentView,
              let hit = content.hitTest(convert(point, to: content.superview)) else { return false }
        return (hit === self || hit.isDescendant(of: self)) && window.receivesPointer(at: convert(point, to: nil))
    }

    private func trackPointer(with event: NSEvent) {
        let point = convert(event.locationInWindow, from: nil)
        pointerPoint = ownsPointer(point) ? point : nil
        pointerModifiers = event.modifierFlags.intersection([.shift, .option, .command])
    }

    private func updateModifiers(with event: NSEvent) {
        if let window {
            guard window.isKeyWindow, NSApp.isActive, event.window == nil || event.window === window else { return }
            // A key event's location can be stale. Query the pointer and hit
            // target so overlays and the composer retain their own cursors.
            let point = convert(window.mouseLocationOutsideOfEventStream, from: nil)
            let owned = ownsPointer(point) ? point : nil
            let modifiers = event.modifierFlags.intersection([.shift, .option, .command])
            guard modifiers != pointerModifiers || owned != pointerPoint else { return }
            pointerModifiers = modifiers
            pointerPoint = owned
        } else {
            let modifiers = event.modifierFlags.intersection([.shift, .option, .command])
            guard modifiers != pointerModifiers else { return }
            pointerModifiers = modifiers
        }
        refreshPointerFeedback()
    }

    private func updatePointerCursor() {
        if rightGesture?.isDragging == true || otherDragPoint != nil {
            NSCursor.closedHand.set()
        } else if pointerPoint != nil && assemblyGrabbingEnabled && commandPressed {
            NSCursor.closedHand.set()
            commandCursorSet = true
        } else {
            if pointerPoint != nil || (commandCursorSet && NSCursor.current === NSCursor.closedHand) {
                NSCursor.arrow.set()
            }
            commandCursorSet = false
        }
    }

    private func clearPointerFeedback() {
        pointerPoint = nil
        pointerModifiers = []
        if (commandCursorSet || rightGesture?.isDragging == true || otherDragPoint != nil), NSCursor.current === NSCursor.closedHand {
            NSCursor.arrow.set()
        }
        commandCursorSet = false
        clearHover()
    }

    private func refreshPointerFeedback() {
        updatePointerCursor()
        guard let point = pointerPoint, !(assemblyGrabbingEnabled && commandPressed),
              !commandGrabGesture, !isAnimatingCamera, rightGesture == nil,
              NSEvent.pressedMouseButtons == 0 else {
            clearHover()
            return
        }
        if pointerModifiers.contains(.option) {
            setHover(solid: part(at: point))
        } else {
            setHover(feature: pickFeature(at: point, precisePoint: pointerModifiers.contains(.shift)))
        }
    }

    private func updateHover(with event: NSEvent) {
        trackPointer(with: event)
        refreshPointerFeedback()
    }

    private func clearHover() { setHover() }

    /// Hover previews either what a click would add or remove, or, with
    /// Option, the whole part an Option-click would toggle.
    private func setHover(feature: CADViewportPick? = nil, solid: Int? = nil) {
        guard hoveredFeature != feature || hoveredSolid != solid else { return }
        let solidChanged = hoveredSolid != solid
        hoveredFeature = feature
        hoveredSolid = solid
        // A part's hover tint changes its existing material, like selection.
        let styleChanged = solidChanged && applyStyle()
        if updateFeatureHighlights() || solidChanged || styleChanged { requestRedraw() }
    }

    /// The visible part an Option-click at `point` toggles.
    private func part(at point: NSPoint) -> Int? {
        guard bounds.contains(point), let hit = visibleHit(at: point) else { return nil }
        return solidIndex(of: hit.node)
    }

    override func mouseDown(with event: NSEvent) {
        trackPointer(with: event)
        cancelAssemblyGrab()
        cancelCameraTransition()
        window?.makeFirstResponder(self)
        let point = convert(event.locationInWindow, from: nil)
        if assemblyGrabbingEnabled, event.modifierFlags.contains(.command) {
            commandGrabGesture = true
            resetNavigationGesture()
            clearHover()
            updatePointerCursor()
            guard bounds.contains(point), let hit = visibleHit(at: point),
                  let solid = solidIndex(of: hit.node), let projection = assemblyGrabProjection() else { return }
            let original = (solidMatrices[solid].map(simd_inverse) ?? matrix_identity_double4x4)
                * SIMD4(Double(hit.worldCoordinates.x), Double(hit.worldCoordinates.y), Double(hit.worldCoordinates.z), 1)
            guard onAssemblyGrabBegan?(solid, [original.x, original.y, original.z], projection) == true else { return }
            assemblyGrab = AssemblyGrabGesture(solid: solid, start: point)
            return
        }
        if event.modifierFlags.contains(.option) {
            let solid = part(at: point)
            setHover(solid: solid)
            if event.clickCount >= 2 {
                if solid == nil { deselectAll() }
                return
            }
            if let solid { select(selectedSolids.symmetricDifference([solid])) }
            return
        }
        let pick = pickFeature(at: point, precisePoint: event.modifierFlags.contains(.shift))
        if event.clickCount >= 2 {
            clearHover()
            if pick == nil { deselectAll() }
            return
        }
        switch pick {
        case .marker(let index):
            var points = selectedPoints
            points.remove(at: index)
            selectPoints(points)
        case .edge(let edge):
            if let index = selectedEdges.firstIndex(of: edge) {
                var edges = selectedEdges
                edges.remove(at: index)
                selectEdges(edges)
            } else { selectEdges(selectedEdges + [edge]) }
        case .patch(let patch):
            var patches = selectedPatches
            if let index = patches.firstIndex(of: patch) { patches.remove(at: index) }
            else { patches.append(patch) }
            selectPatches(patches)
        case .point(let point):
            if !selectedPoints.contains(point) { selectPoints(selectedPoints + [point]) }
        case nil: break
        }
        clearHover()
    }
    override func mouseUp(with event: NSEvent) {
        trackPointer(with: event)
        if commandGrabGesture {
            deliverAssemblyGrab(at: convert(event.locationInWindow, from: nil))
            let accepted = assemblyGrab != nil
            assemblyGrab = nil
            commandGrabGesture = false
            if accepted { onAssemblyGrabEnded?() }
        }
        updatePointerCursor()
    }
    override func mouseDragged(with event: NSEvent) {
        trackPointer(with: event)
        updatePointerCursor()
        clearHover()
        if commandGrabGesture { deliverAssemblyGrab(at: convert(event.locationInWindow, from: nil)) }
    }
    override func rightMouseDown(with event: NSEvent) {
        guard !commandGrabGesture else { return }
        cancelCameraTransition()
        window?.makeFirstResponder(self)
        clearHover()
        let point = convert(event.locationInWindow, from: nil)
        rightGesture = RightMouseGesture(start: point, previous: point)
    }
    override func rightMouseUp(with event: NSEvent) {
        guard let gesture = rightGesture else { return }
        trackPointer(with: event)
        resetNavigationGesture()
        if !gesture.isDragging {
            showContextMenu(event)
        }
    }
    override func rightMouseDragged(with event: NSEvent) {
        guard var gesture = rightGesture else { return }
        let point = convert(event.locationInWindow, from: nil)
        guard point.x.isFinite, point.y.isFinite else { return }
        if !gesture.isDragging {
            guard hypot(point.x - gesture.start.x, point.y - gesture.start.y) >= 3 else { return }
            gesture.isDragging = true
            beginNavigation(.drag)
            NSCursor.closedHand.set()
        }
        // Some mouse/remote input paths report zero NSEvent deltas even as
        // their locations move. Track actual cursor travel in view points.
        // AppKit view Y points up; CameraRig's existing mouse Y points down.
        let dx = Double(point.x - gesture.previous.x)
        let dy = Double(gesture.previous.y - point.y)
        gesture.previous = point
        rightGesture = gesture
        guard dx != 0 || dy != 0 else { return }
        if event.modifierFlags.contains(.shift) {
            rig.pan(dx: dx, dy: dy, height: bounds.height)
        } else {
            rig.orbitAroundCenter(dx: dx, dy: dy)
        }
        applyCamera()
    }
    override func otherMouseDown(with event: NSEvent) {
        guard !commandGrabGesture else { return }
        cancelCameraTransition()
        window?.makeFirstResponder(self)
        clearHover()
        otherDragPoint = convert(event.locationInWindow, from: nil)
        beginNavigation(.pan)
        NSCursor.closedHand.set()
    }
    override func otherMouseUp(with event: NSEvent) {
        guard !commandGrabGesture else { return }
        trackPointer(with: event)
        otherDragPoint = nil
        endNavigation(.pan)
        updatePointerCursor()
    }
    override func otherMouseDragged(with event: NSEvent) {
        guard let previous = otherDragPoint else { return }
        let point = convert(event.locationInWindow, from: nil)
        guard point.x.isFinite, point.y.isFinite else { return }
        otherDragPoint = point
        let dx = Double(point.x - previous.x)
        let dy = Double(previous.y - point.y)
        guard dx != 0 || dy != 0 else { return }
        rig.pan(dx: dx, dy: dy, height: bounds.height)
        applyCamera()
    }

    private func deliverAssemblyGrab(at point: NSPoint) {
        guard var grab = assemblyGrab, point.x.isFinite, point.y.isFinite,
              grab.lastDelivered != point,
              grab.lastDelivered != nil || hypot(point.x - grab.start.x, point.y - grab.start.y) >= 3 else { return }
        grab.lastDelivered = point
        assemblyGrab = grab
        onAssemblyGrabMoved?([Double(point.x), Double(point.y)])
    }

    private func cancelAssemblyGrab() {
        let accepted = assemblyGrab != nil
        assemblyGrab = nil
        commandGrabGesture = false
        if accepted { onAssemblyGrabCancelled?() }
        if accepted { updatePointerCursor() }
    }

    /// Freeze actual camera XY/w projection once for a grab. Camera-local
    /// axes preserve custom roll as well as the ordinary orbit camera basis.
    private func assemblyGrabProjection(viewportSize: CGSize? = nil) -> AssemblyGrabProjection? {
        let node = pointOfView ?? cameraNode
        let size = viewportSize ?? bounds.size
        guard let camera = node.camera, size.width > 0, size.height > 0 else { return nil }
        let transform = node.simdWorldTransform
        let right = SIMD3<Double>(SIMD3(transform.columns.0.x, transform.columns.0.y, transform.columns.0.z))
        let up = SIMD3<Double>(SIMD3(transform.columns.1.x, transform.columns.1.y, transform.columns.1.z))
        let backward = SIMD3<Double>(SIMD3(transform.columns.2.x, transform.columns.2.y, transform.columns.2.z))
        let position = SIMD3<Double>(SIMD3(transform.columns.3.x, transform.columns.3.y, transform.columns.3.z))
        let vertical = camera.usesOrthographicProjection ? camera.orthographicScale
            : tan(Double(camera.fieldOfView) * .pi / 360)
        let horizontal = vertical * Double(size.width / size.height)
        guard vertical.isFinite, horizontal.isFinite, vertical > 0, horizontal > 0 else { return nil }
        let x = right / horizontal, y = up / vertical
        let w = camera.usesOrthographicProjection ? SIMD3<Double>.zero : -backward
        let offset = camera.usesOrthographicProjection ? 1 : simd_dot(position, backward)
        let matrix = [x.x, x.y, x.z, -simd_dot(x, position),
                      y.x, y.y, y.z, -simd_dot(y, position),
                      0, 0, 0, 0, w.x, w.y, w.z, offset]
        guard matrix.allSatisfy(\.isFinite) else { return nil }
        return AssemblyGrabProjection(worldToClip: matrix, viewportSize: [Double(size.width), Double(size.height)])
    }

    private func resetNavigationGesture() {
        rightGesture = nil
        otherDragPoint = nil
        endNavigation(.drag)
        endNavigation(.pan)
        updatePointerCursor()
    }

    private func select(_ solids: Set<Int>) {
        guard solids != selectedSolids else { return }
        selectedSolids = solids
        if applyStyle(), isPreparingResources { prepareModelResources() }
        onSelectionChanged?(solids)
        requestRedraw()
    }

    private func selectPoints(_ points: [CADSurfacePoint]) {
        guard points != selectedPoints else { return }
        selectedPoints = points
        updateFeatureHighlights()
        onPointSelectionChanged?(points)
        requestRedraw()
    }

    private func selectEdges(_ edges: [CADCreaseEdge]) {
        guard selectedEdges != edges else { return }
        selectedEdges = edges
        updateFeatureHighlights()
        onEdgeSelectionChanged?(edges)
        requestRedraw()
    }

    private func selectPatches(_ patches: [CADSurfacePatch]) {
        guard selectedPatches != patches else { return }
        selectedPatches = patches
        updateFeatureHighlights()
        onPatchSelectionChanged?(patches)
        requestRedraw()
    }

    private func deselectAll() {
        clearHover()
        select([])
        selectPoints([])
        selectEdges([])
        selectPatches([])
        onDeselectAll?()
    }

    private func showContextMenu(_ event: NSEvent) {
        guard let menu = menu(for: event) else { return }
        menu.popUp(positioning: nil, at: convert(event.locationInWindow, from: nil), in: self)
    }

    override func menu(for event: NSEvent) -> NSMenu? {
        // Opening a context menu preserves the current selection.
        let menu = NSMenu(title: "Viewport")
        let fit = menu.addItem(withTitle: "Fit Design", action: #selector(menuFit), keyEquivalent: "")
        fit.target = self
        let reset = menu.addItem(withTitle: "Reset Isometric View", action: #selector(menuReset), keyEquivalent: "")
        reset.target = self
        menu.addItem(.separator())
        let views = NSMenu(title: "Standard Views")
        for (title, tag) in [("Front", 1), ("Back", 4), ("Left", 5), ("Right", 3), ("Top", 2), ("Bottom", 6)] {
            let item = views.addItem(withTitle: title, action: #selector(menuView(_:)), keyEquivalent: "")
            item.target = self
            item.tag = tag
        }
        let viewsItem = menu.addItem(withTitle: "Standard Views", action: nil, keyEquivalent: "")
        viewsItem.submenu = views
        menu.addItem(.separator())
        let hide = menu.addItem(withTitle: "Hide Selected Parts", action: #selector(menuHideSelected), keyEquivalent: "")
        hide.target = self
        let selectedOwners = selectedSolids.union(selectedPoints.map(\.solidIndex)).union(selectedEdges.map(\.solidIndex))
            .union(selectedPatches.map(\.solidIndex))
        hide.isEnabled = !selectedOwners.subtracting(hiddenSolids).isEmpty
        if !userHiddenSolids.isEmpty {
            let showAll = menu.addItem(withTitle: "Show All Parts", action: #selector(menuShowAll), keyEquivalent: "")
            showAll.target = self
        }
        menu.addItem(.separator())
        let deselect = menu.addItem(withTitle: "Deselect All", action: #selector(menuDeselect), keyEquivalent: "")
        deselect.target = self
        deselect.isEnabled = !selectedSolids.isEmpty || !selectedPoints.isEmpty || !selectedEdges.isEmpty || !selectedPatches.isEmpty
        menu.autoenablesItems = false
        return menu
    }

    @objc private func menuFit() { perform(.fit) }
    @objc private func menuReset() { perform(.isometric); perform(.fit) }
    @objc private func menuDeselect() { deselectAll() }
    @objc private func menuHideSelected() { onHideSelected?() }
    @objc private func menuShowAll() { onShowAll?() }
    @objc private func menuView(_ sender: NSMenuItem) {
        switch sender.tag {
        case 1: perform(.front)
        case 2: perform(.top)
        case 3: perform(.right)
        case 4: perform(.back)
        case 5: perform(.left)
        case 6: perform(.bottom)
        default: break
        }
    }

    private func anchor(at point: NSPoint) -> SIMD3<Double> {
        if let p = visibleHit(at: point)?.worldCoordinates { return SIMD3(Double(p.x), Double(p.y), Double(p.z)) }
        return rig.planeAnchor(x: point.x, y: point.y, width: bounds.width, height: bounds.height)
    }

    /// The visible surface point under a view point: the display mesh's ray
    /// hit in its part's built coordinates, with the outward unit normal.
    func surfacePoint(at point: NSPoint) -> CADSurfacePoint? {
        guard hasModel, let hit = visibleHit(at: point), let solid = solidIndex(of: hit.node) else { return nil }
        // Part nodes carry only their rigid placement, so local hit
        // coordinates are the part's built coordinates.
        let local = hit.localCoordinates, normal = hit.localNormal
        let direction = SIMD3(Double(normal.x), Double(normal.y), Double(normal.z))
        let length = simd_length(direction)
        guard length.isFinite, length > 1e-9 else { return nil }
        let unit = direction / length
        let picked = CADSurfacePoint(solidIndex: solid, point: [Double(local.x), Double(local.y), Double(local.z)],
                                     normal: [unit.x, unit.y, unit.z])
        return picked.isValid ? picked : nil
    }

    /// Point markers can be removed in either mode. Shift takes the exact
    /// clicked position on the visible surface, even next to a crease.
    func pickFeature(at point: NSPoint, precisePoint: Bool = false) -> CADViewportPick? {
        guard hasModel, !isPreparingResources, bounds.contains(point) else { return nil }
        let cursor = SIMD2(Double(point.x), Double(point.y))
        if let index = ViewportPointPicking.marker(at: cursor, in: selectedPoints, screen: screenPosition(of:)) {
            return .marker(index)
        }
        if precisePoint { return surfacePoint(at: point).map(CADViewportPick.point) }
        if !creaseEdges.isEmpty, mode.showsEdges || !selectedEdges.isEmpty, let projection = pickingProjection() {
            if creaseProjection == nil {
                creaseProjection = CADCreaseProjection(edges: creaseEdges, projection: projection,
                                                      placements: solidMatrices, hidden: hiddenSolids)
            }
            if let edge = creaseProjection?.pick(at: cursor, radius: 6, isVisible: { edge, screen, depth in
                // The selection overlay remains visible in every display mode.
                if self.selectedEdges.contains(edge) { return true }
                if !self.mode.showsEdges { return false }
                // Wireframe strokes draw through solids. In shaded views the
                // front surface at the closest point on the line occludes it.
                guard self.mode != .wireframe,
                      let hit = self.visibleHit(at: NSPoint(x: screen.x, y: screen.y)) else { return true }
                let p = hit.worldCoordinates
                let surfaceDepth = simd_dot(projection.position - SIMD3(Double(p.x), Double(p.y), Double(p.z)),
                                            projection.backward)
                return depth <= surfaceDepth + max(1e-6, depth * 2e-6)
            }) { return .edge(edge) }
        }
        guard mode != .wireframe, let hit = visibleHit(at: point), let solid = solidIndex(of: hit.node),
              let patch = surfacePatches?.patch(solid: solid, faceIndex: hit.faceIndex) else { return nil }
        return .patch(patch)
    }

    /// A point's marker position in view coordinates at its part's current
    /// placement; nil on a hidden part or behind the eye.
    func screenPosition(of point: CADSurfacePoint) -> SIMD2<Double>? {
        guard !hiddenSolids.contains(point.solidIndex), point.point.count == 3 else { return nil }
        let local = SIMD4(point.point[0], point.point[1], point.point[2], 1)
        let world = solidMatrices[point.solidIndex].map { $0 * local } ?? local
        let projected = projectPoint(SCNVector3(world.x, world.y, world.z))
        guard projected.z > 0, projected.x.isFinite, projected.y.isFinite else { return nil }
        return SIMD2(Double(projected.x), Double(projected.y))
    }

    private func visibleHit(at point: NSPoint) -> SCNHitTestResult? {
        guard !isPreparingResources else { return nil }
        // Wireframe solids can be visually hidden while their crease edges
        // remain visible. Query those surfaces too, then explicitly discard
        // user-hidden parts before either selecting or anchoring a zoom.
        let search = hiddenSolids.isEmpty ? SCNHitTestSearchMode.closest : .all
        // The deprecated sortResults option overrides nearest-hit ordering,
        // even with searchMode.closest, and can return a farther solid first.
        return hitTest(point, options: [.categoryBitMask: CADViewportCategory.pickable, .ignoreHiddenNodes: false,
                                 .searchMode: search.rawValue])
            .first { hit in
                guard let solid = solidIndex(of: hit.node) else { return false }
                return !hiddenSolids.contains(solid)
            }
    }

    /// Scene hits along the design camera's ray through a point in view
    /// coordinates, ordered from the eye like the rendered frame's depth.
    func hitTest(_ point: NSPoint, options: [SCNHitTestOption: Any] = [:]) -> [SCNHitTestResult] {
        guard let ray = cameraRay(at: point) else { return [] }
        var native = [String: Any]()
        for (key, value) in options { native[key.rawValue] = value }
        return scene.rootNode.hitTestWithSegment(from: SCNVector3(ray.from), to: SCNVector3(ray.to), options: native)
    }

    /// Projects a world point to view coordinates with a bottom-left origin,
    /// using the design camera. Z is the point's distance in front of the eye.
    func projectPoint(_ point: SCNVector3) -> SCNVector3 {
        guard let projection = pickingProjection() else { return SCNVector3Zero }
        let projected = projection.project(SIMD3(Double(point.x), Double(point.y), Double(point.z)))
        return SCNVector3(projected.screen.x, projected.screen.y, projected.depth)
    }

    /// Snapshot the actual design camera, including explicit offscreen poses.
    /// Hit rays, point markers and crease centerlines share this projection.
    private func pickingProjection() -> CameraRig.Projection? {
        if let cameraProjection, cameraProjection.width == bounds.width, cameraProjection.height == bounds.height {
            return cameraProjection
        }
        creaseProjection = nil
        guard let camera = cameraNode.camera, bounds.width > 0, bounds.height > 0 else { return nil }
        let t = cameraNode.simdWorldTransform
        func axis(_ column: SIMD4<Float>) -> SIMD3<Double> { SIMD3(Double(column.x), Double(column.y), Double(column.z)) }
        let projection = CameraRig.Projection(position: axis(t.columns.3), right: simd_normalize(axis(t.columns.0)),
            up: simd_normalize(axis(t.columns.1)), backward: simd_normalize(axis(t.columns.2)),
            tangent: tan(Double(camera.fieldOfView) * .pi / 360), orthographic: camera.usesOrthographicProjection,
            orthographicScale: camera.orthographicScale, width: bounds.width, height: bounds.height)
        cameraProjection = projection
        return projection
    }

    /// A segment from the eye through a view point to beyond the design.
    private func cameraRay(at point: NSPoint) -> (from: SIMD3<Double>, to: SIMD3<Double>)? {
        guard let basis = pickingProjection(), point.x.isFinite, point.y.isFinite else { return nil }
        let x = Double(point.x / bounds.width) * 2 - 1, y = Double(point.y / bounds.height) * 2 - 1
        let aspect = Double(bounds.width / bounds.height)
        let halfHeight = basis.orthographic ? basis.orthographicScale : basis.tangent
        var reach = 1.0
        if meshBounds.count == 6 {
            for corner in 0..<8 {
                let p = SIMD3(meshBounds[corner & 1 == 0 ? 0 : 3], meshBounds[corner & 2 == 0 ? 1 : 4],
                              meshBounds[corner & 4 == 0 ? 2 : 5])
                reach = max(reach, simd_length(p - basis.position))
            }
        }
        reach *= 2
        let from: SIMD3<Double>, direction: SIMD3<Double>
        if basis.orthographic {
            from = basis.position + basis.right * (x * halfHeight * aspect) + basis.up * (y * halfHeight)
            direction = -basis.backward
        } else {
            from = basis.position
            direction = simd_normalize(basis.right * (x * halfHeight * aspect) + basis.up * (y * halfHeight)
                                       - basis.backward)
        }
        let to = from + direction * reach
        guard from.x.isFinite, from.y.isFinite, from.z.isFinite, to.x.isFinite, to.y.isFinite, to.z.isFinite else { return nil }
        return (from, to)
    }

    override func scrollWheel(with event: NSEvent) {
        cancelAssemblyGrab()
        cancelCameraTransition()
        trackGesturePhase(event, source: .scroll)
        let point = convert(event.locationInWindow, from: nil)
        if event.modifierFlags.contains(.shift) {
            rig.pan(dx: event.scrollingDeltaX, dy: event.scrollingDeltaY, height: bounds.height)
        } else {
            let delta = event.scrollingDeltaY * (event.hasPreciseScrollingDeltas ? 0.008 : 0.055)
            rig.zoom(factor: exp(-max(-2, min(2, delta))), anchor: anchor(at: point))
        }
        applyCamera()
    }

    override func magnify(with event: NSEvent) {
        cancelAssemblyGrab()
        cancelCameraTransition()
        trackGesturePhase(event, source: .magnify)
        let point = convert(event.locationInWindow, from: nil)
        if event.phase == .began || zoomAnchor == nil { zoomAnchor = anchor(at: point) }
        rig.zoom(factor: exp(-event.magnification), anchor: zoomAnchor!)
        if event.phase == .ended || event.phase == .cancelled { zoomAnchor = nil }
        applyCamera()
    }

    override func keyDown(with event: NSEvent) {
        cancelCameraTransition()
        if event.keyCode == 53 { cancelAssemblyGrab(); deselectAll(); return }
        switch event.charactersIgnoringModifiers?.lowercased() {
        case "f": perform(.fit)
        case "0": perform(.isometric)
        case "1": perform(.front)
        case "2": perform(.top)
        case "3": perform(.right)
        default: super.keyDown(with: event)
        }
    }
}
