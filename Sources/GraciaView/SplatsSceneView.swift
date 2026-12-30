#if os(macOS) || os(iOS)

//
//  Cross-platform MTKView (macOS and iOS) that plays Gracia scenes.
//

import CoreGraphics
import Foundation
import GraciaSDK
import Metal
import MetalKit
import simd

#if os(macOS)
import AppKit
import ImageIO
import UniformTypeIdentifiers
#else
import UIKit
#endif

/// How several scenes share the viewport.
public enum SceneLayout: String, Sendable, CaseIterable {
    case mix
    case split
}

/// Telemetry published once per rendered frame for HUD and transport controls.
public struct PlayerStatus: Sendable {
    public var sceneNames: [String]
    public var layout: SceneLayout
    public var visibleSplats: UInt32
    public var visibleSplatsPerScene: [UInt32]
    public var splatsCount: UInt32
    public var fps: Double
    public var hasDynamic: Bool
    public var isPlaying: Bool
    public var isBuffering: Bool
    public var playhead: Double
    public var duration: Double
    public var gpuBytes: UInt64
}

#if os(macOS)
/// Positional macOS virtual key codes (`kVK_ANSI_*`), layout-independent.
public enum KeyCode {
    public static let a: UInt16 = 0
    public static let s: UInt16 = 1
    public static let d: UInt16 = 2
    public static let f: UInt16 = 3
    public static let c: UInt16 = 8
    public static let b: UInt16 = 11
    public static let q: UInt16 = 12
    public static let w: UInt16 = 13
    public static let e: UInt16 = 14
    public static let r: UInt16 = 15
    public static let zero: UInt16 = 29
    public static let m: UInt16 = 46
    public static let space: UInt16 = 49

    static func cameraKey(for keyCode: UInt16) -> CameraKey? {
        switch keyCode {
        case w: .w
        case a: .a
        case s: .s
        case d: .d
        case r: .r
        case f: .f
        case q: .q
        case e: .e
        default: nil
        }
    }
}

public enum SnapshotError: Error, CustomStringConvertible, Sendable {
    case nothingCaptured
    case encodingFailed

    public var description: String {
        switch self {
        case .nothingCaptured: "no frame was captured"
        case .encodingFailed: "could not encode the snapshot"
        }
    }
}
#endif

public final class SplatsSceneView: MTKView, MTKViewDelegate {
    private enum RenderMode { case continuous, onDemand }

    private let pass = SplatsPassDescriptor.viewer
    private let ring = FrameRing()
    private var clock = PlaybackClock()

    public let context: GraciaContext
    public let camera: SceneCamera
    public let input: CameraInput
    public let commandQueue: any MTLCommandQueue

    public private(set) var group: SceneGroup?
    public private(set) var sceneLayout: SceneLayout = .mix
    public var maxFrameTime: CFTimeInterval = 0.25

    public var isPlaying: Bool {
        get { clock.isPlaying }
        set { clock.isPlaying = newValue; requestFrame() }
    }

    public var playbackSpeed: Double {
        get { clock.speed }
        set { clock.speed = newValue }
    }

    public var playhead: Double { clock.playhead }
    public var isBuffering: Bool { clock.isBuffering }
    public var duration: Double { group?.duration ?? 0 }
    public var hasDynamic: Bool { group?.hasDynamic ?? false }
    public var hasScenes: Bool { !(group?.isEmpty ?? true) }
    public var modelMatrix: simd_float4x4 { model }

    public var onSceneLoaded: (([URL]) -> Void)?
    public var onError: ((any Error) -> Void)?
    public var onStatus: ((PlayerStatus) -> Void)?

