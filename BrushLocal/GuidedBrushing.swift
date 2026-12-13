import SceneKit
import SwiftUI

final class GuidedSession: ObservableObject {
    // Android Coach Plus divides the default profile’s session goal across its zones.
    static let defaultGoalSeconds = 120.0
    static let secondsPerZone = defaultGoalSeconds / Double(MouthZone.guideOrder.count)
    private static let extraZoneSeconds = 5.0
    private static let updateSeconds = 0.5

    @Published private(set) var index = 0
    @Published private(set) var secondsOnTarget = 0.0
    @Published private(set) var status: Status = .waiting

    enum Status {
        case waiting, matching, adjust, paused, completed
    }

    var zone: MouthZone? { MouthZone.guideOrder.indices.contains(index) ? MouthZone.guideOrder[index] : nil }
    var coverage: Double {
        (completedSeconds + secondsOnTarget) / Self.defaultGoalSeconds
    }

    private var engine = HumOrientationFilter()
    private var calibration: HumCalibration?
    private var model: HumZoneModel?
    private var misses = 0
    private var zoneElapsed = 0.0
    private var completedSeconds = 0.0

    func start(calibration: HumCalibration, model: HumZoneModel) {
        self.calibration = calibration
        self.model = model
        engine = HumOrientationFilter()
        index = 0
        secondsOnTarget = 0
        misses = 0
        zoneElapsed = 0
        completedSeconds = 0
        status = .waiting
    }

    func setMotorPaused(_ paused: Bool) {
        guard zone != nil else { return }
        if paused || status == .paused {
            status = paused ? .paused : .waiting
            engine = HumOrientationFilter()
            misses = 0
        }
    }

    func add(_ data: Data) {
        guard status != .paused, let calibration, let model, let zone,
              let angles = engine.add(data, calibration: calibration) else { return }
        zoneElapsed += Self.updateSeconds
        if model.matches(zone, roll: angles.x, pitch: angles.y) {
            misses = 0
            secondsOnTarget += Self.updateSeconds
            status = .matching
        } else {
            misses += 1
            if misses >= 2 { status = .adjust }
        }
        if secondsOnTarget >= Self.secondsPerZone || zoneElapsed > Self.secondsPerZone + Self.extraZoneSeconds {
            completedSeconds += secondsOnTarget
            secondsOnTarget = 0
            zoneElapsed = 0
            index += 1
            misses = 0
            status = self.zone == nil ? .completed : .waiting
        }
    }
}

struct GuidedBrushingView: View {
    @ObservedObject var guide: GuidedSession
    let stop: () -> Void

    var body: some View {
        NavigationStack {
            VStack(spacing: 18) {
                if let zone = guide.zone {
                    Text("Section \(guide.index + 1) of \(MouthZone.guideOrder.count)")
                        .font(.subheadline.weight(.medium))
                        .foregroundStyle(.secondary)
                    Text(zone.name)
                        .font(.largeTitle.bold())
                    Text(zone.surface)
                        .font(.title3)
                        .foregroundStyle(.secondary)
                    JawModelView(zone: zone)
                        .frame(minHeight: 180, maxHeight: 330)
                        .accessibilityLabel("\(zone.name), \(zone.surface) highlighted on the 3D jaw")
                        .overlay(alignment: .bottom) {
                            if guide.status == .adjust {
                                Label("Move to the highlighted surface", systemImage: "arrow.turn.up.right")
                                    .font(.subheadline.weight(.semibold))
                                    .padding(.horizontal, 14)
                                    .padding(.vertical, 10)
                                    .background(.regularMaterial, in: Capsule())
                                    .padding(.bottom, 12)
                                    .accessibilityAddTraits(.updatesFrequently)
                            }
                        }
                    Text("\(max(0, GuidedSession.secondsPerZone - guide.secondsOnTarget), specifier: "%.1f") s")
                        .font(.system(size: 46, weight: .semibold, design: .rounded).monospacedDigit())
                        .accessibilityLabel("Seconds remaining on this section")
                    ProgressView(value: guide.secondsOnTarget, total: GuidedSession.secondsPerZone)
                        .tint(.teal)
                    Text(guide.status == .paused ? "Turn on the brush to resume" :
                        guide.status == .matching ? "On target" : "Time counts when you’re on target")
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                } else {
                    Image(systemName: "checkmark.circle.fill")
                        .font(.system(size: 56)).foregroundStyle(.teal)
                    Text("Guided brushing complete").font(.title.bold())
                    Button("Done", action: stop).buttonStyle(.borderedProminent)
                }
            }
            .padding(24)
            .frame(maxWidth: 500, maxHeight: .infinity)
            .navigationTitle("Guided brushing")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                if guide.zone != nil {
                    Button("End", action: stop)
                }
            }
        }
    }
}

