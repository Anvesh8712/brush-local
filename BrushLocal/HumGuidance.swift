import Foundation
import simd

enum MouthZone: String, CaseIterable {
    case lowerLeftChewing = "LoMolLeOcc", lowerLeftOutside = "LoMolLeExt", lowerLeftInside = "LoMolLeInt"
    case lowerRightChewing = "LoMolRiOcc", lowerRightOutside = "LoMolRiExt", lowerRightInside = "LoMolRiInt"
    case lowerFrontOutside = "LoIncExt", lowerFrontInside = "LoIncInt"
    case upperLeftChewing = "UpMolLeOcc", upperLeftOutside = "UpMolLeExt", upperLeftInside = "UpMolLeInt"
    case upperRightChewing = "UpMolRiOcc", upperRightOutside = "UpMolRiExt", upperRightInside = "UpMolRiInt"
    case upperFrontOutside = "UpIncExt", upperFrontInside = "UpIncInt"

    var upper: Bool { rawValue.hasPrefix("Up") }
    var front: Bool { rawValue.contains("Inc") }
    var left: Bool { rawValue.contains("Le") }
    var surface: String {
        if rawValue.hasSuffix("Occ") { return "Chewing surface" }
        return rawValue.hasSuffix("Int") ? "Inside surface" : "Outside surface"
    }
    var name: String {
        let position = front ? "front" : left ? "left molars" : "right molars"
        return "\(upper ? "Upper" : "Lower") \(position)"
    }
    // Coach Plus sequence 8, flattened from the Android app’s eight surface groups.
    static let guideOrder: [Self] = [
        .upperLeftOutside, .upperFrontOutside, .upperRightOutside,
        .upperRightChewing, .upperRightInside, .upperFrontInside,
        .upperLeftInside, .upperLeftChewing, .lowerLeftOutside,
        .lowerFrontOutside, .lowerRightOutside, .lowerRightChewing,
        .lowerRightInside, .lowerFrontInside, .lowerLeftInside, .lowerLeftChewing
    ]
}

struct HumZoneModel: Decodable {
    struct Region: Decodable {
        let centers: [[Double]]
        let gains: [[Double]]
    }

    let threshold: Double
    private let regions: [String: Region]

    init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: Key.self)
        threshold = try values.decode(Double.self, forKey: Key(stringValue: "threshold"))
        var regions: [String: Region] = [:]
        for zone in MouthZone.allCases {
            let key = Key(stringValue: zone.rawValue)
            let region = try values.decode(Region.self, forKey: key)
            guard !region.centers.isEmpty, region.centers.count == region.gains.count,
                  region.centers.allSatisfy({ $0.count == 2 && $0.allSatisfy(\.isFinite) }),
                  region.gains.allSatisfy({ $0.count == 2 && $0.allSatisfy { $0.isFinite && $0 > 0 } }) else {
                throw DecodingError.dataCorruptedError(forKey: key, in: values, debugDescription: "Invalid zone limits")
            }
            regions[zone.rawValue] = region
        }
        self.regions = regions
    }

    static func wrap(_ angle: Double) -> Double {
        let positive = (angle + 180).truncatingRemainder(dividingBy: 360)
        return (positive < 0 ? positive + 360 : positive) - 180
    }

    func matches(_ zone: MouthZone, roll: Double, pitch: Double) -> Bool {
        guard let region = regions[zone.rawValue] else { return false }
        return zip(region.centers, region.gains).contains { center, gain in
            let rollDistance = Self.wrap(roll - center[0]) / gain[0]
            let pitchDistance = (pitch - center[1]) / gain[1]
            return rollDistance * rollDistance + pitchDistance * pitchDistance <= threshold * threshold
        }
    }

    private struct Key: CodingKey {
        var stringValue: String
        var intValue: Int? { nil }
        init(stringValue: String) { self.stringValue = stringValue }
        init?(intValue: Int) { return nil }
    }
}

struct HumCalibration {
    let scales: SIMD3<Double>
    let accelerationBias: SIMD3<Double>
    let rotationBias: SIMD3<Double>