    private var renderers: [SplatsRenderer] = []
    private var model = matrix_identity_float4x4
    private var modelApplied = false
    private var autoFrames = true
    private var hasContent = false
    private var renderMode: RenderMode = .onDemand {
        didSet { if renderMode != oldValue { applyRenderState() } }
    }
    private var lastTimestamp: CFTimeInterval = 0
    private var smoothedDt: CFTimeInterval = 1.0 / 60
    private var smoothedFPS: Double = 0
    private var appActive = false
    private var suspended = false
    private var cameraMoving = false
    private nonisolated(unsafe) var observers: [NSObjectProtocol] = []

    #if os(macOS)
    public var droppedFilesLayout: SceneLayout = .split
    public var acceptsDroppedFiles = true {
        didSet { registerForDraggedTypes(acceptsDroppedFiles ? [.fileURL] : []) }
    }
    public var ignoresWindowActivation = false {
        didSet { refreshWindowState() }
    }
    public var onWindowActiveChanged: ((Bool) -> Void)?
    public var onCommandKey: ((UInt16) -> Bool)?

    private let split = SplitLayout()
    private var draggingDivider: Int?
    private var showsDividers = false { didSet { layOutDividers() } }
    private var dividerLayers: [CALayer] = []
    private var playingBeforeDeactivation: Bool?
    private var snapshot: PendingSnapshot?
    #else
    private var interacting = false
    private var activeGestures = 0
    private var dragTouchCount = 0
    private var lastPinchScale: Float = 1
    #endif

    public init(device: any MTLDevice, audio: AudioOutput = .device) throws {
        guard let queue = device.makeCommandQueue() else {
            throw GraciaError.contextCreationFailed
        }
        self.commandQueue = queue
        context = try GraciaContext(device: device, commandQueue: queue, audio: audio)
        camera = SceneCamera()
        input = CameraInput(sceneCamera: camera)
        super.init(frame: .zero, device: device)

        delegate = self
        colorPixelFormat = pass.metalColorPixelFormat
        depthStencilPixelFormat = pass.metalDepthPixelFormat
        sampleCount = Int(pass.sampleCount)
        clearDepth = pass.clearDepth
        clearColor = MTLClearColor(red: 0, green: 0, blue: 0, alpha: 1)
        camera.reverseZ = pass.usesReverseZ
        isPaused = true
        enableSetNeedsDisplay = true

        #if os(macOS)
        registerForDraggedTypes([.fileURL])
        #else
        isOpaque = true
        appActive = true
        addGestures()
        installIOSObservers()
        #endif
    }

    @available(*, unavailable)
    public required init(coder: NSCoder) { fatalError("unavailable") }

    isolated deinit {
        observers.forEach(NotificationCenter.default.removeObserver)
        ring.drain(context: context) {
            group = nil
            renderers = []
        }
    }

    // MARK: - Loading

    /// Loads one or more local files by extension. A single file always uses `.mix`.
    public func load(urls: [URL], layout: SceneLayout = .mix) throws {
        guard !urls.isEmpty else { return }
        try load(sources: try urls.map { try SceneSource.file($0) }, layout: layout)
    }

    /// Opens an HTTP(S) `.grv` or `.mint` stream.
    public func load(streamURL: String, head: Data? = nil, token: String? = nil) throws {
        try load(.stream(streamURL, head: head, token: token))
    }

    public func load(_ source: SceneSource) throws {
        try load(sources: [source], layout: .mix)
    }

    public func load(sources: [SceneSource], layout: SceneLayout = .mix) throws {
        guard !sources.isEmpty else { return }
        try load(scenes: sources.map { try Scene(context: context, source: $0) }, layout: layout)
    }

