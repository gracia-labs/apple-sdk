import Testing
import simd

@testable import GraciaSDK

private func ~= (a: Float, b: Float) -> Bool { abs(a - b) < 1e-4 }
private func close(_ a: SIMD3<Float>, _ b: SIMD3<Float>, _ eps: Float = 1e-3) -> Bool {
    simd_length(a - b) < eps
}

private let axisX = SIMD3<Float>(1, 0, 0)
private let axisY = SIMD3<Float>(0, 1, 0)
private let axisZ = SIMD3<Float>(0, 0, 1)
private let axisForward = SIMD3<Float>(0, 0, -1)

private func settle(_ camera: SceneCamera) {
    for _ in 0..<200 { camera.update(dt: 1.0 / 60) }
}

@Suite("Camera framing and input")
struct CameraTests {
    @Test func fitFramesTheWholeBoxIntoTheFrustum() {
        let camera = SceneCamera()
        camera.aspect = 16.0 / 9
        let bbox = BoundingBox(min: SIMD3(-1, -2, -3), max: SIMD3(4, 5, 6))
        camera.frame(bounds: bbox)
        #expect(camera.isFramed)

        let view = camera.renderView(aspect: 16.0 / 9, viewHeightPoints: 800)
        let vp = view.projection * simd_inverse(view.cameraToWorld)
        for i in 0..<8 {
            let corner = SIMD3<Float>(
                i & 1 == 0 ? bbox.min.x : bbox.max.x,
                i & 2 == 0 ? bbox.min.y : bbox.max.y,
                i & 4 == 0 ? bbox.min.z : bbox.max.z)
            let clip = vp * SIMD4(corner, 1)
            #expect(clip.w > 0)
            let ndc = SIMD3(clip.x, clip.y, clip.z) / clip.w
            #expect(abs(ndc.x) <= 1 && abs(ndc.y) <= 1)
            #expect(ndc.z >= 0 && ndc.z <= 1)
        }
    }

    @Test func resetRestoresPlacedRoll() {
        let camera = SceneCamera()
        camera.frame(bounds: BoundingBox(min: SIMD3(-1, -1, -1), max: SIMD3(1, 1, 1)))
        let eye = SIMD3<Float>(0.5, 1, 4)
        let turn = simd_quatf(angle: 0.4, axis: simd_normalize(SIMD3(0.2, 1, 0.3)))
        camera.place(eye: eye, orientation: turn)

        camera.addRotation(dx: 200, dy: 90)
        settle(camera)
        camera.reset()

        let snap = camera.view()
        #expect(close(snap.pose.position, eye, 1e-4))
        #expect(close(snap.pose.rotation.act(axisY), turn.act(axisY), 1e-4))
        #expect(close(snap.pose.rotation.act(axisForward), turn.act(axisForward), 1e-4))
    }

    @Test func worldPoseFollowsSceneTransform() {
        let pose = Pose(position: SIMD3(1, 2, 3), rotation: simd_quatf(angle: 0.3, axis: axisX))
        let rotation = simd_quatf(angle: .pi / 2, axis: axisY)
        let model = simd_float4x4(translation: SIMD3(10, 0, 0), rotation: rotation, scale: SIMD3(repeating: 2))

        let world = worldPose(of: pose, model: model)
        #expect(close(world.position, model.transform(point: pose.position), 1e-4))
        #expect(close(world.rotation.act(axisForward), (rotation * pose.rotation).act(axisForward), 1e-4))
    }

    @Test func turnsAboutPivot() {
        let camera = SceneCamera()
        let pivot = SIMD3<Float>(0.5, -0.25, 0.75)
        camera.frame(bounds: BoundingBox(min: SIMD3(-1, -1, -1), max: SIMD3(1, 1, 1)), pivot: pivot)
        let framed = camera.pose.position
        let distance = simd_length(framed - pivot)

        camera.addRotation(dx: 200, dy: 90)
        settle(camera)
        let moved = camera.pose.position
        #expect(!close(moved, framed, 1e-2))
        #expect(abs(simd_length(moved - pivot) - distance) < 1e-3 * distance)
    }

