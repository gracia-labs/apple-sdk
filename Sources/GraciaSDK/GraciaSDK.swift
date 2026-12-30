//
//  Swift bindings for the Gracia C SDK.
//  Depends on Metal, simd and Foundation only — never AppKit/UIKit/MetalKit.
//  See README.md for conventions.
//

import Foundation
import Metal
import gracia_sdk
import simd

// MARK: - Errors

public enum GraciaError: Error, CustomStringConvertible {
    case contextCreationFailed
    case rendererCreationFailed
    case depthResolverCreationFailed
    case loadFailed(URL)
    case unsupportedFile(URL)

    public var description: String {
        switch self {
        case .contextCreationFailed:
            "failed to create the Gracia context (no Metal device, or a GPU debugger is attached)"
        case .rendererCreationFailed: "failed to create the splats renderer"
        case .depthResolverCreationFailed: "failed to create the depth resolver"
        case .loadFailed(let url): "failed to load \(url.lastPathComponent)"
        case .unsupportedFile(let url): "unsupported file type: \(url.lastPathComponent)"
        }
    }
}

// MARK: - Geometry

/// Axis-aligned bounds in the object's own (pre-transform) space.
public struct BoundingBox: Equatable, Sendable {
    public var min: SIMD3<Float>
    public var max: SIMD3<Float>

    public init(min: SIMD3<Float>, max: SIMD3<Float>) {
        self.min = min
        self.max = max
    }

    fileprivate init(_ b: GraciaBBox) {
        let lo = SIMD3(b.min.0, b.min.1, b.min.2)
        let hi = SIMD3(b.max.0, b.max.1, b.max.2)
        // An empty GraciaBBox is all zero (SDK.h).
        self = (lo == .zero && hi == .zero) ? .empty : BoundingBox(min: lo, max: hi)
    }

    public var center: SIMD3<Float> { (min + max) * 0.5 }
    public var size: SIMD3<Float> { max - min }
    /// Half the diagonal — the radius of the enclosing sphere.
    public var radius: Float { simd_length(size) * 0.5 }

    /// The radius of the sphere about `point` that encloses the box: the distance to its farthest corner.
    public func radius(about point: SIMD3<Float>) -> Float {
        simd_length(simd_max(simd_abs(min - point), simd_abs(max - point)))
    }

    /// Unsettled streams map an all-zero `GraciaBBox` to ``empty`` (inverted), so check `min <= max` and finiteness.
    public var isValid: Bool {
        min.x <= max.x && min.y <= max.y && min.z <= max.z
            && min.x.isFinite && min.y.isFinite && min.z.isFinite
            && max.x.isFinite && max.y.isFinite && max.z.isFinite
    }

    /// Smallest box containing both; an invalid box contributes nothing (undecoded 4DGS will not poison it).
    public func union(_ other: BoundingBox) -> BoundingBox {
        guard isValid else { return other }
        guard other.isValid else { return self }
        return BoundingBox(min: simd_min(min, other.min), max: simd_max(max, other.max))
    }

    var raw: GraciaBBox {
        guard isValid else { return GraciaBBox() }
        return GraciaBBox(min: (min.x, min.y, min.z), max: (max.x, max.y, max.z))
    }
}

/// A rigid placement: a position, and a turn.
public struct Pose: Equatable, Sendable {
    public var position: SIMD3<Float>
    public var rotation: simd_quatf

    public init(position: SIMD3<Float>, rotation: simd_quatf) {
        self.position = position
        self.rotation = rotation
    }

    init(_ p: GraciaPose) {
        let t = p.position, r = p.rotation
        self.init(position: SIMD3(t.0, t.1, t.2), rotation: simd_quatf(ix: r.0, iy: r.1, iz: r.2, r: r.3))
    }

    var raw: GraciaPose {
        let q = rotation.normalized.vector
        return GraciaPose(position: (position.x, position.y, position.z), rotation: (q.x, q.y, q.z, q.w))
    }
}

/// World-space AABB of a transformed box — all 8 corners, because a rotated center is not the bounds center.
public func worldBounds(of bbox: BoundingBox, model: simd_float4x4) -> BoundingBox {
    guard bbox.isValid else { return .empty }
    var lo = SIMD3<Float>(repeating: .greatestFiniteMagnitude)
    var hi = SIMD3<Float>(repeating: -.greatestFiniteMagnitude)
    for i in 0..<8 {
        let p = model.transform(
            point: SIMD3(
                i & 1 == 0 ? bbox.min.x : bbox.max.x,
                i & 2 == 0 ? bbox.min.y : bbox.max.y,
                i & 4 == 0 ? bbox.min.z : bbox.max.z))
        lo = simd_min(lo, p)
        hi = simd_max(hi, p)
    }
    return BoundingBox(min: lo, max: hi)
}

/// Maps a local scene pose into world space: `model` transforms the position and rotates the orientation without scale.
public func worldPose(of pose: Pose, model: simd_float4x4) -> Pose {
    let axis = { (c: SIMD4<Float>) in simd_normalize(SIMD3(c.x, c.y, c.z)) }
    let turn = simd_quatf(simd_float3x3(axis(model.columns.0), axis(model.columns.1), axis(model.columns.2)))
    return Pose(position: model.transform(point: pose.position), rotation: (turn * pose.rotation).normalized)
}

/// Cylindrical sector boundary of a `.grv` scene in local content space.
public struct Boundary: Equatable, Sendable {
    public var pose: Pose
    public var radius: Float
    public var height: Float
    public var angle: Float
    public var fade: Float
    public var minVisibility: Float

    fileprivate init(_ raw: GraciaBoundary) {
        pose = Pose(raw.pose)
        radius = raw.radius
        height = raw.height
        angle = raw.angle
        fade = raw.fade
        minVisibility = raw.minVisibility
    }
}

/// Model matrix placing content at full size so its VR viewpoint aligns with `head` (upright, matching heading).
public func vrPlacement(viewpoint: Pose, head: simd_float4x4?) -> simd_float4x4 {
    let p = viewpoint.raw
    var out = matrix_identity_float4x4
    withUnsafeMutableBytes(of: &out) { dst in
        let dstPtr = dst.baseAddress!.assumingMemoryBound(to: Float.self)
        if var h = head {
            withUnsafeBytes(of: &h) { src in
                gracia_vr_placement(p, src.baseAddress!.assumingMemoryBound(to: Float.self), dstPtr)
            }
        } else {
            gracia_vr_placement(p, nil, dstPtr)
        }
    }
    return out
}

/// Where content starts its viewer: the camera-to-world pose of the eye, in the scene's own space
/// before ``Scene/setTransform(_:)``, looking down -Z with +Y up. `nil` where the content states none.
public struct Viewpoints: Equatable, Sendable {
    /// A flat screen, at a vertical field of view of 60°.
    public var display: Pose?
    /// A headset: move the scene so that the pose is where the headset is at its first frame, the
    /// eye at the place of the pose, upright, facing its heading. The headset keeps its tilt, and the
    /// origin of a session can lie anywhere in the room.
    public var vr: Pose?