    public func load(scenes: [Scene], layout: SceneLayout = .mix) throws {
        guard !scenes.isEmpty else { return }
        let nextLayout: SceneLayout = scenes.count > 1 ? layout : .mix
        let nextGroup = SceneGroup(scenes)
        try ring.drain(context: context) {
            group = nextGroup
            sceneLayout = nextLayout
            try ensureRenderers(count: nextLayout == .split ? scenes.count : 1)
        }

        clock.reset(for: nextGroup)
        model = matrix_identity_float4x4
        modelApplied = false
        camera.aspect = aspect
        autoFrames = true
        reframe()

        #if os(macOS)
        split.reset(paneCount: nextLayout == .split ? scenes.count : 0)
        window?.invalidateCursorRects(for: self)
        #endif

        hasContent = true
        updateRenderMode()
        applyRenderState()
        onSceneLoaded?(scenes.map(\.url))
    }

    public func seek(to time: Double) {
        guard let group else { return }
        clock.seek(to: time, duration: group.duration)
        requestFrame()
    }

    public func setSceneTransform(_ matrix: simd_float4x4) {
        model = matrix
        modelApplied = false
        reframe()
        requestFrame()
    }

    public func place(eye: SIMD3<Float>, forward: SIMD3<Float>) {
        autoFrames = false
        camera.place(eye: eye, forward: forward)
        requestFrame()
    }

    public func reframe() {
        guard let group else { return }
        let full = group.boundingBox
        let pivot = group.pivot.map { model.transform(point: $0) }
        if full.isValid {
            let subject = group.portalBBox ?? (group.adaptiveBBox.isValid ? group.adaptiveBBox : full)
            camera.frame(
                bounds: worldBounds(of: full, model: model),
                adaptive: worldBounds(of: subject, model: model),
                pivot: pivot,
                reposition: autoFrames)
        } else {
            camera.frame(bounds: full, pivot: pivot)
        }
        if autoFrames, let viewpoint = group.viewpoints.display {
            let start = worldPose(of: viewpoint, model: model)
            camera.place(eye: start.position, orientation: start.rotation)
            camera.reset()
        }
    }

    public func resetFraming() {
        camera.reset()
        requestFrame()
    }

    public func setLayout(_ layout: SceneLayout) throws {
        guard let group, group.scenes.count > 1, layout != sceneLayout else { return }
        try ring.drain(context: context) {
            sceneLayout = layout
            try ensureRenderers(count: layout == .split ? group.scenes.count : 1)
        }
        #if os(macOS)
        split.reset(paneCount: layout == .split ? group.scenes.count : 0)
        window?.invalidateCursorRects(for: self)
        #endif
        requestFrame()
    }

    public func toggleLayout() throws { try setLayout(sceneLayout == .mix ? .split : .mix) }

    public func setSceneFlag(_ key: String, _ value: Bool) {
        group?.setFlag(key, value)
        requestFrame()
    }

    public var visibleSplatsCount: UInt32 {
        renderers.reduce(0) { $0 &+ $1.visibleSplatsCount }
    }

    public func requestFrame() {
        guard !suspended, effectiveRenderMode == .onDemand, hasContent else { return }
        #if os(macOS)
        needsDisplay = true
        #else
        setNeedsDisplay()
        #endif
    }

    public func suspend() {
        suspended = true
        group?.setSpeed(0)
        applyRenderState()
    }

    public func resume() {
        suspended = false
        lastTimestamp = 0
        applyRenderState()
    }

    private func ensureRenderers(count: Int) throws {
        while renderers.count > count { renderers.removeLast() }
        while renderers.count < count {
            renderers.append(try SplatsRenderer(context: context))
        }
    }

    // MARK: - Pacing and frame loop

    private var effectiveRenderMode: RenderMode {
        #if os(macOS)
        snapshot != nil ? .continuous : renderMode
        #else
        renderMode
        #endif
    }

    private var aspect: Float {
        let size = drawableSize.height > 0 ? drawableSize : bounds.size
        return size.height > 0 ? Float(size.width / size.height) : 1
    }