    static let requests: [UInt8] = [0x43, 0x47, 0x48]

    static func readVector(_ data: Data) -> SIMD3<Double>? {
        guard data.count >= 13 else { return nil }
        let bytes = Array(data)
        let axes = (0..<3).map { axis -> Double in
            let offset = 1 + axis * 4
            let word = UInt32(bytes[offset]) | (UInt32(bytes[offset + 1]) << 8)
                | (UInt32(bytes[offset + 2]) << 16) | (UInt32(bytes[offset + 3]) << 24)
            return Double(Float(bitPattern: word))
        }
        guard axes.allSatisfy(\.isFinite) else { return nil }
        return SIMD3(axes[0], axes[1], axes[2])
    }
}

struct HumOrientationFilter {
    private var rotation: simd_quatd?
    private var integral = SIMD3<Double>.zero
    private var window: [(acceleration: SIMD3<Double>, gyro: SIMD3<Double>)] = []
    private var lastSequence: UInt16?

    mutating func add(_ data: Data, calibration: HumCalibration) -> SIMD3<Double>? {
        guard data.count == 20 else { return nil }
        let bytes = Array(data)
        func word(_ offset: Int) -> UInt16 {
            UInt16(bytes[offset]) | (UInt16(bytes[offset + 1]) << 8)
        }
        func axes(_ offset: Int) -> SIMD3<Double> {
            SIMD3(Double(Int16(bitPattern: word(offset))),
                  Double(Int16(bitPattern: word(offset + 2))),
                  Double(Int16(bitPattern: word(offset + 4))))
        }

        let sequence = word(0)
        if let lastSequence {
            let step = sequence &- lastSequence
            if step == 0 { return nil }
            if step != 1 { self = Self() }
        }
        lastSequence = sequence
        let acceleration = axes(2) * calibration.scales.x - calibration.accelerationBias
        let gyro = (axes(8) * calibration.scales.y - calibration.rotationBias) * (.pi / 180_000)
        window.append((acceleration, gyro))
        guard window.count == 25 else { return nil }

        if rotation == nil {
            let gravity = window.prefix(15).reduce(SIMD3<Double>.zero) { $0 + $1.acceleration }
            let roll = atan2(gravity.y, gravity.z)
            let pitch = -atan2(gravity.x, hypot(gravity.y, gravity.z))
            rotation = simd_quatd(angle: pitch, axis: SIMD3(0, 1, 0))
                * simd_quatd(angle: roll, axis: SIMD3(1, 0, 0))
        }
        guard var rotation else { return nil }
        var sum = SIMD3<Double>.zero
        var lastAngles: SIMD3<Double>?
        for sample in window {
            let halfStep = 0.01
            var gyro = sample.gyro
            if simd_length_squared(sample.acceleration) > 0 {
                let halfGravity = rotation.inverse.act(SIMD3<Double>(0, 0, 0.5))
                let error = simd_cross(simd_normalize(sample.acceleration), halfGravity)
                integral += error * 0.002
                gyro += error + integral
            }
            let delta = rotation * simd_quatd(ix: gyro.x, iy: gyro.y, iz: gyro.z, r: 0)
            rotation = simd_normalize(simd_quatd(vector: rotation.vector + delta.vector * halfStep))
            let w = rotation.real
            let x = rotation.imag.x, y = rotation.imag.y, z = rotation.imag.z
            var angles = SIMD3(atan2(2 * (w * x + y * z), 1 - 2 * (x * x + y * y)),
                               asin(max(-1, min(1, 2 * (w * y - z * x)))),
                               atan2(2 * (w * z + x * y), 1 - 2 * (y * y + z * z))) * (180 / .pi)
            if let lastAngles {
                for axis in 0..<3 {
                    angles[axis] = lastAngles[axis] + HumZoneModel.wrap(angles[axis] - lastAngles[axis])
                }
            }
            sum += angles
            lastAngles = angles
        }
        self.rotation = rotation
        window.removeAll(keepingCapacity: true)
        let average = sum / 25
        return SIMD3(HumZoneModel.wrap(average.x), HumZoneModel.wrap(average.y), average.z)
    }
}