    public init(display: Pose? = nil, vr: Pose? = nil) {
        self.display = display
        self.vr = vr
    }
}

/// Why a scene plays nothing (`Scene.status`).
public enum SceneStatus: Equatable, Sendable {
    /// The scene plays, or its head is not in yet.
    case ok
    /// The file does not play.
    case failed
    /// The file needs a newer SDK.
    case unsupported
}

// MARK: - Matrix conventions

/// Matrix conventions `gracia_renderer_render` requires: each matrix is 16 floats
/// **column-major**, byte-identical to `simd_float4x4`. No transpose needed.
public enum GraciaMatrix {
    /// Right-handed, zero-to-one depth, no Y flip on Metal. See README "Matrices".
    /// - Parameter reverseZ: maps near to 1, far to 0 for depth precision. Pair with
    ///   `DepthDescription.splats(format:reverseZ:)`.
    public static func perspective(
        fovYDegrees: Float, aspect: Float, near: Float, far: Float, reverseZ: Bool = true
    ) -> simd_float4x4 {
        let n = reverseZ ? far : near
        let f = reverseZ ? near : far
        let t = tan(fovYDegrees * .pi / 360)

        return simd_float4x4(
            SIMD4(1 / (Swift.max(aspect, 1e-6) * t), 0, 0, 0),
            SIMD4(0, 1 / t, 0, 0),
            SIMD4(0, 0, f / (n - f), -1),
            SIMD4(0, 0, (f * n) / (n - f), 0))
    }

    /// Camera-to-world from an orthonormal basis. Columns are (right, up, back, eye); `back` points away from view.
    public static func cameraWorld(
        eye: SIMD3<Float>, right: SIMD3<Float>, up: SIMD3<Float>, back: SIMD3<Float>
    ) -> simd_float4x4 {
        simd_float4x4(SIMD4(right, 0), SIMD4(up, 0), SIMD4(back, 0), SIMD4(eye, 1))
    }

    /// Camera-to-world looking from `eye` at `target`.
    public static func cameraWorld(
        eye: SIMD3<Float>, target: SIMD3<Float>, up: SIMD3<Float> = SIMD3(0, 1, 0)
    ) -> simd_float4x4 {
        let z = normalized(eye - target, fallback: SIMD3(0, 0, 1))
        let x = normalized(simd_cross(up, z), fallback: SIMD3(1, 0, 0))
        return cameraWorld(eye: eye, right: x, up: simd_cross(z, x), back: z)
    }

    /// True when a right-handed Metal `[0, 1]` projection maps near to 1 and far to 0 (reverse-Z),
    /// covering finite perspective, infinite perspective (RealityKit / Compositor Services), and orthographic matrices.
    public static func isReverseZ(_ projection: simd_float4x4) -> Bool {
        if abs(projection.columns.2.w) > 1e-6 {
            return projection.columns.3.z > 0
        }
        return projection.columns.2.z > 0
    }
}

/// Like `simd_normalize` but returns `fallback` for a zero-length vector instead of NaN.
@inlinable
public func normalized(_ v: SIMD3<Float>, fallback: SIMD3<Float>) -> SIMD3<Float> {
    let len = simd_length(v)
    return len.isFinite && len > 1e-6 ? v / len : fallback
}

extension simd_float4x4 {
    /// The 16 floats the C API expects, column-major.
    @inlinable
    public var columnMajor: [Float] {
        [columns.0.x, columns.0.y, columns.0.z, columns.0.w,
         columns.1.x, columns.1.y, columns.1.z, columns.1.w,
         columns.2.x, columns.2.y, columns.2.z, columns.2.w,
         columns.3.x, columns.3.y, columns.3.z, columns.3.w]
    }

    fileprivate var cTuple: (
        Float, Float, Float, Float, Float, Float, Float, Float,
        Float, Float, Float, Float, Float, Float, Float, Float
    ) {
        (columns.0.x, columns.0.y, columns.0.z, columns.0.w,
         columns.1.x, columns.1.y, columns.1.z, columns.1.w,
         columns.2.x, columns.2.y, columns.2.z, columns.2.w,
         columns.3.x, columns.3.y, columns.3.z, columns.3.w)
    }

    @inlinable
    init(
        _ m: (
            Float, Float, Float, Float, Float, Float, Float, Float,
            Float, Float, Float, Float, Float, Float, Float, Float
        )
    ) {
        self.init(
            SIMD4(m.0, m.1, m.2, m.3),
            SIMD4(m.4, m.5, m.6, m.7),
            SIMD4(m.8, m.9, m.10, m.11),
            SIMD4(m.12, m.13, m.14, m.15))
    }

    /// Transform a point (w = 1).
    @inlinable
    public func transform(point p: SIMD3<Float>) -> SIMD3<Float> {
        let r = self * SIMD4(p, 1)
        return SIMD3(r.x, r.y, r.z)
    }

    public init(translation: SIMD3<Float>, rotation: simd_quatf, scale: SIMD3<Float>) {
        let r = simd_float3x3(rotation)
        self.init(
            SIMD4(r.columns.0 * scale.x, 0),
            SIMD4(r.columns.1 * scale.y, 0),
            SIMD4(r.columns.2 * scale.z, 0),
            SIMD4(translation, 1))
    }
}

// MARK: - Formats

public enum ColorFormat: Sendable {
    case rgba8Unorm, rgba8Srgb, rgba16Float, rg16Float, rgba32Float

    fileprivate var raw: GraciaColorFormat {
        switch self {
        case .rgba8Unorm: GRACIA_COLOR_FORMAT_RGBA8_UNORM
        case .rgba8Srgb: GRACIA_COLOR_FORMAT_RGBA8_SRGB
        case .rgba16Float: GRACIA_COLOR_FORMAT_RGBA16_FLOAT
        case .rg16Float: GRACIA_COLOR_FORMAT_RG16_FLOAT
        case .rgba32Float: GRACIA_COLOR_FORMAT_RGBA32_FLOAT
        }
    }

    /// The colour attachment format this maps to. No BGRA exists, so `MTKView`'s default `.bgra8Unorm` won't work.
    public var metalPixelFormat: MTLPixelFormat {
        switch self {
        case .rgba8Unorm: .rgba8Unorm
        case .rgba8Srgb: .rgba8Unorm_srgb
        case .rgba16Float: .rgba16Float
        case .rg16Float: .rg16Float
        case .rgba32Float: .rgba32Float
        }
    }
}

/// Depth-24 is deliberately absent (unsupported on iOS/visionOS/Apple silicon). Use ``d32FloatS8Uint`` for stencil.
public enum DepthFormat: Sendable {
    case undefined, d16Unorm, d32Float, d32FloatS8Uint

    fileprivate var raw: GraciaDepthFormat {
        switch self {
        case .undefined: GRACIA_DEPTH_FORMAT_UNDEFINED
        case .d16Unorm: GRACIA_DEPTH_FORMAT_D16_UNORM
        case .d32Float: GRACIA_DEPTH_FORMAT_D32_FLOAT
        case .d32FloatS8Uint: GRACIA_DEPTH_FORMAT_D32_FLOAT_S8_UINT
        }
    }