    private func applyRenderState() {
        guard !suspended else {
            isPaused = true
            enableSetNeedsDisplay = false
            return
        }
        switch effectiveRenderMode {
        case .continuous:
            let run = hasContent && appActive
            isPaused = !run
            enableSetNeedsDisplay = !run
        case .onDemand:
            isPaused = true
            enableSetNeedsDisplay = true
            if hasContent {
                #if os(macOS)
                needsDisplay = true
                #else
                setNeedsDisplay()
                #endif
            }
        }
    }

    private func updateRenderMode() {
        let needsFrames = clock.needsContinuousFrames(for: group)
        #if os(iOS)
        renderMode = (needsFrames || interacting || cameraMoving) ? .continuous : .onDemand
        #else
        renderMode = needsFrames ? .continuous : .onDemand
        #endif
    }

    public func mtkView(_ view: MTKView, drawableSizeWillChange size: CGSize) {
        camera.aspect = aspect
        input.viewHeightChanged(Float(bounds.height))
    }

    public func draw(in view: MTKView) {
        autoreleasepool { drawFrame() }
    }

    private func drawFrame() {
        let now = CACurrentMediaTime()
        let nominal = preferredFramesPerSecond > 0 ? 1.0 / Double(preferredFramesPerSecond) : 1.0 / 60
        let dt: Double
        if lastTimestamp == 0 {
            smoothedDt = nominal
            dt = nominal
        } else {
            let raw = min(now - lastTimestamp, maxFrameTime)
            smoothedDt += (raw - smoothedDt) * 0.2
            #if os(iOS)
            dt = smoothedDt
            #else
            dt = raw
            #endif
        }
        lastTimestamp = now
        if dt > 0 { smoothedFPS += (1 / dt - smoothedFPS) * 0.1 }

        _ = ring.acquire()
        var committed = false
        defer { if !committed { ring.release() } }

        guard let drawable = currentDrawable,
            let descriptor = currentRenderPassDescriptor,
            let commandBuffer = commandQueue.makeCommandBuffer()
        else { return }

        if clock.advance(dt: dt, group: group) { reframe() }
        cameraMoving = camera.update(dt: Float(dt))
        updateRenderMode()
        if cameraMoving { requestFrame() }

        let size = CGSize(width: drawable.texture.width, height: drawable.texture.height)
        let frames = encodeScenes(commandBuffer: commandBuffer, size: size)
        clock.recordBuffering(frames: frames)

        if let encoder = makeEncoder(commandBuffer, descriptor: descriptor) {
            execute(frames, in: encoder, size: size)
            encoder.endEncoding()
        }

        #if os(macOS)
        finishSnapshot(from: drawable.texture, in: commandBuffer)
        #endif

        ring.commit(frames, on: commandBuffer)
        committed = true
        #if os(iOS)
        commandBuffer.present(drawable, afterMinimumDuration: nominal)
        #else
        commandBuffer.present(drawable)
        #endif
        commandBuffer.commit()

        publishStatus()
        updateRenderMode()
    }

    private func encodeScenes(commandBuffer: any MTLCommandBuffer, size: CGSize) -> [Frame] {
        guard let group, !group.isEmpty, camera.isFramed else { return [] }
        if !modelApplied {
            group.setTransform(model)
            modelApplied = true
        }
        let view3D = camera.renderView(aspect: aspect, viewHeightPoints: Float(bounds.height))
        context.setListener(cameraToWorld: view3D.cameraToWorld)
        let w = UInt32(max(size.width, 1))
        let h = UInt32(max(size.height, 1))

        func render(_ r: SplatsRenderer, _ scenes: [Scene]) -> Frame {
            r.render(RenderRequest(
                scenes: scenes, view: view3D, targetWidth: w, targetHeight: h,
                pass: pass, commandBuffer: commandBuffer))
        }

        if sceneLayout == .split, renderers.count == group.scenes.count {
            return zip(renderers, group.scenes).map { render($0, [$1]) }
        }
        guard let renderer = renderers.first else { return [] }
        let frame = render(renderer, group.scenes)
        if let follow = group.portalFollow { camera.follow(follow) }
        return [frame]
    }

