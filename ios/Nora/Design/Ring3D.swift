import SceneKit
import SwiftUI
import UIKit

/// Ring hardware Nora can draw, with each model's published dimensions. The
/// geometry is generated from these numbers (true millimetres), so proportions
/// match the real thing; the meshes themselves are Nora's own.
nonisolated enum RingModel: String, CaseIterable, Identifiable, Sendable {
    case gen3
    case ring4
    case ring4Ceramic
    case ring5

    var id: String { rawValue }

    var name: String {
        switch self {
        case .gen3: "Gen3"
        case .ring4: "Ring 4"
        case .ring4Ceramic: "Ring 4 Ceramic"
        case .ring5: "Ring 5"
        }
    }

    /// Band width (finger-axis), mm.
    var widthMM: Double {
        switch self {
        case .ring5: 6.09
        default: 7.90
        }
    }

    /// Wall thickness, mm.
    var thicknessMM: Double {
        switch self {
        case .gen3: 2.55
        case .ring4: 2.88
        case .ring4Ceramic: 3.51
        case .ring5: 2.28
        }
    }

    /// Gen3 has a flat top face; later models are uniformly round.
    var hasFlatTop: Bool { self == .gen3 }

    /// Edge rounding as a fraction of thickness (ceramic is softer-edged).
    var edgeRounding: Double { self == .ring4Ceramic ? 0.42 : 0.32 }

    var sizes: ClosedRange<Int> { self == .ring4 || self == .ring4Ceramic ? 4...15 : 6...13 }

    /// Inner diameter for a US ring size (ISO 8653 linear fit), mm.
    static func innerDiameterMM(usSize: Int) -> Double { 11.63 + 0.8128 * Double(usSize) }
}

/// A real-time 3D ring: an annulus extruded to band width with chamfered edges,
/// shaded with physically based metal in the chosen finish and lit by a generated
/// studio environment so the reflections read as polished (or matte) metal.
/// Drag to spin; it idles with a slow turn (paused under Reduce Motion).
struct Ring3DView: UIViewRepresentable {
    var finish: RingFinish
    var shape: RingModel = .ring4
    var usSize: Int = 9
    var interactive = true
    /// Bump to reload after the user imports or removes a custom model.
    var modelRevision = 0
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    func makeUIView(context: Context) -> SCNView {
        let view = SCNView()
        view.backgroundColor = .clear
        view.antialiasingMode = .multisampling4X
        view.preferredFramesPerSecond = 60
        view.isUserInteractionEnabled = interactive
        let scene = Ring3DScene.make()
        view.scene = scene
        view.pointOfView = scene.rootNode.childNode(withName: "camera", recursively: false)
        context.coordinator.install(on: view)
        update(view, coordinator: context.coordinator)
        return view
    }

    func updateUIView(_ view: SCNView, context: Context) {
        update(view, coordinator: context.coordinator)
    }

    private func update(_ view: SCNView, coordinator: Coordinator) {
        guard let pivot = view.scene?.rootNode.childNode(withName: "pivot", recursively: false) else { return }
        if coordinator.shape != shape || coordinator.size != usSize
            || coordinator.revision != modelRevision || pivot.childNodes.isEmpty {
            coordinator.revision = modelRevision
            coordinator.size = usSize
            pivot.childNodes.forEach { $0.removeFromParentNode() }
            pivot.addChildNode(Ring3DScene.ringNode(shape: shape, usSize: usSize))
            coordinator.shape = shape
            coordinator.finish = nil
        }
        if coordinator.finish != finish, let ring = pivot.childNodes.first {
            SCNTransaction.begin()
            SCNTransaction.animationDuration = 0.45
            Ring3DScene.apply(finish, to: ring)
            SCNTransaction.commit()
            coordinator.finish = finish
        }
        coordinator.setIdle(!reduceMotion, on: pivot)
    }

    func makeCoordinator() -> Coordinator { Coordinator() }

