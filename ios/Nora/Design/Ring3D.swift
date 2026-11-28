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
    /// Idle spin rate multiplier (1 = one turn every `turnDuration`). Eases between values.
    var spin: Double = 1
    /// Seconds per idle turn at `spin` 1.
    var turnDuration: Double = 14
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    func makeUIView(context: Context) -> SCNView {
        let view = SCNView()
        // Fully transparent so nothing but the ring is ever composited: an opaque
        // layer over a clear background shows stray edge pixels at the frame sides.
        view.backgroundColor = .clear
        view.isOpaque = false
        view.layer.isOpaque = false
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
            pivot.addChildNode(Ring3DScene.ringNode(shape: shape, usSize: usSize, finish: finish))
            coordinator.shape = shape
            coordinator.finish = nil
        }
        if coordinator.finish != finish, let ring = pivot.childNodes.first {
            SCNTransaction.begin()
            SCNTransaction.animationDuration = 0.45
            Ring3DScene.apply(finish, to: ring, model: shape)
            SCNTransaction.commit()
            coordinator.finish = finish
        }
        coordinator.turnDuration = CGFloat(max(turnDuration, 1))
        coordinator.setIdle(!reduceMotion, on: pivot)
        coordinator.setSpin(spin, on: pivot)
    }

    func makeCoordinator() -> Coordinator { Coordinator() }

    final class Coordinator: NSObject {
        var finish: RingFinish?
        var shape: RingModel?
        var size: Int?
        var revision = -1
        var turnDuration: CGFloat = 14
        private var idling = false
        private weak var pivot: SCNNode?
        private var startAngles = SCNVector3Zero
        private var spin: CGFloat = 1
        private var spinRamp: Task<Void, Never>?

        /// Ramp the idle spin's speed over ~0.7 s rather than jumping.
        func setSpin(_ value: Double, on pivot: SCNNode) {
            let target = CGFloat(value)
            guard abs(target - spin) > 0.01 else { return }
            let from = spin
            spin = target
            spinRamp?.cancel()
            spinRamp = Task { [weak self, weak pivot] in
                let steps = 14
                for i in 1...steps {
                    try? await Task.sleep(for: .milliseconds(50))
                    if Task.isCancelled { return }
                    let f = CGFloat(i) / CGFloat(steps)
                    let eased = f * f * (3 - 2 * f)
                    // Re-run the relative spin at the new rate: the angle carries on
                    // from where it is, only the rate changes.
                    guard let self, self.idling, let pivot, pivot.action(forKey: "idle") != nil else { return }
                    let rate = max(0.05, from + (target - from) * eased)
                    self.applyIdleSpin(rate: rate, to: pivot)
                }
            }
        }

        func install(on view: SCNView) {
            pivot = view.scene?.rootNode.childNode(withName: "pivot", recursively: false)
            view.addGestureRecognizer(UIPanGestureRecognizer(target: self, action: #selector(pan(_:))))
        }

        func setIdle(_ on: Bool, on pivot: SCNNode) {
            guard on != idling else { return }
            idling = on
            if on {
                applyIdleSpin(rate: 1, to: pivot)
            } else {
                pivot.removeAction(forKey: "idle")
            }
        }

        private func applyIdleSpin(rate: CGFloat, to pivot: SCNNode) {
            pivot.runAction(.repeatForever(.rotateBy(x: 0, y: .pi * 2, z: 0, duration: turnDuration / rate)),
                            forKey: "idle")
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
                    steps.append(.repeatForever(.rotateBy(x: 0, y: .pi * 2, z: 0, duration: turnDuration / spin)))
                }
                pivot.runAction(.sequence(steps), forKey: "idle")
            default: break
            }
        }
    }
}

extension View {
    /// Feathers the left and right edges of a ring view so a highlight that reaches
    /// the frame never ends in a hard, bright column of pixels.
    func ringEdgeFade(_ fraction: CGFloat = 0.06) -> some View {
        mask {
            LinearGradient(stops: [
                .init(color: .clear, location: 0),
                .init(color: .black, location: fraction),
                .init(color: .black, location: 1 - fraction),
                .init(color: .clear, location: 1),
            ], startPoint: .leading, endPoint: .trailing)
        }
    }
}