    private func execute(
        _ frames: [Frame], in encoder: any MTLRenderCommandEncoder, size: CGSize
    ) {
        #if os(macOS)
        if sceneLayout == .split, frames.count > 1 {
            let rects = split.scissorRects(width: Int(size.width), height: Int(size.height))
            for (frame, rect) in zip(frames, rects) where rect.width > 0 {
                encoder.setScissorRect(rect)
                frame.color.primary?.execute(into: encoder)
            }
            return
        }
        #endif
        frames.first?.color.primary?.execute(into: encoder)
    }

    private func makeEncoder(
        _ commandBuffer: any MTLCommandBuffer, descriptor: MTLRenderPassDescriptor
    ) -> (any MTLRenderCommandEncoder)? {
        guard let renderer = renderers.first else {
            return commandBuffer.makeRenderCommandEncoder(descriptor: descriptor)
        }
        return renderer.makeRenderCommandEncoder(commandBuffer, descriptor: descriptor, pass: pass)
    }

    private func publishStatus() {
        guard let onStatus, let group else { return }
        onStatus(PlayerStatus(
            sceneNames: group.scenes.map(\.name),
            layout: sceneLayout,
            visibleSplats: visibleSplatsCount,
            visibleSplatsPerScene: renderers.map(\.visibleSplatsCount),
            splatsCount: group.splatsCount,
            fps: smoothedFPS,
            hasDynamic: group.hasDynamic,
            isPlaying: clock.isPlaying,
            isBuffering: clock.isBuffering,
            playhead: clock.playhead,
            duration: group.duration,
            gpuBytes: context.gpuAllocatedBytes))
    }

    // MARK: - macOS platform wiring

    #if os(macOS)
    public func snapshot(
        to url: URL, afterFrames frames: Int = 1,
        then completion: @escaping (Result<URL, any Error>) -> Void
    ) {
        framebufferOnly = false
        snapshot = PendingSnapshot(url: url, remainingFrames: max(1, frames), completion: completion)
        applyRenderState()
    }

    private func finishSnapshot(from texture: any MTLTexture, in commandBuffer: any MTLCommandBuffer) {
        guard let snapshot else { return }
        snapshot.encodeIfLastFrame(from: texture, in: commandBuffer)
        snapshot.remainingFrames -= 1
        if snapshot.remainingFrames <= 0 {
            self.snapshot = nil
            framebufferOnly = true
            commandBuffer.addCompletedHandler { _ in Task { @MainActor in snapshot.write() } }
            applyRenderState()
        }
    }

    private func matchDisplayRefreshRate() {
        if let rate = window?.screen?.maximumFramesPerSecond, rate > 0 {
            preferredFramesPerSecond = rate
        }
    }