    /// `.invalid` for `.undefined` — what `MTKView.depthStencilPixelFormat` wants with no depth attachment.
    public var metalPixelFormat: MTLPixelFormat {
        switch self {
        case .undefined: .invalid
        case .d16Unorm: .depth16Unorm
        case .d32Float: .depth32Float
        case .d32FloatS8Uint: .depth32Float_stencil8
        }
    }
}

public enum CompareOp: Sendable {
    case never, less, equal, lessOrEqual, greater, notEqual, greaterOrEqual, always

    fileprivate var raw: GraciaCompareOp {
        switch self {
        case .never: GRACIA_COMPARE_OP_NEVER
        case .less: GRACIA_COMPARE_OP_LESS
        case .equal: GRACIA_COMPARE_OP_EQUAL
        case .lessOrEqual: GRACIA_COMPARE_OP_LESS_OR_EQUAL
        case .greater: GRACIA_COMPARE_OP_GREATER
        case .notEqual: GRACIA_COMPARE_OP_NOT_EQUAL
        case .greaterOrEqual: GRACIA_COMPARE_OP_GREATER_OR_EQUAL
        case .always: GRACIA_COMPARE_OP_ALWAYS
        }
    }
}

public enum StereoMode: Sendable {
    case multipass, multiview, multilayer

    fileprivate var raw: GraciaStereoMode {
        switch self {
        case .multipass: GRACIA_STEREO_MODE_MULTIPASS
        case .multiview: GRACIA_STEREO_MODE_MULTIVIEW
        case .multilayer: GRACIA_STEREO_MODE_MULTILAYER
        }
    }

    fileprivate init(_ raw: GraciaStereoMode) {
        switch raw {
        case GRACIA_STEREO_MODE_MULTIVIEW: self = .multiview
        case GRACIA_STEREO_MODE_MULTILAYER: self = .multilayer
        default: self = .multipass
        }
    }
}

// MARK: - Pass descriptors

/// Depth attachment state. `.undefined` means no depth attachment.
public struct DepthDescription: Sendable {
    public var format: DepthFormat
    public var test: Bool
    public var write: Bool
    public var compareOp: CompareOp
    public var clamp: Bool

    public init(
        format: DepthFormat, test: Bool, write: Bool, compareOp: CompareOp, clamp: Bool = false
    ) {
        self.format = format
        self.test = test
        self.write = write
        self.compareOp = compareOp
        self.clamp = clamp
    }

    public static let none = DepthDescription(
        format: .undefined, test: false, write: false, compareOp: .less)

    /// Splats write depth (for later passes) but never test it; a depth attachment also selects the tile path. See README.
    public static func splats(format: DepthFormat, reverseZ: Bool) -> DepthDescription {
        DepthDescription(
            format: format, test: false, write: true, compareOp: reverseZ ? .greater : .less)
    }

    /// Depth state for the proxy-mesh pass: tests and writes.
    public static func mesh(format: DepthFormat, reverseZ: Bool) -> DepthDescription {
        DepthDescription(
            format: format, test: true, write: true, compareOp: reverseZ ? .greater : .less)
    }

    fileprivate var raw: GraciaDepthDescription {
        GraciaDepthDescription(
            format: format.raw, test: test, write: write, compareOp: compareOp.raw, clamp: clamp)
    }
}

/// The render pass the draw calls execute into. `colorFormat` and `sampleCount` must match the
/// encoder's attachments exactly, or Metal rejects the pipeline.
public struct SplatsPassDescriptor: Sendable {
    public var colorFormat: ColorFormat
    public var depth: DepthDescription
    public var sampleCount: UInt32
    public var stereo: StereoMode
    /// Stereo mode of the auxiliary linear-depth pass, which the SDK emits regardless.
    public var depthStereo: StereoMode

    public init(
        colorFormat: ColorFormat = .rgba8Unorm,
        depth: DepthDescription = .none,
        sampleCount: UInt32 = 1,
        stereo: StereoMode = .multipass,
        depthStereo: StereoMode = .multipass
    ) {
        self.colorFormat = colorFormat
        self.depth = depth
        self.sampleCount = sampleCount
        self.stereo = stereo
        self.depthStereo = depthStereo
    }

    /// 8-bit RGBA drawable + 16-bit reverse-Z depth; the depth attachment selects the tile path.
    public static let viewer = SplatsPassDescriptor(
        colorFormat: .rgba8Unorm, depth: .splats(format: .d16Unorm, reverseZ: true))

    /// True when the depth state was built for a reverse-Z projection.
    public var usesReverseZ: Bool {
        depth.compareOp == .greater || depth.compareOp == .greaterOrEqual
    }

    public var hasDepthAttachment: Bool { depth.format != .undefined }

    /// Reverse-Z clears to 0 (near maps to 1); a conventional projection clears to 1.
    public var clearDepth: Double { usesReverseZ ? 0 : 1 }

    /// The colour attachment format this pass's pipeline is built for; `MTKView` must be set to it.
    public var metalColorPixelFormat: MTLPixelFormat { colorFormat.metalPixelFormat }

    /// `.invalid` when the pass has no depth attachment.
    public var metalDepthPixelFormat: MTLPixelFormat { depth.format.metalPixelFormat }

    fileprivate var raw: GraciaRendererSplatsPass {
        GraciaRendererSplatsPass(
            colorFormat: colorFormat.raw, depth: depth.raw, sampleCount: sampleCount,
            stereo: stereo.raw, depthStereo: depthStereo.raw, fragmentDensityMap: false)
    }
}

/// Optional proxy-mesh pass. Omit it and the SDK emits no mesh draw calls.
public struct MeshPassDescriptor: Sendable {
    public var colorFormat: ColorFormat?
    public var depth: DepthDescription
    /// Negates clip-space Y in the mesh shader — for backends whose NDC has +Y down.
    public var invertPositionY: Bool
    public var disableColorWrite: Bool
    public var sampleCount: UInt32
    public var stereo: StereoMode

    public init(
        colorFormat: ColorFormat? = .rgba8Unorm, depth: DepthDescription = .none,
        invertPositionY: Bool = false, disableColorWrite: Bool = false,
        sampleCount: UInt32 = 1, stereo: StereoMode = .multipass
    ) {
        self.colorFormat = colorFormat
        self.depth = depth
        self.invertPositionY = invertPositionY
        self.disableColorWrite = disableColorWrite
        self.sampleCount = sampleCount
        self.stereo = stereo
    }

    fileprivate var raw: GraciaRendererMeshPass {
        GraciaRendererMeshPass(
            colorFormat: colorFormat?.raw ?? GRACIA_COLOR_FORMAT_UNDEFINED,
            depth: depth.raw, invertPosY: invertPositionY,
            disableColorWrite: disableColorWrite, sampleCount: sampleCount,
            stereo: stereo.raw, fragmentDensityMap: false)
    }
}

