//
//  Platform-independent orbit and fly camera over `gracia_camera_*`.
//

import gracia_sdk
import simd

private enum CameraConstants {
    /// Trackpad two-finger scroll pan scale; deltas arrive pre-accelerated.
    static let scrollPan: Float = 0.3
    static let forward = SIMD3<Float>(0, 0, -1)
    static let up = SIMD3<Float>(0, 1, 0)
    static let right = SIMD3<Float>(1, 0, 0)
}

/// Movement keys for ``SceneCamera/setKeys(_:)`` and ``CameraInput``.
public struct CameraKey: OptionSet, Sendable, Hashable {
    public let rawValue: UInt32
    public init(rawValue: UInt32) { self.rawValue = rawValue }

    public static let w = CameraKey(rawValue: UInt32(GRACIA_CAMERA_KEY_W.rawValue))
    public static let a = CameraKey(rawValue: UInt32(GRACIA_CAMERA_KEY_A.rawValue))
    public static let s = CameraKey(rawValue: UInt32(GRACIA_CAMERA_KEY_S.rawValue))
    public static let d = CameraKey(rawValue: UInt32(GRACIA_CAMERA_KEY_D.rawValue))
    public static let r = CameraKey(rawValue: UInt32(GRACIA_CAMERA_KEY_R.rawValue))
    public static let f = CameraKey(rawValue: UInt32(GRACIA_CAMERA_KEY_F.rawValue))
    public static let q = CameraKey(rawValue: UInt32(GRACIA_CAMERA_KEY_Q.rawValue))
    public static let e = CameraKey(rawValue: UInt32(GRACIA_CAMERA_KEY_E.rawValue))
    public static let shift = CameraKey(rawValue: UInt32(GRACIA_CAMERA_KEY_SHIFT.rawValue))
}

/// Lens, clip-space, and drag-mode settings for ``SceneCamera``.
public struct CameraConfig: Equatable, Sendable {
    public var fieldOfView: Float
    public var aspect: Float
    public var viewHeight: Float
    public var reverseZ: Bool
    public var freeLook: Bool

    public init(
        fieldOfView: Float = 60,
        aspect: Float = 1,
        viewHeight: Float = 1,
        reverseZ: Bool = true,
        freeLook: Bool = false
    ) {
        self.fieldOfView = fieldOfView
        self.aspect = aspect
        self.viewHeight = viewHeight
        self.reverseZ = reverseZ
        self.freeLook = freeLook
    }

    init(_ raw: GraciaCameraConfig) {
        self.init(
            fieldOfView: raw.fov, aspect: raw.aspect, viewHeight: raw.viewHeight,
            reverseZ: raw.reverseZ, freeLook: raw.freeLook)
    }

    var raw: GraciaCameraConfig {
        GraciaCameraConfig(
            fov: fieldOfView, aspect: aspect, viewHeight: viewHeight,
            reverseZ: reverseZ, flipY: false, freeLook: freeLook)
    }
}

/// Snapshot of camera matrices, pose, and clip planes from one `gracia_camera_view` call.
public struct CameraView: Sendable {
    public var projection: simd_float4x4
    public var cameraToWorld: simd_float4x4
    public var subjectProjection: simd_float4x4
    public var pose: Pose
    public var nearPlane: Float
    public var farPlane: Float
    public var isFramed: Bool

    public var renderView: RenderView {
        RenderView(projection: projection, cameraToWorld: cameraToWorld)
    }

    init(_ raw: GraciaCameraView) {
        projection = simd_float4x4(raw.projection)
        cameraToWorld = simd_float4x4(raw.cameraToWorld)
        subjectProjection = simd_float4x4(raw.subjectProjection)
        pose = Pose(raw.pose)
        nearPlane = raw.nearPlane
        farPlane = raw.farPlane
        isFramed = raw.framed
    }
}

public final class SceneCamera {
    private let raw: OpaquePointer

    public init(config: CameraConfig = .init()) {
        var c = config.raw
        raw = gracia_camera_create(&c)!
    }

    deinit { gracia_camera_destroy(raw) }

    public var config: CameraConfig {
        get { CameraConfig(gracia_camera_config(raw)) }
        set {
            var c = newValue.raw
            gracia_camera_set_config(raw, &c)
        }
    }

    public var reverseZ: Bool {
        get { config.reverseZ }
        set { var c = config; c.reverseZ = newValue; config = c }
    }

    public var fieldOfView: Float {
        get { config.fieldOfView }
        set { var c = config; c.fieldOfView = newValue; config = c }
    }

    public var aspect: Float {
        get { config.aspect }
        set { var c = config; c.aspect = newValue; config = c }
    }

    public var freeLook: Bool {
        get { config.freeLook }
        set { var c = config; c.freeLook = newValue; config = c }
    }

    /// Reads the full camera view snapshot in one C call (0 keeps the current aspect or viewHeight).
    public func view(aspect: Float = 0, viewHeight: Float = 0) -> CameraView {
        CameraView(gracia_camera_view(raw, aspect, viewHeight))
    }

    public var isFramed: Bool { view().isFramed }
    public var pose: Pose { view().pose }

    public func renderView(aspect: Float, viewHeightPoints: Float) -> RenderView {
        view(aspect: aspect, viewHeight: viewHeightPoints).renderView
    }