enum Ring3DScene {
    static func make() -> SCNScene {
        let scene = SCNScene()
        scene.lightingEnvironment.contents = studioEnvironment()
        scene.lightingEnvironment.intensity = 1.2

        let camera = SCNNode()
        camera.name = "camera"
        camera.camera = SCNCamera()
        camera.camera?.fieldOfView = 30
        camera.camera?.wantsHDR = true
        camera.camera?.bloomIntensity = 0
        camera.camera?.bloomThreshold = 0.9
        camera.position = SCNVector3(0, 0.9, 4.6)
        camera.look(at: SCNVector3(0, 0, 0))
        scene.rootNode.addChildNode(camera)

        let key = SCNNode()
        key.light = SCNLight()
        key.light?.type = .directional
        key.light?.intensity = 300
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

    /// The band, built by sweeping a measured cross-section around the ring's axis:
    /// a nearly flat crown that rolls off at the shoulders, short side faces, and a
    /// curved comfort-fit inside. Two materials: the finish outside, polished metal
    /// inside. Normalised so the outer diameter is 2 scene units at any size.
    static func ringNode(shape model: RingModel, usSize: Int = 9, finish: RingFinish = .silver) -> SCNNode {
        if let url = customModelURL, let custom = customNode(url: url) { return custom }
        let innerR = RingModel.innerDiameterMM(usSize: usSize) / 2
        let t = model.thicknessMM, w = model.widthMM
        let outerR = innerR + t
        let unit = 1.0 / outerR

        let profile = model.profile
        let geometry = sweep(profile: profile.sections(width: w, thickness: t, outerR: outerR), unit: unit)
        let band = SCNNode(geometry: geometry)

        // Sensor domes on the inside (Ring 5), dark glass.
        let glass = SCNMaterial()
        glass.lightingModel = .physicallyBased
        glass.diffuse.contents = UIColor(white: 0.03, alpha: 1)
        glass.metalness.contents = 0.0
        glass.roughness.contents = 0.06
        glass.clearCoat.contents = 1.0
        for deg in profile.domeAngles {
            let holder = SCNNode()
            holder.eulerAngles.z = Float((-90 + deg) * .pi / 180)
            let dome = SCNNode(geometry: SCNSphere(radius: 1))
            dome.geometry?.materials = [glass]
            let h = profile.domeHeight * t
            dome.position = SCNVector3(Float((innerR + h * 0.35) * unit), 0, 0)
            dome.scale = SCNVector3(Float(h * unit), Float(profile.domeLength * w / 2 * unit),
                                    Float(profile.domeAcross * w / 2 * unit))
            holder.addChildNode(dome)
            band.addChildNode(holder)
        }

        let node = SCNNode()
        node.addChildNode(band)
        node.eulerAngles = SCNVector3(-0.32, 0, 0)
        return node
    }

    /// Sweeps profile sections (each: [(x, r)] in mm with its own normals) around
    /// the z axis. Sections are kept separate so creases (side-face corners) stay
    /// crisp. The last section is the inner shell and gets its own material slot.
    private static func sweep(profile sections: [[SIMD2<Double>]], unit: Double, steps: Int = 220) -> SCNGeometry {
        var positions: [SCNVector3] = [], normals: [SCNVector3] = [], uvs: [CGPoint] = []
        var elements: [SCNGeometryElement] = []
        var outerIdx: [UInt32] = [], innerIdx: [UInt32] = []

        for (si, section) in sections.enumerated() {
            let base = UInt32(positions.count)
            let n = section.count
            // Per-point 2D normals from neighbouring tangents: n = (-dr, dx).
            var nrm2: [SIMD2<Double>] = []
            for j in 0..<n {
                let a = section[max(j - 1, 0)], b = section[min(j + 1, n - 1)]
                let d = b - a
                let len = max((d.x * d.x + d.y * d.y).squareRoot(), 1e-9)
                nrm2.append(SIMD2(-d.y / len, d.x / len))
            }
            for i in 0...steps {
                let th = 2 * Double.pi * Double(i) / Double(steps)
                let c = cos(th), s = sin(th)
                for j in 0..<n {
                    let p = section[j], q = nrm2[j]
                    positions.append(SCNVector3(Float(p.y * c * unit), Float(p.y * s * unit), Float(p.x * unit)))
                    normals.append(SCNVector3(Float(q.y * c), Float(q.y * s), Float(q.x)))
                    uvs.append(CGPoint(x: Double(i) / Double(steps), y: Double(j) / Double(max(n - 1, 1))))
                }
            }
            for i in 0..<steps {
                for j in 0..<(n - 1) {
                    let a = base + UInt32(i * n + j), b = a + 1
                    let c = base + UInt32((i + 1) * n + j), d = c + 1
                    let tris: [UInt32] = [a, c, b, b, c, d]
                    if si == sections.count - 1 { innerIdx += tris } else { outerIdx += tris }
                }
            }
        }
        elements.append(SCNGeometryElement(indices: outerIdx, primitiveType: .triangles))
        elements.append(SCNGeometryElement(indices: innerIdx, primitiveType: .triangles))
        return SCNGeometry(sources: [SCNGeometrySource(vertices: positions),
                                     SCNGeometrySource(normals: normals),
                                     SCNGeometrySource(textureCoordinates: uvs)],
                           elements: elements)
    }

    static func apply(_ finish: RingFinish, to node: SCNNode, model: RingModel = .ring4) {
        // Imported models: tint every geometry in the tree, unless the user chose
        // to keep the model's own materials.
        guard let band = node.childNodes.first(where: { $0.geometry is SCNGeometry && $0.geometry?.elements.count == 2 }) else {
            guard !UserDefaults.standard.bool(forKey: "ring.keepModelMaterials") else { return }
            node.enumerateHierarchy { child, _ in
                if let g = child.geometry, !(g is SCNSphere) { g.materials = [material(finish.material(for: model))] }
            }
            return
        }
        // Outside: the finish. Inside: polished titanium on every finish.
        band.geometry?.materials = [material(finish.material(for: model)),
                                    material(RingMaterial(baseColor: UIColor(hex: 0xCACACA), metalness: 1,
                                                          roughness: 0.10, clearCoat: 0, texture: .none))]
    }

    private static func material(_ spec: RingMaterial) -> SCNMaterial {
        let m = SCNMaterial()
        m.lightingModel = .physicallyBased
        m.isDoubleSided = true
        m.diffuse.contents = spec.baseColor
        m.metalness.contents = spec.metalness
        m.clearCoat.contents = spec.clearCoat
        m.clearCoatRoughness.contents = 0.04
        switch spec.texture {
        case .brushedAcross:
            m.roughness.contents = MaterialTextures.brushedRoughness(base: spec.roughness)
            m.normal.contents = MaterialTextures.brushedNormal
            m.normal.intensity = 0.9
            // Streaks run across the band (parallel to the finger): rotate 90°.
            for p in [m.normal, m.roughness] {
                p.wrapS = .repeat; p.wrapT = .repeat
                p.contentsTransform = SCNMatrix4Mult(SCNMatrix4MakeRotation(.pi / 2, 0, 0, 1),
                                                     SCNMatrix4MakeScale(1, 24, 1))
            }
        case .bead:
            m.roughness.contents = spec.roughness
            m.normal.contents = MaterialTextures.beadNormal
            m.normal.intensity = 0.4
            m.normal.wrapS = .repeat; m.normal.wrapT = .repeat
            m.normal.contentsTransform = SCNMatrix4MakeScale(12, 2, 1)
        case .none:
            m.roughness.contents = spec.roughness
            m.normal.contents = MaterialTextures.microNormal
            m.normal.intensity = 0.25
        }
        return m
    }

    /// High-key studio, like product photography: a warm light-grey room, a large
    /// overhead softbox, two tall strip lights, and two black flags that draw the
    /// dark S-curves which make polished metal read as metal.
    static func studioEnvironment() -> UIImage {
        let size = CGSize(width: 1024, height: 512)
        return UIGraphicsImageRenderer(size: size).image { ctx in
            let c = ctx.cgContext
            let warm = { (v: CGFloat) in UIColor(red: v * 0.91, green: v * 0.89, blue: v * 0.88, alpha: 1).cgColor }
            let g = CGGradient(colorsSpace: CGColorSpaceCreateDeviceRGB(),
                               colors: [warm(0.55), warm(0.80), warm(0.40)] as CFArray, locations: [0, 0.5, 1])!
            c.drawLinearGradient(g, start: .zero, end: CGPoint(x: 0, y: size.height), options: [])
            func box(_ r: CGRect, _ white: CGFloat, blur: CGFloat = 30) {
                c.saveGState()
                c.setShadow(offset: .zero, blur: blur, color: UIColor(white: white, alpha: 1).cgColor)
                UIColor(white: white, alpha: 1).setFill()
                UIBezierPath(roundedRect: r, cornerRadius: min(r.width, r.height) / 4).fill()
                c.restoreGState()
            }
            box(CGRect(x: 0.30 * size.width, y: 0.05 * size.height, width: 0.40 * size.width, height: 0.20 * size.height), 1.0)
            // Strip lights at ±60° azimuth (u = 0.5 ± 1/6).
            for u in [0.5 - 1.0 / 6, 0.5 + 1.0 / 6] {
                box(CGRect(x: (u - 0.025) * size.width, y: 0.2 * size.height, width: 0.05 * size.width, height: 0.5 * size.height), 0.85)
            }
            // Black flags at ±25° from the camera.
            for u in [0.5 - 25.0 / 360, 0.5 + 25.0 / 360] {
                c.setFillColor(UIColor(white: 0.03, alpha: 1).cgColor)
                c.fill(CGRect(x: (u - 0.03) * size.width, y: 0.12 * size.height, width: 0.06 * size.width, height: 0.7 * size.height))
            }
        }
    }
}

#Preview {
    Ring3DView(finish: .gold, shape: .gen3)
        .frame(height: 300)
        .background(Palette.canvas)
}

