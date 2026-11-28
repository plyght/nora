import AppKit
import SceneKit
import SwiftUI

struct DesktopRingPreview: NSViewRepresentable {
    let tint: Color

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.scenePhase) private var scenePhase

    func makeCoordinator() -> Coordinator {
        Coordinator()
    }

    func makeNSView(context: Context) -> SCNView {
        let scene = SCNScene()
        let band = NSBezierPath(
            ovalIn: NSRect(x: -1, y: -1, width: 2, height: 2)
        )
        band.appendOval(in: NSRect(x: -0.82, y: -0.82, width: 1.64, height: 1.64))
        band.windingRule = .evenOdd
        let geometry = SCNShape(path: band, extrusionDepth: 0.22)
        geometry.chamferRadius = 0.045
        geometry.materials = [context.coordinator.material]
        let ring = SCNNode(geometry: geometry)
        ring.eulerAngles = SCNVector3(0.48, -0.3, -0.26)
        context.coordinator.pivot.addChildNode(ring)
        scene.rootNode.addChildNode(context.coordinator.pivot)

        let camera = SCNCamera()
        camera.usesOrthographicProjection = true
        camera.orthographicScale = 2.6
        let cameraNode = SCNNode()
        cameraNode.camera = camera
        cameraNode.position = SCNVector3(0, 0.6, 7)
        cameraNode.look(at: SCNVector3Zero)
        scene.rootNode.addChildNode(cameraNode)

        scene.rootNode.addChildNode(light(.ambient, intensity: 330, position: SCNVector3Zero))
        scene.rootNode.addChildNode(light(.omni, intensity: 850, position: SCNVector3(-3, 4, 4)))
        scene.rootNode.addChildNode(light(.omni, intensity: 520, position: SCNVector3(4, -2, 2)))

        let view = SCNView()
        view.backgroundColor = .clear
        view.scene = scene
        view.pointOfView = cameraNode
        view.antialiasingMode = .multisampling4X
        view.preferredFramesPerSecond = 30
        view.allowsCameraControl = false
        return view
    }

    func updateNSView(_ view: SCNView, context: Context) {
        let coordinator = context.coordinator
        coordinator.material.diffuse.contents = NSColor(tint)
        let spins = !reduceMotion && scenePhase == .active
        guard coordinator.spins != spins else { return }
        coordinator.spins = spins
        if spins {
            coordinator.pivot.runAction(.repeatForever(.rotateBy(x: 0, y: .pi * 2, z: 0, duration: 15)),
                                        forKey: "ring-spin")
        } else {
            coordinator.pivot.removeAction(forKey: "ring-spin")
        }
        view.isPlaying = spins
    }

    private func light(_ type: SCNLight.LightType, intensity: CGFloat, position: SCNVector3) -> SCNNode {
        let light = SCNLight()
        light.type = type
        light.intensity = intensity
        let node = SCNNode()
        node.light = light
        node.position = position
        return node
    }

    final class Coordinator {
        let pivot = SCNNode()
        let material = SCNMaterial()
        var spins = false

        init() {
            material.lightingModel = .physicallyBased
            material.metalness.contents = 0.72
            material.roughness.contents = 0.27
        }
    }
}