/// Metal imageblock sizing for the tile-shading splat path.
public struct MetalTileSettings: Sendable, Equatable {
    public var width: UInt32
    public var height: UInt32
    public var imageblockSampleLength: UInt32
}

// MARK: - Context

/// Where the sound of each video goes.
public enum AudioOutput: Sendable, Equatable {
    /// No sound.
    case none
    /// The default playback device. On iOS and visionOS, set the category of your `AVAudioSession`
    /// (for example `.playback`): the SDK does not change it.
    case device
    /// Your audio engine reads the mix with ``GraciaContext/readAudio(into:frameCount:)``, in frames of
    /// this format.
    case host(sampleRate: UInt32, channels: UInt32)
}

/// Owns the SDK session: the GPU context, the mix of the sounds, and the SDK disk cache in
/// `Caches/Gracia` (currently used for temporary HTTP stream session data).
///
/// The SDK holds device and queue as `__unsafe_unretained`, so this class keeps them alive.
public final class GraciaContext {
    fileprivate let raw: OpaquePointer
    public let device: any MTLDevice
    public let commandQueue: any MTLCommandQueue

    public init(
        device: any MTLDevice, commandQueue: any MTLCommandQueue,
        asyncCompile: Bool = false, audio: AudioOutput = .device
    ) throws {
        var desc = GraciaContextDesc()
        desc.device = Unmanaged.passUnretained(device)
        desc.commandQueue = Unmanaged.passUnretained(commandQueue)
        desc.asyncCompile = asyncCompile
        switch audio {
        case .none: desc.audio.output = GRACIA_AUDIO_OUTPUT_NONE
        case .device: desc.audio.output = GRACIA_AUDIO_OUTPUT_DEVICE
        case .host(let sampleRate, let channels):
            desc.audio = GraciaAudioDesc(
                output: GRACIA_AUDIO_OUTPUT_HOST, sampleRate: sampleRate, channels: channels)
        }

        let cacheDir = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first?
            .appendingPathComponent("Gracia", isDirectory: true)
        let created: OpaquePointer? =
            if let dir = cacheDir {
                dir.path.withCString { cPath in
                    desc.cacheDir = cPath
                    return gracia_context_create(&desc)
                }
            } else {
                gracia_context_create(&desc)
            }

        guard let created else { throw GraciaError.contextCreationFailed }
        self.raw = created
        self.device = device
        self.commandQueue = commandQueue
    }

    deinit { gracia_context_destroy(raw) }

    public var gpuAllocatedBytes: UInt64 { gracia_context_gpu_allocated_bytes(raw) }

    /// Puts the listener of the sounds at the camera of a frame: the same `cameraToWorld` that a
    /// ``RenderView`` holds. It hears along its -Z, with +Y up. Call it each frame.
    public func setListener(cameraToWorld: simd_float4x4) {
        var m = cameraToWorld
        withUnsafeBytes(of: &m) {
            gracia_audio_set_listener(raw, $0.baseAddress!.assumingMemoryBound(to: Float.self))
        }
    }

    /// `.host` output only: mixes the next `frameCount` frames, interleaved float32, into `frames`.
    /// Call it on your audio thread. False, with `frames` as they were, for another output.
    public func readAudio(into frames: UnsafeMutablePointer<Float>, frameCount: Int) -> Bool {
        gracia_audio_read(raw, frames, UInt32(clamping: frameCount))
    }

    /// Blocks until every command buffer on this queue completes. Call before destroying a renderer
    /// or scene, or in-flight completion handlers dereference freed memory.
    public func waitUntilIdle() {
        guard let commandBuffer = commandQueue.makeCommandBuffer() else { return }
        commandBuffer.commit()
        commandBuffer.waitUntilCompleted()
    }
}

// MARK: - Scene

/// Explicit format and transport opened by ``Scene``.
public enum SceneSource: Sendable, Equatable {
    case plyFile(URL)
    case sogFile(URL)
    case gufFile(URL, head: Data? = nil)
    case mintFile(URL, head: Data? = nil)
    case mintStream(String)
    case mintApi(String, token: String)
    case grvFile(URL, head: Data? = nil)
    case grvStream(String, head: Data? = nil)

    public var url: URL {
        switch self {
        case .plyFile(let u), .sogFile(let u), .gufFile(let u, _), .mintFile(let u, _), .grvFile(let u, _): u
        case .mintStream(let s), .mintApi(let s, _), .grvStream(let s, _): URL(string: s) ?? URL(fileURLWithPath: s)
        }
    }

    /// Selects a local file source by path extension.
    public static func file(_ url: URL, head: Data? = nil) throws -> SceneSource {
        switch url.pathExtension.lowercased() {
        case "ply": .plyFile(url)
        case "sog": .sogFile(url)
        case "guf": .gufFile(url, head: head)
        case "mint": .mintFile(url, head: head)
        case "grv": .grvFile(url, head: head)
        default: throw GraciaError.unsupportedFile(url)
        }
    }

    /// Selects an HTTP(S) stream source (`.mintApi` with token, `.mintStream` for `.mint` paths, else `.grvStream`).
    public static func stream(_ url: String, head: Data? = nil, token: String? = nil) -> SceneSource {
        let base = url.split(whereSeparator: { $0 == "?" || $0 == "#" }).first.map(String.init) ?? url
        if let token, !token.isEmpty { return .mintApi(url, token: token) }
        if base.lowercased().hasSuffix(".mint") { return .mintStream(url) }
        return .grvStream(url, head: head)
    }
}

/// A loaded scene: 3DGS (`.ply`, `.guf`, `.sog`) or 4DGS (`.mint`, `.grv`).
public final class Scene {
    /// Extensions an open panel or drag-and-drop should accept.
    public static let supportedExtensions: Set<String> = ["ply", "guf", "sog", "mint", "grv"]

    /// Whether a local file exists and carries a recognized Gracia extension.
    public static func canLoad(_ url: URL) -> Bool {
        guard FileManager.default.fileExists(atPath: url.path) else { return false }
        return supportedExtensions.contains(url.pathExtension.lowercased())
    }

    fileprivate let handle: OpaquePointer
    // Strongly retain the context so this scene never outlives its GPU session and audio engine.
    private let context: GraciaContext
    private var viewpoint: Pose?

    public let url: URL

    public var isDynamic: Bool { gracia_scene_is_dynamic(handle) }
    public var isSettled: Bool { gracia_scene_is_settled(handle) }
    public var name: String { url.lastPathComponent }

    /// In the scene's own space, before any transform set with ``setTransform(_:)``.
    public var boundingBox: BoundingBox { BoundingBox(gracia_scene_bbox(handle)) }
    /// 10th–90th percentile of splat positions per axis (stray splats do not inflate it); equals ``boundingBox`` for 4DGS.
    public var adaptiveBBox: BoundingBox { BoundingBox(gracia_scene_adaptive_bbox(handle)) }
    /// Seconds; 0 for 3DGS or until metadata lands.
    public var duration: Double { gracia_scene_duration(handle) }

