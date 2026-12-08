
import Foundation

enum Stem: String, CaseIterable, Codable, Hashable, Identifiable {
    case vocals
    case drums
    case bass
    case other

    var id: String { rawValue }

    var title: String {
        switch self {
        case .vocals: return "Vocals"
        case .drums: return "Drums"
        case .bass: return "Bass"
        case .other: return "Other"
        }
    }

    var modelIndex: Int {
        switch self {
        case .drums: return 0
        case .bass: return 1
        case .other: return 2
        case .vocals: return 3
        }
    }
}