    public override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        observers.forEach(NotificationCenter.default.removeObserver)
        observers.removeAll()
        guard let window else {
            appActive = false
            applyRenderState()
            return
        }
        let center = NotificationCenter.default
        let track = { [weak self] (name: Notification.Name, object: Any?) in
            self?.observers.append(center.addObserver(forName: name, object: object, queue: .main) { _ in
                MainActor.assumeIsolated { self?.refreshWindowState() }
            })
        }
        track(NSWindow.didBecomeKeyNotification, window)
        track(NSWindow.didResignKeyNotification, window)
        track(NSWindow.didChangeOcclusionStateNotification, window)
        track(NSWindow.didChangeScreenNotification, window)
        track(NSApplication.didHideNotification, nil)
        track(NSApplication.didUnhideNotification, nil)
        matchDisplayRefreshRate()
        refreshWindowState()
        window.makeFirstResponder(self)
    }

    private func refreshWindowState() {
        matchDisplayRefreshRate()
        let active = ignoresWindowActivation
            || (window?.isKeyWindow == true
                && window?.occlusionState.contains(.visible) == true
                && !NSApp.isHidden)
        guard active != appActive else { return }
        appActive = active
        input.releaseAllKeys()
        showsDividers = false
        if active {
            if let was = playingBeforeDeactivation {
                clock.isPlaying = was
                playingBeforeDeactivation = nil
            }
        } else {
            if playingBeforeDeactivation == nil {
                playingBeforeDeactivation = clock.isPlaying
                clock.isPlaying = false
            }
            group?.setSpeed(0)
        }
        updateRenderMode()
        applyRenderState()
        onWindowActiveChanged?(active)
    }

    public override var acceptsFirstResponder: Bool { true }

    public override func layout() {
        super.layout()
        input.viewHeightChanged(Float(bounds.height))
        window?.invalidateCursorRects(for: self)
        layOutDividers()
    }

    private func layOutDividers() {
        dividerLayers.forEach { $0.removeFromSuperlayer() }
        let xs = showsDividers ? split.dividerPositions(width: bounds.width) : []
        dividerLayers = xs.map { x in
            let line = CALayer()
            line.backgroundColor = NSColor.white.cgColor
            line.frame = CGRect(x: x - 1, y: 0, width: 2, height: bounds.height)
            layer?.addSublayer(line)
            return line
        }
    }

    public override func resetCursorRects() {
        super.resetCursorRects()
        for x in split.dividerPositions(width: bounds.width) {
            addCursorRect(
                NSRect(x: x - SplitLayout.dividerHitZone, y: 0,
                       width: SplitLayout.dividerHitZone * 2, height: bounds.height),
                cursor: .resizeLeftRight)
        }
    }

    private func point(_ event: NSEvent) -> SIMD2<Float> {
        let p = convert(event.locationInWindow, from: nil)
        return SIMD2(Float(p.x), Float(bounds.height - p.y))
    }

    private func modifiers(_ event: NSEvent) -> InputModifiers {
        var m = InputModifiers()
        if event.modifierFlags.contains(.shift) { m.insert(.shift) }
        if event.modifierFlags.contains(.option) { m.insert(.option) }
        if event.modifierFlags.contains(.command) { m.insert(.command) }
        return m
    }

    public override func mouseDown(with event: NSEvent) {
        let x = convert(event.locationInWindow, from: nil).x
        if split.isActive, let i = split.dividerIndex(nearX: x, width: bounds.width) {
            draggingDivider = i
            return
        }
        input.pointerDown(at: point(event), button: .primary, modifiers: modifiers(event))
    }

    public override func rightMouseDown(with event: NSEvent) {
        input.pointerDown(at: point(event), button: .secondary, modifiers: modifiers(event))
    }

    public override func mouseDragged(with event: NSEvent) {
        if let i = draggingDivider {
            split.drag(divider: i, dx: event.deltaX, width: bounds.width)
            window?.invalidateCursorRects(for: self)
            layOutDividers()
            requestFrame()
            return
        }
        input.pointerDragged(to: point(event))
        requestFrame()
    }

    public override func rightMouseDragged(with event: NSEvent) { mouseDragged(with: event) }

    public override func mouseUp(with event: NSEvent) {
        draggingDivider = nil
        input.pointerUp()
        requestFrame()
    }

    public override func rightMouseUp(with event: NSEvent) { mouseUp(with: event) }

    public override func scrollWheel(with event: NSEvent) {
        input.scroll(
            deltaX: Float(event.scrollingDeltaX), deltaY: Float(event.scrollingDeltaY),
            precise: event.hasPreciseScrollingDeltas, modifiers: modifiers(event))
        requestFrame()
    }

    public override func magnify(with event: NSEvent) {
        input.magnify(Float(event.magnification))
        requestFrame()
    }

    public override func keyDown(with event: NSEvent) {
        if event.keyCode == KeyCode.b { showsDividers = true; return }
        if let key = KeyCode.cameraKey(for: event.keyCode) {
            input.keyDown(key)
            requestFrame()
            return
        }
        if !event.isARepeat, onCommandKey?(event.keyCode) == true {
            requestFrame()
            return
        }
        super.keyDown(with: event)
    }

    public override func keyUp(with event: NSEvent) {
        if event.keyCode == KeyCode.b { showsDividers = false; return }
        if let key = KeyCode.cameraKey(for: event.keyCode) {
            input.keyUp(key)
            return
        }
        super.keyUp(with: event)
    }

    public override func flagsChanged(with event: NSEvent) {
        input.modifiersChanged(modifiers(event))
    }

    public override func resignFirstResponder() -> Bool {
        input.releaseAllKeys()
        return super.resignFirstResponder()
    }

    public override func draggingEntered(_ sender: any NSDraggingInfo) -> NSDragOperation {
        acceptsDroppedFiles && !droppedURLs(sender).isEmpty ? .copy : []
    }

    public override func performDragOperation(_ sender: any NSDraggingInfo) -> Bool {
        let urls = droppedURLs(sender)
        guard acceptsDroppedFiles, !urls.isEmpty else { return false }
        do {
            try load(urls: urls, layout: droppedFilesLayout)
        } catch {
            onError?(error)
        }
        return true
    }

    private func droppedURLs(_ sender: any NSDraggingInfo) -> [URL] {
        let urls = sender.draggingPasteboard.readObjects(forClasses: [NSURL.self]) as? [URL]
        return urls?.filter { Scene.supportedExtensions.contains($0.pathExtension.lowercased()) } ?? []
    }
    #endif

    // MARK: - iOS platform wiring

    #if os(iOS)
    private func installIOSObservers() {
        let center = NotificationCenter.default
        let track = { [weak self] (name: Notification.Name, active: Bool) in
            self?.observers.append(center.addObserver(forName: name, object: nil, queue: .main) { _ in
                MainActor.assumeIsolated {
                    self?.appActive = active
                    if !active { self?.group?.setSpeed(0) }
                    self?.applyRenderState()
                }
            })
        }
        track(UIApplication.didBecomeActiveNotification, true)
        track(UIApplication.willResignActiveNotification, false)
    }

    public override func didMoveToWindow() {
        super.didMoveToWindow()
        if let fps = window?.windowScene?.screen.maximumFramesPerSecond, fps > 0 {
            preferredFramesPerSecond = fps
        }
    }

    public override func layoutSubviews() {
        super.layoutSubviews()
        input.viewHeightChanged(Float(bounds.height))
    }

    private func addGestures() {
        let drag = UIPanGestureRecognizer(target: self, action: #selector(handleDrag))
        drag.minimumNumberOfTouches = 1
        drag.maximumNumberOfTouches = 2
        drag.delegate = self
        addGestureRecognizer(drag)

        let pinch = UIPinchGestureRecognizer(target: self, action: #selector(handlePinch))
        pinch.delegate = self
        addGestureRecognizer(pinch)

        let doubleTap = UITapGestureRecognizer(target: self, action: #selector(handleDoubleTap))
        doubleTap.numberOfTapsRequired = 2
        addGestureRecognizer(doubleTap)
    }

    private func touchPoint(_ g: UIGestureRecognizer) -> SIMD2<Float> {
        let p = g.location(in: self)
        return SIMD2(Float(p.x), Float(p.y))
    }

    private func beginInteraction() {
        activeGestures += 1
        guard activeGestures == 1 else { return }
        interacting = true
        lastTimestamp = 0
        updateRenderMode()
    }

    private func endInteraction() {
        activeGestures = max(0, activeGestures - 1)
        guard activeGestures == 0 else { return }
        interacting = false
        requestFrame()
    }

    @objc private func handleDrag(_ g: UIPanGestureRecognizer) {
        switch g.state {
        case .began:
            beginInteraction()
            dragTouchCount = g.numberOfTouches
            input.pointerDown(at: touchPoint(g), button: g.numberOfTouches >= 2 ? .secondary : .primary)
        case .changed:
            let touches = g.numberOfTouches
            if touches != dragTouchCount {
                dragTouchCount = touches
                input.pointerUp()
                input.pointerDown(at: touchPoint(g), button: touches >= 2 ? .secondary : .primary)
            } else {
                input.pointerDragged(to: touchPoint(g))
            }
        case .ended, .cancelled, .failed:
            input.pointerUp()
            dragTouchCount = 0
            endInteraction()
        default: break
        }
    }

    @objc private func handlePinch(_ g: UIPinchGestureRecognizer) {
        switch g.state {
        case .began:
            beginInteraction()
            lastPinchScale = 1
        case .changed:
            let s = Float(g.scale)
            let rel = s / lastPinchScale - 1
            lastPinchScale = s
            input.magnify(max(-0.4, min(0.4, rel)))
        case .ended, .cancelled, .failed:
            endInteraction()
        default: break
        }
    }

    @objc private func handleDoubleTap() { resetFraming() }
    #endif
}

#if os(iOS)
extension SplatsSceneView: UIGestureRecognizerDelegate {
    public func gestureRecognizer(
        _ gestureRecognizer: UIGestureRecognizer,
        shouldRecognizeSimultaneouslyWith other: UIGestureRecognizer
    ) -> Bool { true }
}
#endif

#if os(macOS)
@MainActor
private final class PendingSnapshot {
    let url: URL
    var remainingFrames: Int
    private let completion: (Result<URL, any Error>) -> Void
    private var texture: (any MTLTexture)?

    init(url: URL, remainingFrames: Int, completion: @escaping (Result<URL, any Error>) -> Void) {
        self.url = url
        self.remainingFrames = remainingFrames
        self.completion = completion
    }

    func encodeIfLastFrame(from drawable: any MTLTexture, in commandBuffer: any MTLCommandBuffer) {
        guard remainingFrames <= 1 else { return }
        if texture == nil {
            let d = MTLTextureDescriptor.texture2DDescriptor(
                pixelFormat: drawable.pixelFormat, width: drawable.width, height: drawable.height,
                mipmapped: false)
            d.usage = [.shaderRead]
            d.storageMode = .shared
            texture = drawable.device.makeTexture(descriptor: d)
        }
        guard let texture, let blit = commandBuffer.makeBlitCommandEncoder() else { return }
        blit.copy(from: drawable, to: texture)
        blit.endEncoding()
    }

    func write() {
        guard let texture else { return completion(.failure(SnapshotError.nothingCaptured)) }
        let w = texture.width, h = texture.height
        var bytes = [UInt8](repeating: 0, count: w * h * 4)
        bytes.withUnsafeMutableBytes {
            texture.getBytes($0.baseAddress!, bytesPerRow: w * 4, from: MTLRegionMake2D(0, 0, w, h), mipmapLevel: 0)
        }
        let info = CGBitmapInfo(rawValue: CGImageAlphaInfo.noneSkipLast.rawValue)
        guard let provider = CGDataProvider(data: Data(bytes) as CFData),
            let image = CGImage(
                width: w, height: h, bitsPerComponent: 8, bitsPerPixel: 32, bytesPerRow: w * 4,
                space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: info, provider: provider,
                decode: nil, shouldInterpolate: false, intent: .defaultIntent),
            let dst = CGImageDestinationCreateWithURL(url as CFURL, UTType.png.identifier as CFString, 1, nil)
        else { return completion(.failure(SnapshotError.encodingFailed)) }

        CGImageDestinationAddImage(dst, image, nil)
        guard CGImageDestinationFinalize(dst) else {
            return completion(.failure(SnapshotError.encodingFailed))
        }
        completion(.success(url))
    }
}
#endif

#endif  // os(macOS) || os(iOS)