    /// Opens a scene from an explicit ``SceneSource``.
    public init(context: GraciaContext, source: SceneSource, viewpoint: Pose? = nil) throws {
        let opened: OpaquePointer?
        switch source {
        case .plyFile(let u):
            opened = u.path.withCString { gracia_scene_open_ply_file(context.raw, $0) }
        case .sogFile(let u):
            opened = u.path.withCString { gracia_scene_open_sog_file(context.raw, $0) }
        case .gufFile(let u, let head):
            opened = u.path.withCString { p in Scene.withHead(head) { gracia_scene_open_guf_file(context.raw, p, $0, $1) } }
        case .mintFile(let u, let head):
            opened = u.path.withCString { p in Scene.withHead(head) { gracia_scene_open_mint_file(context.raw, p, $0, $1) } }
        case .mintStream(let s):
            opened = s.withCString { gracia_scene_open_mint_stream(context.raw, $0) }
        case .mintApi(let s, let token):
            opened = s.withCString { u in token.withCString { gracia_scene_open_mint_api(context.raw, u, $0) } }
        case .grvFile(let u, let head):
            opened = u.path.withCString { p in Scene.withHead(head) { gracia_scene_open_grv_file(context.raw, p, $0, $1) } }
        case .grvStream(let s, let head):
            opened = s.withCString { u in Scene.withHead(head) { gracia_scene_open_grv_stream(context.raw, u, $0, $1) } }
        }

        guard let opened else { throw GraciaError.loadFailed(source.url) }
        self.handle = opened
        self.context = context
        self.url = source.url
        self.viewpoint = viewpoint
    }

    public static func openPlyFile(context: GraciaContext, url: URL, viewpoint: Pose? = nil) throws -> Scene {
        try Scene(context: context, source: .plyFile(url), viewpoint: viewpoint)
    }

    public static func openSogFile(context: GraciaContext, url: URL, viewpoint: Pose? = nil) throws -> Scene {
        try Scene(context: context, source: .sogFile(url), viewpoint: viewpoint)
    }

    public static func openGufFile(
        context: GraciaContext, url: URL, head: Data? = nil, viewpoint: Pose? = nil
    ) throws -> Scene {
        try Scene(context: context, source: .gufFile(url, head: head), viewpoint: viewpoint)
    }

    public static func openMintFile(
        context: GraciaContext, url: URL, head: Data? = nil, viewpoint: Pose? = nil
    ) throws -> Scene {
        try Scene(context: context, source: .mintFile(url, head: head), viewpoint: viewpoint)
    }

    public static func openMintStream(
        context: GraciaContext, url: String, viewpoint: Pose? = nil
    ) throws -> Scene {
        try Scene(context: context, source: .mintStream(url), viewpoint: viewpoint)
    }

    public static func openMintApi(
        context: GraciaContext, url: String, token: String, viewpoint: Pose? = nil
    ) throws -> Scene {
        try Scene(context: context, source: .mintApi(url, token: token), viewpoint: viewpoint)
    }

    public static func openGrvFile(
        context: GraciaContext, url: URL, head: Data? = nil, viewpoint: Pose? = nil
    ) throws -> Scene {
        try Scene(context: context, source: .grvFile(url, head: head), viewpoint: viewpoint)
    }

    public static func openGrvStream(
        context: GraciaContext, url: String, head: Data? = nil, viewpoint: Pose? = nil
    ) throws -> Scene {
        try Scene(context: context, source: .grvStream(url, head: head), viewpoint: viewpoint)
    }

    deinit { gracia_scene_destroy(handle) }

    private static func withHead<R>(_ head: Data?, _ body: (UnsafeRawPointer?, UInt64) -> R) -> R {
        guard let head, !head.isEmpty else { return body(nil, 0) }
        return head.withUnsafeBytes { body($0.baseAddress, UInt64($0.count)) }
    }

    // MARK: Appearance

    /// Model matrix placing this scene in the world.
    public func setTransform(_ m: simd_float4x4) {
        var copy = m
        withUnsafeBytes(of: &copy) {
            gracia_scene_set_transform(handle, $0.baseAddress!.assumingMemoryBound(to: Float.self))
        }
    }

    /// 4 x vec4 of irradiance-scaled environment SH, or `nil` to disable.
    public func setEnvironmentSH(_ sh: [Float]?) {
        guard let sh else { return gracia_scene_set_env_sh(handle, nil) }
        precondition(sh.count == 16, "env SH must be 16 floats (4 x vec4)")
        sh.withUnsafeBufferPointer { gracia_scene_set_env_sh(handle, $0.baseAddress) }
    }

    public func setColorGrade(hue: Float, saturation: Float, value: Float, weight: Float) {
        var grade = GraciaColorGrade(hue: hue, saturation: saturation, value: value, weight: weight)
        gracia_scene_set_color_grade(handle, &grade)
    }

    public func clearColorGrade() { gracia_scene_set_color_grade(handle, nil) }

    public func setVisibility(_ v: Float) { gracia_scene_set_visibility(handle, v) }

    public func setFlag(_ key: String, _ value: Bool) {
        key.withCString { gracia_scene_set_flag(handle, $0, value) }
    }

    /// Min/max per axis in `[-1, 1]` relative to ``boundingBox``; `falloff` in `[0, 1]`.
    public func setBBoxMask(min lo: SIMD3<Float>, max hi: SIMD3<Float>, falloff: Float) {
        var mask = GraciaBBoxMask(min: (lo.x, lo.y, lo.z), max: (hi.x, hi.y, hi.z), falloff: falloff)
        gracia_scene_set_bbox_mask(handle, &mask)
    }

    public func clearBBoxMask() { gracia_scene_set_bbox_mask(handle, nil) }

    // MARK: Playback (no-ops on 3DGS)

    public func setTime(_ t: Double) { gracia_scene_set_time(handle, t) }

    /// Drives async loading and video streaming. Call once per frame; returns true when ready to draw.
    @discardableResult
    public func pump() -> Bool { gracia_scene_pump(handle) }

    public func setPlaybackRange(_ range: ClosedRange<Double>) {
        gracia_scene_set_playback_range(handle, range.lowerBound, range.upperBound)
    }

    /// How fast you move the time of ``setTime(_:)``: the sounds of a `.grv` play at this speed.
    public func setSpeed(_ speed: Double) { gracia_scene_set_speed(handle, speed) }

    /// Multiplies the gain of each sound of a `.grv`: 1 by default, 0 mutes it.
    public func setVolume(_ volume: Float) { gracia_scene_set_volume(handle, volume) }

    // MARK: Metadata & State

    /// The supplied pose for both views, or the file viewpoints once metadata arrives.
    public var viewpoints: Viewpoints {
        if let viewpoint { return Viewpoints(display: viewpoint, vr: viewpoint) }
        func pose(_ display: GraciaViewpoint) -> Pose? {
            var pose = GraciaPose()
            return gracia_scene_viewpoint(handle, display, &pose) ? Pose(pose) : nil
        }
        return Viewpoints(display: pose(GRACIA_VIEWPOINT_DISPLAY), vr: pose(GRACIA_VIEWPOINT_VR))
    }