private struct JawModelView: UIViewRepresentable {
    let zone: MouthZone

    final class Coordinator {
        var zone: MouthZone?
    }

    func makeCoordinator() -> Coordinator { Coordinator() }

    func makeUIView(context: Context) -> SCNView {
        let sceneView = SCNView()
        sceneView.backgroundColor = .clear
        sceneView.allowsCameraControl = true
        sceneView.autoenablesDefaultLighting = true
        sceneView.antialiasingMode = .multisampling4X
        return sceneView
    }

    func updateUIView(_ view: SCNView, context: Context) {
        guard context.coordinator.zone != zone else { return }
        context.coordinator.zone = zone
        let scene = SCNScene()
        let jaw = SCNNode(geometry: Self.geometry(zone))
        scene.rootNode.addChildNode(jaw)
        let camera = SCNNode()
        camera.camera = SCNCamera()
        camera.camera?.usesOrthographicProjection = true
        camera.camera?.orthographicScale = 0.67
        var cameraX: Float = 0
        if !zone.front {
            cameraX = zone.left ? 0.76 : -0.76
            if zone.surface == "Inside surface" { cameraX.negate() }
        }
        camera.position = SCNVector3(cameraX, zone.upper ? -1.5 : 1.5, -1.0)
        camera.look(at: SCNVector3(0, 0, 0))
        scene.rootNode.addChildNode(camera)
        view.scene = scene
        view.pointOfView = camera
    }

    private static func geometry(_ zone: MouthZone) -> SCNGeometry? {
        let name = zone.upper ? "hum_upper_jaw" : "hum_lower_jaw"
        guard let positions = load(name, extension: "kl3dv"),
              let normals = load(name, extension: "kl3dn"),
              positions.count == normals.count, positions.count.isMultiple(of: 36) else { return nil }
        let angle: Float = zone.upper ? -.pi / 4 : .pi / 4
        func rotate(_ vector: SCNVector3) -> SCNVector3 {
            SCNVector3(vector.x, cos(angle) * vector.y - sin(angle) * vector.z,
                       sin(angle) * vector.y + cos(angle) * vector.z)
        }
        let vertices = vectors(positions).map(rotate)
        let directions = vectors(normals).map(rotate)
        var plain: [Int32] = []
        var highlight: [Int32] = []
        for index in stride(from: 0, to: vertices.count, by: 3) {
            let v = vertices[index], n = directions[index]
            let inSection = zone.front ? abs(v.x) < 0.20
                : (zone.left ? v.x > 0.18 : v.x < -0.18)
            let facing: Bool
            switch zone.surface {
            case "Chewing surface":
                facing = (zone.upper ? -n.y : n.y) > 0.20
            case "Inside surface":
                facing = zone.front ? n.z > 0.18 : n.x * v.x < -0.07
            default:
                facing = zone.front ? n.z < -0.18 : n.x * v.x > 0.07
            }
            let triangle = [Int32(index), Int32(index + 1), Int32(index + 2)]
            if inSection && facing {
                highlight.append(contentsOf: triangle)
            } else {
                plain.append(contentsOf: triangle)
            }
        }
        let mesh = SCNGeometry(sources: [SCNGeometrySource(vertices: vertices), SCNGeometrySource(normals: directions)],
                               elements: [SCNGeometryElement(indices: plain, primitiveType: .triangles),
                                          SCNGeometryElement(indices: highlight, primitiveType: .triangles)])
        let enamel = SCNMaterial()
        enamel.diffuse.contents = UIColor(white: 0.82, alpha: 1)
        enamel.isDoubleSided = true
        let target = SCNMaterial()
        target.diffuse.contents = UIColor.systemMint
        target.emission.contents = UIColor.systemTeal.withAlphaComponent(0.28)
        target.isDoubleSided = true
        mesh.materials = [enamel, target]
        return mesh
    }

    private static func load(_ name: String, extension ext: String) -> Data? {
        guard let url = Bundle.main.url(forResource: name, withExtension: ext, subdirectory: "GuideAssets") else { return nil }
        return try? Data(contentsOf: url)
    }

    private static func vectors(_ data: Data) -> [SCNVector3] {
        data.withUnsafeBytes { bytes in
            func float(at offset: Int) -> Float {
                Float(bitPattern: UInt32(littleEndian: bytes.loadUnaligned(fromByteOffset: offset, as: UInt32.self)))
            }
            return stride(from: 0, to: data.count, by: 12).map {
                SCNVector3(float(at: $0), float(at: $0 + 4), float(at: $0 + 8))
            }
        }
    }
}