// MARK: - Physically based finishes

/// Material description for a finish. Base colours are sRGB, calibrated against
/// reference renders of the real finishes (SceneKit treats UIColor as sRGB).
nonisolated struct RingMaterial {
    enum Texture { case none, brushedAcross, bead }
    let baseColor: UIColor
    let metalness: CGFloat
    let roughness: CGFloat
    let clearCoat: CGFloat
    let texture: Texture
}

nonisolated extension RingFinish {
    func material(for model: RingModel) -> RingMaterial {
        let ring4 = model == .ring4 || model == .ring4Ceramic || model == .gen3
        return switch self {
        case .silver: RingMaterial(baseColor: UIColor(hex: 0xCACACA), metalness: 1, roughness: 0.18, clearCoat: 0, texture: .none)
        case .titanium: RingMaterial(baseColor: UIColor(hex: 0xC6C6C6), metalness: 1, roughness: 0.32, clearCoat: 0, texture: .brushedAcross)
        case .black: RingMaterial(baseColor: UIColor(hex: 0x444445), metalness: 1, roughness: 0.22, clearCoat: 0.6, texture: .none)
        case .stealth:
            ring4 ? RingMaterial(baseColor: UIColor(hex: 0x414141), metalness: 0.9, roughness: 0.5, clearCoat: 0, texture: .bead)
                  : RingMaterial(baseColor: UIColor(hex: 0x3A393A), metalness: 0.9, roughness: 0.55, clearCoat: 0, texture: .none)
        case .gold:
            ring4 ? RingMaterial(baseColor: UIColor(hex: 0xCCA97A), metalness: 1, roughness: 0.25, clearCoat: 0, texture: .none)
                  : RingMaterial(baseColor: UIColor(hex: 0xEED8B4), metalness: 1, roughness: 0.18, clearCoat: 0, texture: .none)
        case .roseGold: RingMaterial(baseColor: UIColor(hex: 0xAF7E67), metalness: 1, roughness: 0.20, clearCoat: 0, texture: .none)
        case .ceramicWhite: RingMaterial(baseColor: UIColor(hex: 0xECE9E7), metalness: 0, roughness: 0.25, clearCoat: 1, texture: .none)
        case .ceramicNavy: RingMaterial(baseColor: UIColor(hex: 0x0D1E28), metalness: 0, roughness: 0.25, clearCoat: 1, texture: .none)
        case .ceramicTeal: RingMaterial(baseColor: UIColor(hex: 0x1E4A4C), metalness: 0, roughness: 0.25, clearCoat: 1, texture: .none)
        case .ceramicPink: RingMaterial(baseColor: UIColor(hex: 0xD9B3AE), metalness: 0, roughness: 0.25, clearCoat: 1, texture: .none)
        }
    }
}