    @Test func invalidBoundsUnframes() {
        let camera = SceneCamera()
        camera.frame(bounds: .empty)
        #expect(!camera.isFramed)
    }

    @Test func reverseZSnapshotMatchesProjection() {
        let camera = SceneCamera()
        camera.reverseZ = SplatsPassDescriptor.viewer.usesReverseZ
        let snap = camera.view(aspect: 1, viewHeight: 100)
        let atNear = snap.projection * SIMD4<Float>(0, 0, -snap.nearPlane, 1)
        #expect(atNear.z / atNear.w ~= 1)
    }

    @Test func inputKeysAndPointerMoveCamera() {
        let camera = SceneCamera()
        let input = CameraInput(sceneCamera: camera)
        camera.frame(bounds: BoundingBox(min: SIMD3(repeating: -1), max: SIMD3(repeating: 1)))
        input.viewHeightChanged(800)

        let start = camera.pose.position
        input.keyDown(.w)
        for _ in 0..<60 { camera.update(dt: 1.0 / 60) }
        #expect(simd_length(camera.pose.position - start) > 0.1)

        input.modifiersChanged([.command])
        let stopped = camera.pose.position
        for _ in 0..<30 { camera.update(dt: 1.0 / 60) }
        #expect(close(camera.pose.position, stopped, 1e-4))

        camera.reset()
        let beforeDrag = camera.pose.position
        input.pointerDown(at: SIMD2(400, 400))
        input.pointerDragged(to: SIMD2(500, 400))
        input.pointerUp()
        settle(camera)
        #expect(!close(camera.pose.position, beforeDrag, 1e-2))
    }

    @Test func freeLookRotatesInPlace() {
        let camera = SceneCamera()
        let input = CameraInput(sceneCamera: camera)
        camera.frame(bounds: BoundingBox(min: SIMD3(repeating: -1), max: SIMD3(repeating: 1)))
        input.viewHeightChanged(800)
        camera.freeLook = true
        let eye = camera.pose.position
        let back = camera.pose.rotation.act(axisZ)

        input.pointerDown(at: SIMD2(400, 400))
        input.pointerDragged(to: SIMD2(500, 350))
        input.pointerUp()
        settle(camera)

        #expect(close(camera.pose.position, eye, 1e-4))
        #expect(!close(camera.pose.rotation.act(axisZ), back, 1e-2))
    }

    @Test func randomGesturesKeepCameraFinite() {
        var state: UInt64 = 0xF00D &* 2_862_933_555_777_941_757 &+ 3_037_000_493
        func next() -> Float {
            state = state &* 6_364_136_223_846_793_005 &+ 1_442_695_040_888_963_407
            return Float(state >> 40) / Float(1 << 24)
        }
        let camera = SceneCamera()
        let input = CameraInput(sceneCamera: camera)
        input.viewHeightChanged(800)
        camera.aspect = 16.0 / 9
        camera.frame(bounds: BoundingBox(min: SIMD3(-10, -10, -10), max: SIMD3(10, 10, 10)))
        let keys: [CameraKey] = [.w, .a, .s, .d, .r, .f]

        for _ in 0..<1000 {
            switch Int(next() * 6) {
            case 0: input.pointerDown(at: SIMD2(next() * 800, next() * 800))
            case 1: input.pointerDragged(to: SIMD2((next() * 2 - 1) * 4000, (next() * 2 - 1) * 4000))
            case 2: input.scroll(deltaY: (next() * 2 - 1) * 2000, precise: next() < 0.5)
            case 3: input.magnify((next() * 2 - 1) * 0.9)
            case 4: input.keyDown(keys[Int(next() * Float(keys.count)) % keys.count])
            default: input.releaseAllKeys()
            }
            camera.update(dt: 1.0 / 60)
            let snap = camera.view(aspect: 16.0 / 9, viewHeight: 800)
            let p = snap.pose.position
            #expect(p.x.isFinite && p.y.isFinite && p.z.isFinite)
        }

        input.releaseAllKeys()
        camera.reset()
        #expect(simd_length(camera.pose.position) < 200)
    }
}