    final class Coordinator: NSObject {
        var finish: RingFinish?
        var shape: RingModel?
        var size: Int?
        var revision = -1
        private var idling = false
        private weak var pivot: SCNNode?
        private var startAngles = SCNVector3Zero

        func install(on view: SCNView) {
            pivot = view.scene?.rootNode.childNode(withName: "pivot", recursively: false)
            view.addGestureRecognizer(UIPanGestureRecognizer(target: self, action: #selector(pan(_:))))
        }

        func setIdle(_ on: Bool, on pivot: SCNNode) {
            guard on != idling else { return }
            idling = on
            if on {
                pivot.runAction(.repeatForever(.rotateBy(x: 0, y: .pi * 2, z: 0, duration: 14)), forKey: "idle")
            } else {
                pivot.removeAction(forKey: "idle")
            }
        }

        @objc private func pan(_ g: UIPanGestureRecognizer) {
            guard let pivot, let view = g.view else { return }
            switch g.state {
            case .began:
                pivot.removeAction(forKey: "idle")
                startAngles = pivot.eulerAngles
            case .changed:
                let t = g.translation(in: view)
                pivot.eulerAngles = SCNVector3(
                    startAngles.x + Float(t.y) * 0.008,
                    startAngles.y + Float(t.x) * 0.012,
                    0)
            case .ended, .cancelled:
                // Spin on with the finger's momentum, settle back to the idle tilt.
                let v = g.velocity(in: view)
                let spin = SCNAction.rotateBy(x: 0, y: CGFloat(v.x) * 0.0012, z: 0, duration: 1.1)
                spin.timingMode = .easeOut
                let level = SCNAction.rotateTo(x: 0, y: CGFloat(pivot.eulerAngles.y) + CGFloat(v.x) * 0.0012,
                                               z: 0, duration: 0.9, usesShortestUnitArc: true)
                level.timingMode = .easeInEaseOut
                var steps: [SCNAction] = [spin, level]
                if idling {
                    steps.append(.repeatForever(.rotateBy(x: 0, y: .pi * 2, z: 0, duration: 14)))
                }
                pivot.runAction(.sequence(steps), forKey: "idle")
            default: break
            }
        }
    }
}

enum Ring3DScene {
    static func make() -> SCNScene {
        let scene = SCNScene()
        scene.lightingEnvironment.contents = studioEnvironment()
        scene.lightingEnvironment.intensity = 1.6

        let camera = SCNNode()
        camera.name = "camera"
        camera.camera = SCNCamera()
        camera.camera?.fieldOfView = 30
        camera.camera?.wantsHDR = true
        camera.camera?.bloomIntensity = 0.25
        camera.camera?.bloomThreshold = 0.9
        camera.position = SCNVector3(0, 0.9, 4.6)
        camera.look(at: SCNVector3(0, 0, 0))
        scene.rootNode.addChildNode(camera)

        let key = SCNNode()
        key.light = SCNLight()
        key.light?.type = .directional
        key.light?.intensity = 650
        key.eulerAngles = SCNVector3(-0.9, 0.6, 0)
        scene.rootNode.addChildNode(key)

        let pivot = SCNNode()
        pivot.name = "pivot"
        // A slight forward tilt so the band shows its face and its thickness.
        pivot.eulerAngles = SCNVector3(0, 0, 0)
        scene.rootNode.addChildNode(pivot)
        return scene
    }

    /// A model the user imported themselves (Ring settings → Custom 3D model).
    /// Stored in Application Support on the device; never bundled with the app.
    static var customModelURL: URL? {
        let dir = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("RingModel", isDirectory: true)
        let files = (try? FileManager.default.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil)) ?? []
        return files.first { ["usdz", "usd", "scn", "dae", "obj"].contains($0.pathExtension.lowercased()) }
    }

