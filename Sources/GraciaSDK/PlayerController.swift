//
//  Shared frame-in-flight ring and scene playback clock for Metal hosts across macOS, iOS,
//  visionOS, and RealityKit.
//

import Foundation
import Metal

/// Bounds submitted GPU frames (default 3) and releases draw-call handles on the owning thread once
/// their command buffer retires.
public final class FrameRing: @unchecked Sendable {
    private let maxInFlight: Int
    private let budget: DispatchSemaphore
    private var slots: [[Frame]]
    private var nextSlot = 0

    public init(maxInFlight: Int = 3) {
        self.maxInFlight = max(1, maxInFlight)
        self.budget = DispatchSemaphore(value: self.maxInFlight)
        self.slots = [[Frame]](repeating: [], count: self.maxInFlight)
    }

    /// Waits for a free ring slot; returns false if `timeout` elapses first.
    public func acquire(timeout: DispatchTime? = nil) -> Bool {
        if let timeout { return budget.wait(timeout: timeout) == .success }
        budget.wait()
        return true
    }

    /// Releases a slot acquired without committing a command buffer.
    public func release() { budget.signal() }

    /// Retains `frames` in the current slot and signals the ring when `commandBuffer` completes.
    public func commit(_ frames: [Frame], on commandBuffer: any MTLCommandBuffer) {
        slots[nextSlot] = frames
        nextSlot = (nextSlot + 1) % maxInFlight
        let sem = budget
        commandBuffer.addCompletedHandler { _ in sem.signal() }
    }

    /// Runs `body` with zero frames in flight, draining `context` and freeing retained handles first.
    public func drain<T>(context: GraciaContext?, _ body: () throws -> T) rethrows -> T {
        for _ in 0..<maxInFlight { budget.wait() }
        defer { for _ in 0..<maxInFlight { budget.signal() } }
        context?.waitUntilIdle()
        slots = [[Frame]](repeating: [], count: maxInFlight)
        nextSlot = 0
        return try body()
    }
}

/// Drives 4DGS playback, buffering stalls, audio speed, async 3DGS pumping, and one-shot settle detection.
public struct PlaybackClock: Sendable {
    public var isPlaying: Bool = true
    public var speed: Double = 1 {
        didSet { speed = min(max(speed, 0), 8) }
    }
    public private(set) var playhead: Double = 0
    public private(set) var isReady: Bool = true
    public private(set) var isBuffering: Bool = false
    public private(set) var hasSettled: Bool = true

    public init() {}

    public mutating func reset(for group: SceneGroup?) {
        playhead = 0
        isBuffering = false
        isReady = group?.isSettled ?? true
        hasSettled = group?.isSettled ?? true
        if let group, group.duration > 0 { group.setPlaybackRange(0...group.duration) }
    }

    public mutating func seek(to time: Double, duration: Double) {
        guard duration > 0 else { return }
        // Back off 1 ms from exclusive duration upper bound.
        playhead = min(max(0, time), max(0, duration - 0.001))
        isReady = false
    }

    /// Pumps async 3DGS loading and advances 4DGS playback. Returns true on the frame `group` settles.
    @discardableResult
    public mutating func advance(dt: Double, group: SceneGroup?) -> Bool {
        guard let group else { return false }
        if group.hasDynamic {
            let moves = isPlaying && !isBuffering && isReady && group.duration > 0
            if moves {
                playhead += dt * speed
                if playhead >= group.duration { playhead = 0 }
            }
            group.setTime(playhead)
            group.setSpeed(moves ? speed : 0)
        }
        isReady = group.pump()

        if !hasSettled, group.isSettled {
            hasSettled = true
            if group.duration > 0 { group.setPlaybackRange(0...group.duration) }
            return true
        }
        return false
    }

    public mutating func recordBuffering(frames: [Frame]) {
        isBuffering = !isReady || frames.contains(where: \.buffering)
    }

    public func needsContinuousFrames(for group: SceneGroup?) -> Bool {
        guard let group, !group.scenes.contains(where: { $0.status != .ok }) else { return false }
        return !isReady || isBuffering || !hasSettled || (group.hasDynamic && isPlaying)
    }
}
