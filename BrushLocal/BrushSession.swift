import Foundation

struct BrushSession: Codable, Identifiable {
    var id = UUID()
    let date: Date
    let duration: Double
    var coverage: Double?
}