    /// Copies a user-chosen model into app storage, replacing any previous one.
    static func importCustomModel(from source: URL) throws {
        let dir = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("RingModel", isDirectory: true)
        try? FileManager.default.removeItem(at: dir)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let scoped = source.startAccessingSecurityScopedResource()
        defer { if scoped { source.stopAccessingSecurityScopedResource() } }
        try FileManager.default.copyItem(at: source, to: dir.appendingPathComponent(source.lastPathComponent))
    }

    static func removeCustomModel() {
        let dir = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("RingModel", isDirectory: true)
        try? FileManager.default.removeItem(at: dir)
    }

    /// Loads the imported model, centred and scaled to the same ~2-unit size as
    /// the procedural band so camera and lighting need no changes.
    static func customNode(url: URL) -> SCNNode? {
        guard let scene = try? SCNScene(url: url) else { return nil }
        let node = scene.rootNode.flattenedClone()
        let (lo, hi) = node.boundingBox
        let extent = max(hi.x - lo.x, hi.y - lo.y, hi.z - lo.z)
        guard extent > 0 else { return nil }
        let scale = 2.1 / extent
        node.scale = SCNVector3(scale, scale, scale)
        node.pivot = SCNMatrix4MakeTranslation((lo.x + hi.x) / 2, (lo.y + hi.y) / 2, (lo.z + hi.z) / 2)
        let wrapper = SCNNode()
        wrapper.addChildNode(node)
        return wrapper
    }

    /// The band in true proportions: outer profile minus the finger hole, extruded
    /// to the model's width with rounded edges. Normalised so the outer diameter is
    /// 2 scene units whatever the size, keeping camera and lighting fixed.
    static func ringNode(shape model: RingModel, usSize: Int = 9) -> SCNNode {
        if let url = customModelURL, let custom = customNode(url: url) { return custom }
        let innerR = RingModel.innerDiameterMM(usSize: usSize) / 2
        let outerR = innerR + model.thicknessMM
        let unit = 1.0 / outerR                          // mm → scene units
        let outer = CGFloat(outerR * unit), inner = CGFloat(innerR * unit)

        let path = UIBezierPath()
        if model.hasFlatTop {
            // Flat face shaving ~35% of the wall at the top.
            let cut = CGFloat((outerR - model.thicknessMM * 0.35) * unit)
            let a = asin(cut / outer)
            let p = UIBezierPath(arcCenter: .zero, radius: outer, startAngle: a, endAngle: .pi - a, clockwise: false)
            p.close()
            path.append(p)
        } else {
            path.append(UIBezierPath(arcCenter: .zero, radius: outer, startAngle: 0, endAngle: .pi * 2, clockwise: true))
        }
        path.append(UIBezierPath(arcCenter: .zero, radius: inner, startAngle: 0, endAngle: .pi * 2, clockwise: false))
        path.usesEvenOddFillRule = true
        path.flatness = 0.001

        let geo = SCNShape(path: path, extrusionDepth: CGFloat(model.widthMM * unit))
        geo.chamferRadius = CGFloat(model.thicknessMM * model.edgeRounding * unit)
        geo.chamferMode = .both
        geo.chamferProfile = roundProfile()

        let node = SCNNode(geometry: geo)
        node.eulerAngles = SCNVector3(-0.32, 0, 0)
        return node
    }

    /// Quarter-circle chamfer profile: rounded, comfort-fit edges instead of bevels.
    private static func roundProfile() -> UIBezierPath {
        let p = UIBezierPath()
        p.move(to: CGPoint(x: 0, y: 1))
        p.addArc(withCenter: CGPoint(x: 1, y: 1), radius: 1, startAngle: .pi, endAngle: .pi * 1.5, clockwise: true)
        return p
    }