/// Measured cross-section families (fractions of wall thickness t and width W).
nonisolated struct RingProfile {
    /// Outer shoulder roll-off: (distance from edge / W, drop / t).
    let drop: [(Double, Double)]
    /// Drop at the very edge, and the side face height, as fractions of t.
    let edgeDrop: Double
    let sideFace: Double
    /// Inner sensor domes: angles from bottom-centre (deg) and size.
    var domeAngles: [Double] = []
    var domeLength = 0.5, domeAcross = 0.45, domeHeight = 0.2

    func dropAt(_ u: Double) -> Double {
        if u <= 0 { return edgeDrop }
        var prev = (0.0, edgeDrop)
        for p in drop {
            if u <= p.0 { let f = (u - prev.0) / (p.0 - prev.0); return prev.1 + (p.1 - prev.1) * f }
            prev = p
        }
        return 0
    }

    /// Sections in mm: outer crown (left→right), right side face, inner shell
    /// (right→left, last), left side face. Inner is last so it gets material #2.
    func sections(width w: Double, thickness t: Double, outerR: Double) -> [[SIMD2<Double>]] {
        let half = w / 2, n = 48
        var outer: [SIMD2<Double>] = []
        for k in 0...n {
            // Cosine spacing packs points at the shoulders.
            let x = -half * cos(Double.pi * Double(k) / Double(n))
            outer.append(SIMD2(x, outerR - t * dropAt((half - abs(x)) / w)))
        }
        let edgeOuter = outerR - t * edgeDrop
        let depthAtEdge = min(edgeDrop + sideFace, 0.82)          // from outerR, in t
        let edgeInner = outerR - t * depthAtEdge
        var inner: [SIMD2<Double>] = []
        for k in 0...n {
            let x = half * cos(Double.pi * Double(k) / Double(n))   // right → left
            let e = (1 - (x / half) * (x / half)).squareRoot()      // 0 at edges, 1 mid
            inner.append(SIMD2(x, outerR - t * (depthAtEdge + (1 - depthAtEdge) * e)))
        }
        let right = [SIMD2(half, edgeOuter), SIMD2(half, edgeInner)]
        let left = [SIMD2(-half, edgeInner), SIMD2(-half, edgeOuter)]
        return [outer, right, left, inner]
    }
}