    /// Authored orbit pivot in local content space, or `nil` if absent or unsettled.
    public var pivot: SIMD3<Float>? {
        var point = SIMD3<Float>.zero
        let ok = withUnsafeMutableBytes(of: &point) {
            gracia_scene_pivot(handle, $0.baseAddress!.assumingMemoryBound(to: Float.self))
        }
        return ok ? point : nil
    }

    /// Authored `.grv` boundary in local content space (even when the `"boundary"` flag is false).
    public var boundary: Boundary? {
        var raw = GraciaBoundary()
        return gracia_scene_boundary(handle, &raw) ? Boundary(raw) : nil
    }

    /// Bounds of the portal window of a `.grv` in local content space, or `nil` if absent or unsettled.
    public var portalBBox: BoundingBox? {
        var raw = GraciaBBox()
        guard gracia_scene_portal_bbox(handle, &raw) else { return nil }
        let box = BoundingBox(raw)
        return box.isValid ? box : nil
    }

    /// Move of the portal subspace from the last rendered frame, or `nil` where no portal is active.
    public var portalFollow: simd_float4x4? {
        var mat = matrix_identity_float4x4
        let ok = withUnsafeMutableBytes(of: &mat) {
            gracia_scene_portal_follow(handle, $0.baseAddress!.assumingMemoryBound(to: Float.self))
        }
        return ok ? mat : nil
    }

    /// Why the scene plays nothing; read after `pump()` returns false.
    public var status: SceneStatus {
        switch gracia_scene_status(handle) {
        case GRACIA_SCENE_STATUS_FAILED: return .failed
        case GRACIA_SCENE_STATUS_UNSUPPORTED: return .unsupported
        default: return .ok
        }
    }

    /// The splats of the active frame for 4DGS, or total splats for 3DGS.
    public var splatsCount: UInt32 { gracia_scene_splats_count(handle) }
}

// MARK: - Scene group

/// Several scenes as one: union bbox, summed splat count, one playback clock.
public final class SceneGroup {
    public let scenes: [Scene]

    public var boundingBox: BoundingBox {
        scenes.dropFirst().reduce(scenes.first?.boundingBox ?? .empty) { $0.union($1.boundingBox) }
    }

    public var adaptiveBBox: BoundingBox {
        scenes.dropFirst().reduce(scenes.first?.adaptiveBBox ?? .empty) { $0.union($1.adaptiveBBox) }
    }

    public var splatsCount: UInt32 {
        UInt32(clamping: scenes.reduce(UInt64(0)) { $0 + UInt64($1.splatsCount) })
    }

    public var duration: Double {
        scenes.lazy.map(\.duration).filter { $0 > 0 }.min() ?? 0
    }

    public var isSettled: Bool { scenes.allSatisfy(\.isSettled) }
    public var isEmpty: Bool { scenes.isEmpty }
    public var hasDynamic: Bool { scenes.contains(where: \.isDynamic) }

    public var viewpoints: Viewpoints {
        let all = scenes.map(\.viewpoints)
        return Viewpoints(
            display: all.lazy.compactMap(\.display).first, vr: all.lazy.compactMap(\.vr).first)
    }

    public var pivot: SIMD3<Float>? { scenes.count == 1 ? scenes[0].pivot : nil }
    public var portalBBox: BoundingBox? { scenes.count == 1 ? scenes[0].portalBBox : nil }
    public var portalFollow: simd_float4x4? { scenes.count == 1 ? scenes[0].portalFollow : nil }

    public init(_ scenes: [Scene]) { self.scenes = scenes }

    public func setTransform(_ m: simd_float4x4) { for scene in scenes { scene.setTransform(m) } }
    public func setTime(_ t: Double) { for scene in scenes { scene.setTime(t) } }

    @discardableResult
    public func pump() -> Bool {
        var ready = true
        for scene in scenes {
            let sceneReady = scene.pump()
            ready = ready && sceneReady
        }
        return ready
    }

    public func setPlaybackRange(_ range: ClosedRange<Double>) {
        for scene in scenes { scene.setPlaybackRange(range) }
    }

    public func setSpeed(_ speed: Double) { for scene in scenes { scene.setSpeed(speed) } }
    public func setVolume(_ volume: Float) { for scene in scenes { scene.setVolume(volume) } }
    public func setFlag(_ key: String, _ value: Bool) { for scene in scenes { scene.setFlag(key, value) } }
    public func setVisibility(_ v: Float) { for scene in scenes { scene.setVisibility(v) } }

    public func setColorGrade(hue: Float, saturation: Float, value: Float, weight: Float) {
        for scene in scenes {
            scene.setColorGrade(hue: hue, saturation: saturation, value: value, weight: weight)
        }
    }

    public func clearColorGrade() { for scene in scenes { scene.clearColorGrade() } }

    public func setEnvironmentSH(_ sh: [Float]?) { for scene in scenes { scene.setEnvironmentSH(sh) } }

    public func setBBoxMask(min lo: SIMD3<Float>, max hi: SIMD3<Float>, falloff: Float) {
        for scene in scenes { scene.setBBoxMask(min: lo, max: hi, falloff: falloff) }
    }

    public func clearBBoxMask() { for scene in scenes { scene.clearBBoxMask() } }
}

extension BoundingBox {
    /// The identity for ``union(_:)``.
    public static let empty = BoundingBox(
        min: SIMD3(repeating: .greatestFiniteMagnitude),
        max: SIMD3(repeating: -.greatestFiniteMagnitude))
}

// MARK: - Draw calls

/// One recorded batch of GPU commands, owned by the caller and freed on `deinit`.
public final class DrawCalls {
    fileprivate let raw: OpaquePointer

    fileprivate init(raw: OpaquePointer) { self.raw = raw }

    deinit { gracia_draw_call_destroy(raw) }

    /// Records the batch into an open render encoder, whose attachments must match the batch's pass descriptor.
    public func execute(into encoder: any MTLRenderCommandEncoder) {
        var pass = GraciaRenderPass()
        pass.encoder = Unmanaged.passUnretained(encoder)
        gracia_draw_call_execute(raw, pass)
    }
}

/// One pass's draw calls, one entry per view (1 mono, 2 stereo).
public struct PassDrawCalls {
    public let views: [DrawCalls?]
    public let stereo: StereoMode

    /// The single view of a mono or multiview pass.
    public var primary: DrawCalls? { views.first ?? nil }

    /// Executes a multiview draw call across two stereo eyes sharing `viewport`.
    public func executeMultiview(into encoder: any MTLRenderCommandEncoder, viewport: MTLViewport) {
        guard let draw = primary else { return }
        encoder.setViewports([viewport, viewport])
        encoder.setVertexAmplificationCount(2, viewMappings: [
            MTLVertexAmplificationViewMapping(viewportArrayIndexOffset: 0, renderTargetArrayIndexOffset: 0),
            MTLVertexAmplificationViewMapping(viewportArrayIndexOffset: 1, renderTargetArrayIndexOffset: 1),
        ])
        draw.execute(into: encoder)
    }