    static func apply(_ finish: RingFinish, to node: SCNNode) {
        // Imported models: tint every geometry in the tree, unless the user chose
        // to keep the model's own materials.
        if node.geometry == nil {
            guard !UserDefaults.standard.bool(forKey: "ring.keepModelMaterials") else { return }
            node.enumerateHierarchy { child, _ in
                if child.geometry != nil { apply(finish, to: child) }
            }
            return
        }
        let spec = finish.material
        let m = SCNMaterial()
        m.lightingModel = .physicallyBased
        m.diffuse.contents = spec.baseColor
        m.metalness.contents = spec.metalness
        m.roughness.contents = spec.brushed ? MaterialTextures.brushedRoughness(base: spec.roughness)
                                            : spec.roughness
        m.normal.contents = spec.brushed ? MaterialTextures.brushedNormal : MaterialTextures.microNormal
        m.normal.intensity = spec.brushed ? 0.9 : 0.35
        for p in [m.normal, m.roughness] {
            p.wrapS = .repeat
            p.wrapT = .repeat
            // Brushing runs around the band.
            p.contentsTransform = SCNMatrix4MakeScale(6, 1, 1)
        }
        m.clearCoat.contents = spec.clearCoat
        m.clearCoatRoughness.contents = 0.04
        node.geometry?.materials = [m]
    }

    /// A procedural photo-studio environment: dark room, two soft boxes and a
    /// floor bounce. Metal is only as good as what it reflects.
    static func studioEnvironment() -> UIImage {
        let size = CGSize(width: 1024, height: 512)
        return UIGraphicsImageRenderer(size: size).image { ctx in
            let c = ctx.cgContext
            let colors = [UIColor(white: 0.05, alpha: 1).cgColor, UIColor(white: 0.16, alpha: 1).cgColor,
                          UIColor(white: 0.04, alpha: 1).cgColor] as CFArray
            let g = CGGradient(colorsSpace: CGColorSpaceCreateDeviceRGB(), colors: colors, locations: [0, 0.55, 1])!
            c.drawLinearGradient(g, start: .zero, end: CGPoint(x: 0, y: size.height), options: [])
            func softbox(_ rect: CGRect, _ white: CGFloat) {
                let path = UIBezierPath(roundedRect: rect, cornerRadius: rect.height / 3)
                c.saveGState()
                c.setShadow(offset: .zero, blur: 40, color: UIColor(white: 1, alpha: white).cgColor)
                UIColor(white: 1, alpha: white).setFill()
                path.fill()
                c.restoreGState()
            }
            softbox(CGRect(x: 140, y: 70, width: 260, height: 120), 0.95)
            softbox(CGRect(x: 640, y: 110, width: 200, height: 80), 0.6)
            softbox(CGRect(x: 0, y: 400, width: 1024, height: 40), 0.25)
        }
    }
}

#Preview {
    Ring3DView(finish: .gold, shape: .gen3)
        .frame(height: 300)
        .background(Palette.canvas)
}

// MARK: - Physically based finishes

/// Material description for a finish. Base colours are linear-space reflectance:
/// metals use measured F0 (titanium, gold, copper-gold alloys); coatings and
/// ceramic are dielectrics with a clear glaze.
nonisolated struct RingMaterial {
    let baseColor: UIColor
    let metalness: CGFloat
    let roughness: CGFloat
    let clearCoat: CGFloat
    let brushed: Bool
}

