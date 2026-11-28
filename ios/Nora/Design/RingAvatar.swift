import Metal
import simd
import SceneKit
import SwiftUI

/// The settings button's face: a close-up chunk of *your* ring, in its finish,
/// cropped by the circle. Rendered once per finish/model offscreen with the same
/// geometry, materials and studio as the 3D viewer, then mirrored, rotated a little
/// differently each launch, and softened toward the rim with a progressive blur.
struct RingAvatar: View {
    let finish: RingFinish
    let model: RingModel
    var size: CGFloat = 40

    @Environment(\.colorScheme) private var scheme
    @State private var rendered: UIImage?
    /// A little variety: each launch frames the band at a slightly different angle.
    private static let roll = Double.random(in: 20...140)
    /// One render per finish/model/appearance per launch. Every tab has its own
    /// header (and avatar); without this each tab switch re-rendered SceneKit on the
    /// main thread and the switch stuttered.
    private static var cache: [String: UIImage] = [:]

    private var cacheKey: String { "\(finish.rawValue)-\(model.rawValue)-\(scheme == .dark ? "dark" : "light")" }

    var body: some View {
        let image = Self.cache[cacheKey] ?? rendered
        ZStack {
            Circle().fill(Palette.surfaceRaised)
            if let image {
                let base = Image(uiImage: image).resizable().interpolation(.high)
                    .scaleEffect(x: -1, y: 1)
                    .rotationEffect(.degrees(Self.roll))
                ZStack {
                    base
                    // Progressive edge blur: sharp centre, easing into a soft rim.
                    base.blur(radius: size * 0.06)
                        .mask(RadialGradient(stops: [.init(color: .clear, location: 0.55),
                                                     .init(color: .black.opacity(0.6), location: 0.82),
                                                     .init(color: .black, location: 1)],
                                             center: .center, startRadius: 0, endRadius: size / 2))
                }
                .transition(.opacity)
            }
        }
        .frame(width: size, height: size)
        .clipShape(Circle())
        .overlay(Circle().strokeBorder(Palette.hairline, lineWidth: 0.5))
        .task(id: cacheKey) {
            let key = cacheKey
            guard Self.cache[key] == nil else { return }
            // Let the screen's first frame go out before rendering.
            await Task.yield()
            guard !Task.isCancelled, Self.cache[key] == nil else { return }
            let bg = UIColor(Palette.surfaceRaised).resolvedColor(with: UITraitCollection(userInterfaceStyle: scheme == .dark ? .dark : .light))
            guard let snapshot = Ring3DScene.avatarSnapshot(finish: finish, model: model, background: bg, pixels: 240) else { return }
            Self.cache[key] = snapshot
            withAnimation(Motion.standard) { rendered = snapshot }
        }
        .accessibilityHidden(true)
    }
}

extension Ring3DScene {
    /// Off-screen close-up of the ring: zoomed in on the band so it crosses the frame.
    static func avatarSnapshot(finish: RingFinish, model: RingModel, background: UIColor, pixels: CGFloat) -> UIImage? {
        guard let device = MTLCreateSystemDefaultDevice() else { return nil }
        let scene = SCNScene()
        scene.background.contents = background
        scene.lightingEnvironment.contents = studioEnvironment()
        scene.lightingEnvironment.intensity = 1.2

        let ring = ringNode(shape: model, usSize: 9, finish: finish)
        ring.eulerAngles = SCNVector3(-0.55, 0, 0)
        apply(finish, to: ring, model: model)
        let spin = SCNNode()
        spin.eulerAngles = SCNVector3(0, 0.9, 0)
        spin.addChildNode(ring)
        scene.rootNode.addChildNode(spin)

        // Camera: the viewer's position, aimed off-centre at the band with a long lens.
        let zoom = 2.6, half = 15.0 * .pi / 180
        let cam = SIMD3<Double>(0, 0.9, 4.6)
        let fwd = simd_normalize(-cam)
        let right = simd_normalize(simd_cross(fwd, SIMD3(0, 1, 0)))
        let up = simd_cross(right, fwd)
        let f = zoom / tan(half)
        let dir = 0.55 * right + (-0.40) * up + f * fwd
        let target = cam + dir

        let cameraNode = SCNNode()
        cameraNode.camera = SCNCamera()
        cameraNode.camera?.fieldOfView = CGFloat(2 * atan(tan(half) / zoom) * 180 / .pi)
        cameraNode.camera?.wantsHDR = true
        cameraNode.position = SCNVector3(Float(cam.x), Float(cam.y), Float(cam.z))
        cameraNode.look(at: SCNVector3(Float(target.x), Float(target.y), Float(target.z)))
        scene.rootNode.addChildNode(cameraNode)

        let renderer = SCNRenderer(device: device, options: nil)
        renderer.scene = scene
        renderer.pointOfView = cameraNode
        return renderer.snapshot(atTime: 0, with: CGSize(width: pixels, height: pixels), antialiasingMode: .multisampling4X)
    }
}