    fileprivate init(_ pass: GraciaPassDrawCalls) {
        let raw = [pass.views.0, pass.views.1]
        views = (0..<Int(Swift.min(pass.viewCount, 2))).map { raw[$0].map(DrawCalls.init(raw:)) }
        stereo = StereoMode(pass.stereoMode)
    }
}

/// Draw calls for one frame, split by pass. Hold the frame until its command buffer completes.
public final class Frame: @unchecked Sendable {
    public let color: PassDrawCalls
    public let depth: PassDrawCalls
    public let mesh: PassDrawCalls
    /// True while a 4DGS scene is still fetching the frames it needs.
    public let buffering: Bool
    /// True while GPU pipelines compile asynchronously (`asyncCompile` on ``GraciaContext``).
    public let compiling: Bool

    fileprivate init(_ raw: GraciaDrawCalls) {
        color = PassDrawCalls(raw.color)
        depth = PassDrawCalls(raw.depth)
        mesh = PassDrawCalls(raw.mesh)
        buffering = raw.buffering
        compiling = raw.compiling
    }

    fileprivate static let empty = Frame(GraciaDrawCalls())
}

/// Camera for one view. Both matrices column-major; `cameraToWorld` is *not* the view matrix — the
/// SDK inverts it. See ``GraciaMatrix``.
public struct RenderView: Sendable {
    public var projection: simd_float4x4
    public var cameraToWorld: simd_float4x4

    public init(projection: simd_float4x4, cameraToWorld: simd_float4x4) {
        self.projection = projection
        self.cameraToWorld = cameraToWorld
    }

    fileprivate var raw: GraciaEyeView {
        GraciaEyeView(projection: projection.cTuple, cameraToWorld: cameraToWorld.cTuple)
    }
}

/// Inputs for ``SplatsRenderer/render(_:)``.
public struct RenderRequest {
    public var scenes: [Scene]
    public var views: [RenderView]
    public var targetWidth: UInt32
    public var targetHeight: UInt32
    public var pass: SplatsPassDescriptor
    public var mesh: MeshPassDescriptor?
    public var commandBuffer: any MTLCommandBuffer

    public init(
        scenes: [Scene],
        views: [RenderView],
        targetWidth: UInt32,
        targetHeight: UInt32,
        pass: SplatsPassDescriptor,
        mesh: MeshPassDescriptor? = nil,
        commandBuffer: any MTLCommandBuffer
    ) {
        self.scenes = scenes
        self.views = views
        self.targetWidth = targetWidth
        self.targetHeight = targetHeight
        self.pass = pass
        self.mesh = mesh
        self.commandBuffer = commandBuffer
    }

    public init(
        scenes: [Scene],
        view: RenderView,
        targetWidth: UInt32,
        targetHeight: UInt32,
        pass: SplatsPassDescriptor,
        mesh: MeshPassDescriptor? = nil,
        commandBuffer: any MTLCommandBuffer
    ) {
        self.init(
            scenes: scenes, views: [view], targetWidth: targetWidth, targetHeight: targetHeight,
            pass: pass, mesh: mesh, commandBuffer: commandBuffer)
    }
}

/// Bitmask of splat fields written by ``SplatsRenderer/readSplats(scene:fields:buffer:capacity:)``.
public struct SplatFields: OptionSet, Sendable {
    public let rawValue: UInt32
    public init(rawValue: UInt32) { self.rawValue = rawValue }

    public static let position = SplatFields(rawValue: UInt32(GRACIA_SPLAT_FIELD_POSITION.rawValue))
    public static let scale = SplatFields(rawValue: UInt32(GRACIA_SPLAT_FIELD_SCALE.rawValue))
    public static let rotation = SplatFields(rawValue: UInt32(GRACIA_SPLAT_FIELD_ROTATION.rawValue))
    public static let opacity = SplatFields(rawValue: UInt32(GRACIA_SPLAT_FIELD_OPACITY.rawValue))
    public static let color = SplatFields(rawValue: UInt32(GRACIA_SPLAT_FIELD_COLOR.rawValue))
    public static let sh = SplatFields(rawValue: UInt32(GRACIA_SPLAT_FIELD_SH.rawValue))
}

/// Result of ``SplatsRenderer/readSplats(scene:fields:buffer:capacity:)``.
public struct SplatsRead: Sendable, Equatable {
    public var count: UInt64
    public var buffering: Bool
}

// MARK: - Renderer

public final class SplatsRenderer {
    private let raw: OpaquePointer
    private let context: GraciaContext

    /// Creates a renderer whose GPU splat capacity grows and stereo eye buffers promote automatically.
    public init(context: GraciaContext, legacyPipeline: Bool = false) throws {
        var desc = GraciaRendererDesc(legacyPipeline: legacyPipeline)
        guard let created = gracia_renderer_create(context.raw, &desc) else {
            throw GraciaError.rendererCreationFailed
        }
        self.raw = created
        self.context = context
    }

    deinit { gracia_renderer_destroy(raw) }

    /// Releases GPU splat, sort, and coarse-mesh buffers while keeping compiled pipelines warm.
    /// Pass a `commandBuffer` to retire them on the GPU without waiting, or `nil` to wait until idle first.
    public func releaseMemory(commandBuffer: (any MTLCommandBuffer)? = nil) {
        var cb = GraciaCommandBuffer()
        if let commandBuffer { cb.handle = Unmanaged.passUnretained(commandBuffer) }
        gracia_renderer_release_memory(raw, cb)
    }

    /// Encodes the sort/preprocess compute work into `request.commandBuffer` and returns the draw calls.
    /// Must be called with **no encoder open** on `commandBuffer`.
    public func render(_ request: RenderRequest) -> Frame {
        guard !request.scenes.isEmpty, let first = request.views.first else { return .empty }
        precondition(request.views.count <= 2, "at most two views (left/right eye)")
        let second = request.views.count > 1 ? request.views[1] : first

        let handles: [OpaquePointer?] = request.scenes.map(\.handle)
        var splatsPass = request.pass.raw
        var meshPass = request.mesh?.raw
        var cb = GraciaCommandBuffer()
        cb.handle = Unmanaged.passUnretained(request.commandBuffer)

        let out = handles.withUnsafeBufferPointer { scenePtrs in
            withOptionalPointer(&meshPass) { meshPtr in
                withUnsafePointer(to: &splatsPass) { splatsPtr in
                    var frame = GraciaFrameDesc(
                        scenes: scenePtrs.baseAddress,
                        sceneCount: UInt32(scenePtrs.count),
                        views: (first.raw, second.raw),
                        viewCount: UInt32(request.views.count),
                        targetWidth: request.targetWidth,
                        targetHeight: request.targetHeight,
                        splatsPass: splatsPtr,
                        meshPass: meshPtr,
                        commandBuffer: cb)
                    return gracia_renderer_render(self.raw, &frame)
                }
            }
        }
        return Frame(out)
    }