nonisolated extension RingFinish {
    var material: RingMaterial {
        func lin(_ r: CGFloat, _ g: CGFloat, _ b: CGFloat) -> UIColor { UIColor(red: r, green: g, blue: b, alpha: 1) }
        return switch self {
        // Polished titanium: F0 ≈ (0.542, 0.497, 0.449).
        case .silver: RingMaterial(baseColor: lin(0.62, 0.60, 0.58), metalness: 1, roughness: 0.12, clearCoat: 0.5, brushed: false)
        // Bead-blasted/brushed titanium.
        case .titanium: RingMaterial(baseColor: lin(0.54, 0.50, 0.45), metalness: 1, roughness: 0.34, clearCoat: 0, brushed: true)
        // Black DLC (diamond-like carbon) coating: dark, glossy, still metallic sheen.
        case .black: RingMaterial(baseColor: lin(0.06, 0.06, 0.065), metalness: 0.75, roughness: 0.18, clearCoat: 0.7, brushed: false)
        // Matte DLC: low sheen, almost dielectric.
        case .stealth: RingMaterial(baseColor: lin(0.035, 0.035, 0.04), metalness: 0.35, roughness: 0.62, clearCoat: 0, brushed: true)
        // PVD gold: F0 ≈ (1.0, 0.766, 0.336).
        case .gold: RingMaterial(baseColor: lin(1.0, 0.77, 0.37), metalness: 1, roughness: 0.13, clearCoat: 0.5, brushed: false)
        // Rose gold (Au-Cu): F0 ≈ (0.95, 0.64, 0.54).
        case .roseGold: RingMaterial(baseColor: lin(0.95, 0.64, 0.54), metalness: 1, roughness: 0.14, clearCoat: 0.5, brushed: false)
        // Zirconia ceramic: dielectric body under a hard glaze.
        case .ceramicWhite: RingMaterial(baseColor: lin(0.86, 0.85, 0.82), metalness: 0, roughness: 0.28, clearCoat: 1, brushed: false)
        case .ceramicNavy: RingMaterial(baseColor: lin(0.04, 0.06, 0.13), metalness: 0, roughness: 0.26, clearCoat: 1, brushed: false)
        case .ceramicTeal: RingMaterial(baseColor: lin(0.10, 0.26, 0.27), metalness: 0, roughness: 0.27, clearCoat: 1, brushed: false)
        case .ceramicPink: RingMaterial(baseColor: lin(0.80, 0.58, 0.58), metalness: 0, roughness: 0.28, clearCoat: 1, brushed: false)
        }
    }
}

/// Procedural surface textures (generated once, cached).
enum MaterialTextures {
    /// Fine circumferential brushing: streaks run along u, vary along v.
    static let brushedNormal: UIImage = makeNormal(streak: 0.22, grain: 0.04)
    /// Almost-polished micro surface so highlights aren't CG-perfect.
    static let microNormal: UIImage = makeNormal(streak: 0.03, grain: 0.02)

    static func brushedRoughness(base: CGFloat) -> UIImage {
        let w = 64, h = 512
        var rng = SplitMix64(seed: 7)
        var px = [UInt8](repeating: 0, count: w * h)
        for y in 0..<h {
            let r = (base + CGFloat(rng.double(-0.08...0.08))).clamped(to: 0...1)
            for x in 0..<w { px[y * w + x] = UInt8(r * 255) }
        }
        return image(gray: px, width: w, height: h)
    }

    private static func makeNormal(streak: Double, grain: Double) -> UIImage {
        let w = 256, h = 512
        var rng = SplitMix64(seed: 42)
        let rows = (0..<h).map { _ in rng.double(-1...1) * streak }
        var px = [UInt8](repeating: 0, count: w * h * 4)
        for y in 0..<h {
            for x in 0..<w {
                let ny = rows[y] + rng.double(-1...1) * grain
                let nx = rng.double(-1...1) * grain
                let i = (y * w + x) * 4
                px[i] = UInt8((0.5 + nx * 0.5) * 255)
                px[i + 1] = UInt8((0.5 + ny * 0.5).clamped(to: 0...1) * 255)
                px[i + 2] = 255
                px[i + 3] = 255
            }
        }
        let ctx = CGContext(data: &px, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w * 4,
                            space: CGColorSpaceCreateDeviceRGB(),
                            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
        return UIImage(cgImage: ctx.makeImage()!)
    }

    private static func image(gray px: [UInt8], width: Int, height: Int) -> UIImage {
        var data = px
        let ctx = CGContext(data: &data, width: width, height: height, bitsPerComponent: 8, bytesPerRow: width,
                            space: CGColorSpaceCreateDeviceGray(), bitmapInfo: CGImageAlphaInfo.none.rawValue)!
        return UIImage(cgImage: ctx.makeImage()!)
    }
}
