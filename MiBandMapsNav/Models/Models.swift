import Foundation
import CoreLocation

enum ManeuverType: String, Codable, CaseIterable {
    case straight
    case turnLeft
    case turnRight
    case slightLeft
    case slightRight
    case sharpLeft
    case sharpRight
    case uTurn
    case roundabout
    case merge
    case ramp
    case arrive

    var emoji: String {
        switch self {
        case .straight: return "⬆️"
        case .turnLeft: return "⬅️"
        case .turnRight: return "➡️"
        case .slightLeft: return "↖️"
        case .slightRight: return "↗️"
        case .sharpLeft: return "↙️"
        case .sharpRight: return "↘️"
        case .uTurn, .roundabout: return "🔄"
        case .merge, .ramp: return "⤴️"
        case .arrive: return "🏁"
        }
    }

    var shortActionLabel: String {
        switch self {
        case .straight: return "Đi thẳng"
        case .turnLeft: return "Rẽ trái"
        case .turnRight: return "Rẽ phải"
        case .slightLeft: return "Chếch trái"
        case .slightRight: return "Chếch phải"
        case .sharpLeft: return "Ngoặt trái"
        case .sharpRight: return "Ngoặt phải"
        case .uTurn: return "Quay đầu"
        case .roundabout: return "Vào vòng xuyến"
        case .merge: return "Nhập làn"
        case .ramp: return "Lên/xuống nhánh"
        case .arrive: return "Đến đích"
        }
    }

    static func from(googleManeuver: String?, instruction: String) -> ManeuverType {
        if let maneuver = googleManeuver?.lowercased() {
            switch maneuver {
            case "turn-left": return .turnLeft
            case "turn-right": return .turnRight
            case "turn-slight-left", "keep-left", "fork-left": return .slightLeft
            case "turn-slight-right", "keep-right", "fork-right": return .slightRight
            case "turn-sharp-left": return .sharpLeft
            case "turn-sharp-right": return .sharpRight
            case "uturn-left", "uturn-right": return .uTurn
            case "roundabout-left", "roundabout-right": return .roundabout
            case "merge": return .merge
            case "ramp-left", "ramp-right": return .ramp
            case "straight": return .straight
            default: break
            }
        }

        let lower = instruction.lowercased()
        if lower.contains("vòng xuyến") || lower.contains("bùng binh") || lower.contains("roundabout") {
            return .roundabout
        }
        if lower.contains("quay đầu") || lower.contains("u-turn") {
            return .uTurn
        }
        if lower.contains("chếch sang trái") || lower.contains("lệch trái") || lower.contains("slight left") || lower.contains("keep left") {
            return .slightLeft
        }
        if lower.contains("chếch sang phải") || lower.contains("lệch phải") || lower.contains("slight right") || lower.contains("keep right") {
            return .slightRight
        }
        if lower.contains("rẽ ngoặt trái") || lower.contains("sharp left") {
            return .sharpLeft
        }
        if lower.contains("rẽ ngoặt phải") || lower.contains("sharp right") {
            return .sharpRight
        }
        if lower.contains("rẽ trái") || lower.contains("quẹo trái") || lower.contains("turn left") {
            return .turnLeft
        }
        if lower.contains("rẽ phải") || lower.contains("quẹo phải") || lower.contains("turn right") {
            return .turnRight
        }
        if lower.contains("nhập làn") || lower.contains("merge") {
            return .merge
        }
        if lower.contains("đích") || lower.contains("arrive") || lower.contains("destination") {
            return .arrive
        }
        return .straight
    }
}

struct NavigationStep: Identifiable, Equatable {
    let id: UUID
    let index: Int
    let instruction: String
    let streetName: String
    let maneuver: ManeuverType
    let distanceMeters: Int
    let startCoordinate: CLLocationCoordinate2D
    let endCoordinate: CLLocationCoordinate2D

    init(
        id: UUID = UUID(),
        index: Int,
        instruction: String,
        streetName: String,
        maneuver: ManeuverType,
        distanceMeters: Int,
        startCoordinate: CLLocationCoordinate2D,
        endCoordinate: CLLocationCoordinate2D
    ) {
        self.id = id
        self.index = index
        self.instruction = instruction
        self.streetName = streetName
        self.maneuver = maneuver
        self.distanceMeters = distanceMeters
        self.startCoordinate = startCoordinate
        self.endCoordinate = endCoordinate
    }

    static func == (lhs: NavigationStep, rhs: NavigationStep) -> Bool {
        lhs.id == rhs.id &&
        lhs.index == rhs.index &&
        lhs.instruction == rhs.instruction &&
        lhs.streetName == rhs.streetName &&
        lhs.maneuver == rhs.maneuver &&
        lhs.distanceMeters == rhs.distanceMeters
    }

    var compactActionTitle: String {
        if !streetName.isEmpty {
            return streetName
        }
        return maneuver.shortActionLabel
    }

    func formattedBandTitle(remainingMeters: Int, isArrived: Bool = false) -> String {
        if isArrived || maneuver == .arrive {
            return "🏁 Đã đến đích!"
        }
        let distText = DistanceFormatter.compact(meters: remainingMeters)
        if !streetName.isEmpty {
            return "\(maneuver.emoji) \(distText) • \(maneuver.shortActionLabel) \(streetName)"
        }
        return "\(maneuver.emoji) \(distText) • \(maneuver.shortActionLabel)"
    }

    func formattedBandBody(remainingMeters: Int, isArrived: Bool = false) -> String {
        if isArrived || maneuver == .arrive {
            return instruction.isEmpty ? "Bạn đã tới điểm đến." : instruction
        }
        return "\(maneuver.emoji) \(DistanceFormatter.compact(meters: remainingMeters)) • \(instruction)"
    }
}

enum AlertMilestone: String, CaseIterable, Hashable {
    case passedTurn = "passed_turn"
    case m300 = "300m"
    case m100 = "100m"
    case m30 = "30m"
    case arrived = "arrived"

    var displayName: String {
        switch self {
        case .passedTurn: return "Qua ngã rẽ"
        case .m300: return "Mốc 300m"
        case .m100: return "Mốc 100m"
        case .m30: return "Mốc 30m"
        case .arrived: return "Đến đích"
        }
    }
}

enum TravelMode: String, CaseIterable, Identifiable {
    case driving
    case twoWheeler = "two_wheeler"
    case walking

    var id: String { rawValue }

    var displayName: String {
        switch self {
        case .driving: return "Ô tô"
        case .twoWheeler: return "Xe máy"
        case .walking: return "Đi bộ"
        }
    }

    var googleAPIMode: String {
        switch self {
        case .driving: return "driving"
        case .twoWheeler: return "driving" // Google Directions public API uses driving/walking/bicycling/transit
        case .walking: return "walking"
        }
    }
}

enum RouteSource: String {
    case simulation = "Giả lập (Mock Route)"
    case googleMaps = "Google Directions API"
    case appleMapsFallback = "Apple Maps (Fallback)"
}

struct BLEDeviceInfo: Identifiable, Equatable {
    let id: UUID
    let name: String
    let rssi: Int
    let isSystemConnected: Bool
    let isMiBandCandidate: Bool
}

struct NotificationLogEntry: Identifiable, Equatable {
    let id = UUID()
    let timestamp: Date
    let title: String
    let body: String
    let milestoneLabel: String
}

enum DistanceFormatter {
    static func compact(meters: Int) -> String {
        let clamped = max(0, meters)
        if clamped >= 1000 {
            let km = Double(clamped) / 1000.0
            return String(format: "%.1fkm", km)
        }
        return "\(clamped)m"
    }
}