    /// Opens the render encoder for a frame's draw calls, applying what the SDK's chosen pipeline needs.
    public func makeRenderCommandEncoder(
        _ commandBuffer: any MTLCommandBuffer, descriptor: MTLRenderPassDescriptor,
        pass: SplatsPassDescriptor
    ) -> (any MTLRenderCommandEncoder)? {
        applyTileSettings(to: descriptor, for: pass)
        return commandBuffer.makeRenderCommandEncoder(descriptor: descriptor)
    }

    /// Applies the tile-shading geometry a depth-attachment pass needs; returns it, or `nil` otherwise.
    @discardableResult
    public func applyTileSettings(
        to descriptor: MTLRenderPassDescriptor, for pass: SplatsPassDescriptor
    ) -> MetalTileSettings? {
        guard let tile = metalTileSettings(for: pass) else { return nil }
        descriptor.tileWidth = Int(tile.width)
        descriptor.tileHeight = Int(tile.height)
        descriptor.imageblockSampleLength = Int(tile.imageblockSampleLength)
        return tile
    }

    /// `nil` when the pass has no depth attachment, and so no imageblock tile path.
    public func metalTileSettings(for pass: SplatsPassDescriptor) -> MetalTileSettings? {
        var splatsPass = pass.raw
        let s = gracia_renderer_metal_tile_settings(raw, &splatsPass)
        guard s.width > 0, s.height > 0 else { return nil }
        return MetalTileSettings(
            width: s.width, height: s.height, imageblockSampleLength: s.imageblockSampleLength)
    }

    /// Turns a named renderer feature on or off (reserved for future flags).
    public func setFlag(_ key: String, _ value: Bool) {
        key.withCString { gracia_renderer_set_flag(raw, $0, value) }
    }

    /// Valid keys: `opacity_threshold`.
    public func setFloat(_ key: String, _ value: Float) {
        key.withCString { gracia_renderer_set_float(raw, $0, value) }
    }

    /// Splats that survived culling in the last completed frame.
    public var visibleSplatsCount: UInt32 { gracia_renderer_visible_splats_count(raw) }

    public func requestPick(ndcX: Float, ndcY: Float) {
        gracia_renderer_request_pick(raw, ndcX, ndcY)
    }

    /// Index of the picked scene and its view-space depth, or `nil` when nothing was hit.
    public func readPickResult() -> (sceneIndex: Int, depth: Float)? {
        let pick = gracia_renderer_read_pick(raw)
        return pick.sceneIndex < 0 ? nil : (Int(pick.sceneIndex), pick.depth)
    }

    /// Writes world-space splats of a `.grv` scene at its active time into `buffer`.
    public func readSplats(
        scene: Scene, fields: SplatFields, buffer: (any MTLBuffer)?, capacity: UInt64
    ) -> SplatsRead {
        var buf = GraciaBuffer()
        if let buffer { buf.handle = Unmanaged.passUnretained(buffer) }
        var desc = GraciaReadSplatsDesc(
            scene: scene.handle, fields: fields.rawValue, records: buf, capacity: capacity)
        let out = gracia_renderer_read_splats(raw, &desc)
        return SplatsRead(count: out.count, buffering: out.buffering)
    }
}

// MARK: - Depth resolver

/// Draw calls produced by ``DepthResolver``. Hold until the command buffer completes, as with ``Frame``.
public final class DepthResolveFrame: @unchecked Sendable {
    public let color: PassDrawCalls
    public let depth: PassDrawCalls

    fileprivate init(_ raw: GraciaDepthResolveDrawCalls) {
        color = PassDrawCalls(raw.color)
        depth = PassDrawCalls(raw.depth)
    }

    fileprivate static let empty = DepthResolveFrame(GraciaDepthResolveDrawCalls())
}

/// Optional resolver that converts the SDK's auxiliary `RG16F` splat depth pass (`Frame.depth`) into
/// projected device depth or linearized colour depth. One resolver handles mono, multipass (one or
/// two eyes), multiview, and multilayer passes.
public final class DepthResolver {
    private let raw: OpaquePointer
    private let context: GraciaContext

    public init(context: GraciaContext) throws {
        guard let created = gracia_depth_resolver_create(context.raw) else {
            throw GraciaError.depthResolverCreationFailed
        }
        self.raw = created
        self.context = context
    }

    deinit { gracia_depth_resolver_destroy(raw) }

    public func render(
        depthDrawCall: DrawCalls?, width: UInt32, height: UInt32,
        projection: simd_float4x4, colorFormat: ColorFormat? = nil,
        depthFormat: DepthFormat = .d32Float, linearizeColor: Bool = false,
        commandBuffer: any MTLCommandBuffer
    ) -> DepthResolveFrame {
        render(
            depthDrawCalls: [depthDrawCall], stereo: .multipass, width: width, height: height,
            projections: [projection], colorFormat: colorFormat, depthFormat: depthFormat,
            linearizeColor: linearizeColor, commandBuffer: commandBuffer)
    }

    public func render(
        depthPass: PassDrawCalls, width: UInt32, height: UInt32,
        projections: [simd_float4x4], colorFormat: ColorFormat? = nil,
        depthFormat: DepthFormat = .d32Float, linearizeColor: Bool = false,
        commandBuffer: any MTLCommandBuffer
    ) -> DepthResolveFrame {
        render(
            depthDrawCalls: depthPass.views, stereo: depthPass.stereo, width: width, height: height,
            projections: projections, colorFormat: colorFormat, depthFormat: depthFormat,
            linearizeColor: linearizeColor, commandBuffer: commandBuffer)
    }

    private func render(
        depthDrawCalls: [DrawCalls?], stereo: StereoMode, width: UInt32, height: UInt32,
        projections: [simd_float4x4], colorFormat: ColorFormat?, depthFormat: DepthFormat,
        linearizeColor: Bool, commandBuffer: any MTLCommandBuffer
    ) -> DepthResolveFrame {
        guard !depthDrawCalls.isEmpty, let firstProj = projections.first else { return .empty }
        let viewCount = min(depthDrawCalls.count, min(projections.count, 2))
        let secondProj = projections.count > 1 ? projections[1] : firstProj

        var cb = GraciaCommandBuffer()
        cb.handle = Unmanaged.passUnretained(commandBuffer)

        var desc = GraciaDepthResolveDesc(
            views: (depthDrawCalls[0]?.raw, viewCount > 1 ? depthDrawCalls[1]?.raw : nil),
            viewCount: UInt32(viewCount),
            stereoMode: stereo.raw,
            width: width,
            height: height,
            projections: (firstProj.cTuple, secondProj.cTuple),
            colorFormat: colorFormat?.raw ?? GRACIA_COLOR_FORMAT_UNDEFINED,
            depthFormat: depthFormat.raw,
            linearizeColor: linearizeColor,
            commandBuffer: cb)
        return DepthResolveFrame(gracia_depth_resolver_render(raw, &desc))
    }
}

/// Passes a pointer to `value`, or NULL when it is nil.
private func withOptionalPointer<T, R>(_ value: inout T?, _ body: (UnsafePointer<T>?) -> R) -> R {
    guard value != nil else { return body(nil) }
    return withUnsafePointer(to: &value!) { body($0) }
}