nonisolated extension RingModel {
    var profile: RingProfile {
        switch self {
        case .ring5:
            RingProfile(drop: [(0.025, 0.24), (0.05, 0.15), (0.075, 0.10), (0.10, 0.067), (0.15, 0.034),
                               (0.20, 0.02), (0.25, 0.01), (0.30, 0)],
                        edgeDrop: 0.34, sideFace: 0.24, domeAngles: [-60, -36, 36, 60])
        case .ring4Ceramic:
            RingProfile(drop: [(0.05, 0.07), (0.10, 0.035), (0.15, 0.025), (0.25, 0.01), (0.40, 0)],
                        edgeDrop: 0.15, sideFace: 0.38)
        case .ring4, .gen3:
            RingProfile(drop: [(0.025, 0.25), (0.05, 0.11), (0.075, 0.07), (0.10, 0.045), (0.20, 0.008), (0.30, 0)],
                        edgeDrop: 0.36, sideFace: 0.42)
        }
    }
}

/// Procedural surface textures (generated once, cached).
enum MaterialTextures {
    /// Fine circumferential brushing: streaks run along u, vary along v.
    static let brushedNormal: UIImage = makeNormal(streak: 0.22, grain: 0.04)
    /// Almost-polished micro surface so highlights aren't CG-perfect.
    static let microNormal: UIImage = makeNormal(streak: 0.03, grain: 0.02)
    /// Even, directionless bead-blast grain.
    static let beadNormal: UIImage = makeNormal(streak: 0, grain: 0.12)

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