    /// Frames the camera on world-space bounds. Invalid `bbox` un-frames the camera.
    public func frame(
        bounds bbox: BoundingBox,
        adaptive: BoundingBox? = nil,
        pivot: SIMD3<Float>? = nil,
        reposition: Bool = true
    ) {
        let p = pivot ?? .zero
        var scene = GraciaCameraScene(
            bounds: bbox.raw,
            adaptive: adaptive?.raw ?? GraciaBBox(),
            pivot: (p.x, p.y, p.z),
            hasPivot: pivot != nil,
            keepPose: !reposition)
        gracia_camera_frame(raw, &scene)
    }

    /// Places the camera at `eye` looking along `forward` (no roll).
    public func place(eye: SIMD3<Float>, forward: SIMD3<Float>) {
        let f = normalized(forward, fallback: CameraConstants.forward)
        let q = simd_quatf(angle: -atan2(f.x, -f.z), axis: CameraConstants.up)
            * simd_quatf(angle: asin(min(max(f.y, -1), 1)), axis: CameraConstants.right)
        place(eye: eye, orientation: q)
    }

    /// Places the camera with full orientation (roll survives `reset()`).
    public func place(eye: SIMD3<Float>, orientation: simd_quatf) {
        gracia_camera_place(raw, Pose(position: eye, rotation: orientation).raw)
    }

    /// Moves the orbit pivot with a portal subspace delta from the last rendered frame.
    public func follow(_ move: simd_float4x4) {
        var copy = move
        withUnsafeBytes(of: &copy) {
            gracia_camera_follow(raw, $0.baseAddress!.assumingMemoryBound(to: Float.self))
        }
    }

    public func reset() { gracia_camera_reset(raw) }

    @discardableResult
    public func update(dt: Float) -> Bool { gracia_camera_update(raw, dt) }

    public func zoom(_ factor: Float) { if factor > 0 { addZoom(log(factor)) } }

    public func setKeys(_ keys: CameraKey) { gracia_camera_set_keys(raw, keys.rawValue) }

    private func sendInput(_ fill: (inout GraciaCameraDelta) -> Void) {
        var delta = GraciaCameraDelta()
        fill(&delta)
        gracia_camera_input(raw, &delta)
    }

    func setViewHeight(_ points: Float) { var c = config; c.viewHeight = points; config = c }
    func addRotation(dx: Float, dy: Float) { sendInput { $0.rotate = (dx, dy) } }
    func addPan(dx: Float, dy: Float) { sendInput { $0.pan = (dx, dy) } }
    func addZoom(_ logDelta: Float) { sendInput { $0.zoom = logDelta } }
    func addScroll(deltaY: Float, precise: Bool) { sendInput { $0.scroll = deltaY; $0.scrollPrecise = precise } }
    func addMagnification(_ m: Float) { if m > -1 { addZoom(log1p(m)) } }
}

// MARK: - Pointer and keyboard input

public struct InputModifiers: OptionSet, Sendable {
    public let rawValue: Int
    public init(rawValue: Int) { self.rawValue = rawValue }

    public static let shift = InputModifiers(rawValue: 1 << 0)
    public static let option = InputModifiers(rawValue: 1 << 1)
    public static let command = InputModifiers(rawValue: 1 << 2)
}

public enum PointerButton: Sendable { case primary, secondary }

/// Turns pointer, scroll, and movement-key events into camera impulses (points, y down).
public final class CameraInput {
    private unowned let camera: SceneCamera
    private var lastPoint: SIMD2<Float>?
    private var dragIsPan = false
    private var keys: CameraKey = []

    public var invertScrollZoom = false

    public init(sceneCamera: SceneCamera) { camera = sceneCamera }

    public func viewHeightChanged(_ points: Float) { camera.setViewHeight(points) }

    public func pointerDown(
        at point: SIMD2<Float>, button: PointerButton = .primary, modifiers: InputModifiers = []
    ) {
        lastPoint = point
        dragIsPan = button == .secondary || modifiers.contains(.option)
    }

    public func pointerDragged(to point: SIMD2<Float>) {
        guard let last = lastPoint else { return }
        let d = point - last
        lastPoint = point
        dragIsPan ? camera.addPan(dx: d.x, dy: d.y) : camera.addRotation(dx: d.x, dy: d.y)
    }

    public func pointerUp() {
        lastPoint = nil
        dragIsPan = false
    }

    public func scroll(
        deltaX: Float = 0, deltaY: Float, precise: Bool, modifiers: InputModifiers = []
    ) {
        guard precise, !modifiers.contains(.option) else {
            return camera.addScroll(deltaY: invertScrollZoom ? -deltaY : deltaY, precise: precise)
        }
        camera.addPan(dx: deltaX * CameraConstants.scrollPan, dy: deltaY * CameraConstants.scrollPan)
    }

    public func magnify(_ magnification: Float) { camera.addMagnification(magnification) }

    public func keyDown(_ key: CameraKey) {
        keys.insert(key)
        camera.setKeys(keys)
    }

    public func keyUp(_ key: CameraKey) {
        keys.remove(key)
        camera.setKeys(keys)
    }

    public func modifiersChanged(_ modifiers: InputModifiers) {
        // macOS drops key-up while Command is held, so clear held movement keys.
        guard !modifiers.contains(.command) else { return releaseAllKeys() }
        if modifiers.contains(.shift) { keys.insert(.shift) } else { keys.remove(.shift) }
        camera.setKeys(keys)
    }

    public func releaseAllKeys() {
        keys = []
        camera.setKeys([])
    }
}
