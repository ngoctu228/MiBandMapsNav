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
        case .slightRight: return "⤴️"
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
        case .ramp: return "Rẽ nhánh"
        case .arrive: return "Tới đích"
        }
    }

    /// Key sent inside JSON `dir` to `MiBandNav.rpk` (`navCore.js` `DIR_META`).
    var rpkDirKey: String {
        switch self {
        case .straight: return "straight"
        case .turnLeft: return "turn_left"
        case .turnRight: return "turn_right"
        case .slightLeft: return "slight_left"
        case .slightRight: return "slight_right"
        case .sharpLeft: return "sharp_left"
        case .sharpRight: return "sharp_right"
        case .uTurn: return "u_turn"
        case .roundabout: return "roundabout"
        case .merge: return "merge"
        case .ramp: return "ramp"
        case .arrive: return "arrive"
        }
    }

    var bandArrowSymbol: String {
        switch self {
        case .straight: return "↑"
        case .turnLeft: return "←"
        case .turnRight: return "→"
        case .slightLeft: return "↖"
        case .slightRight: return "↗"
        case .sharpLeft: return "↙"
        case .sharpRight: return "↘"
        case .uTurn: return "↺"
        case .roundabout: return "↻"
        case .merge, .ramp: return "⤴"
        case .arrive: return "★"
        }
    }

    /// Ultra-short 1-2 word uppercase action optimized for 0.5s glance on Mi Band 8 Pro.
    var bandActionUppercase: String {
        switch self {
        case .straight: return "ĐI THẲNG"
        case .turnLeft: return "RẼ TRÁI"
        case .turnRight: return "RẼ PHẢI"
        case .slightLeft: return "CHẾCH TRÁI"
        case .slightRight: return "CHẾCH PHẢI"
        case .sharpLeft: return "NGOẶT TRÁI"
        case .sharpRight: return "NGOẶT PHẢI"
        case .uTurn: return "QUAY ĐẦU"
        case .roundabout: return "VÒNG XUYẾN"
        case .merge: return "NHẬP LÀN"
        case .ramp: return "RẼ NHÁNH"
        case .arrive: return "TỚI ĐÍCH"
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

    var cleanedStreetName: String {
        let source = streetName.isEmpty ? instruction : streetName
        return StreetNameCleaner.clean(source)
    }

    func formattedBandTitle(remainingMeters: Int, isArrived: Bool = false) -> String {
        if isArrived && remainingMeters <= 15 {
            return "🏁 ĐÃ TỚI ĐÍCH"
        }
        let distText = DistanceFormatter.compact(meters: remainingMeters)
        if isArrived || maneuver == .arrive {
            return "🏁 \(distText) • TỚI ĐÍCH"
        }
        return "\(maneuver.emoji) \(distText) • \(maneuver.bandActionUppercase)"
    }

    func formattedBandBody(
        remainingMeters: Int,
        remainingToDestinationMeters: Int? = nil,
        isArrived: Bool = false
    ) -> String {
        let cleaned = cleanedStreetName
        if isArrived || maneuver == .arrive {
            return cleaned.isEmpty ? "Bạn đã tới đích" : cleaned
        }

        let lower = cleaned.lowercased()
        let primaryLine: String
        if cleaned.isEmpty {
            primaryLine = maneuver.shortActionLabel
        } else if lower.hasPrefix("ngã ")
            || lower.hasPrefix("vòng xuyến")
            || lower.hasPrefix("bùng binh")
            || lower.hasPrefix("cầu ")
            || lower.hasPrefix("hầm ") {
            primaryLine = cleaned
        } else {
            primaryLine = "Vào: \(cleaned)"
        }

        if let destMeters = remainingToDestinationMeters,
           destMeters > remainingMeters + 50,
           primaryLine.count <= 24 {
            return "\(primaryLine) • Đích \(DistanceFormatter.compact(meters: destMeters))"
        }
        return primaryLine
    }
}

enum StreetNameCleaner {
    static func clean(_ raw: String) -> String {
        var text = raw
            .replacingOccurrences(of: "\\s+", with: " ", options: .regularExpression)
            .trimmingCharacters(in: .whitespacesAndNewlines)

        // Split multi-part instructions/addresses and keep the primary road or landmark
        if let bulletRange = text.range(of: " • ") {
            text = String(text[..<bulletRange.lowerBound])
        }

        let parts = text
            .split(separator: ",")
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !isAdministrativeClutter($0) }

        text = parts.first ?? text

        // Strip common leading Vietnamese/English verb prefixes
        let actionPrefixes = [
            "đi thẳng theo ", "đi thẳng vào ", "tiếp tục theo ", "tiếp tục vào ",
            "rẽ trái vào ", "rẽ phải vào ", "quẹo trái vào ", "quẹo phải vào ",
            "chếch sang trái vào ", "chếch sang phải vào ", "chếch trái vào ", "chếch phải vào ",
            "rẽ ngoặt trái vào ", "rẽ ngoặt phải vào ", "quay đầu tại ",
            "vào vòng xuyến, đi theo ", "về hướng ", "đi qua ", "lên ", "vào ", "theo ",
            "đã đến ", "điểm đến nằm bên phải: ", "điểm đến nằm bên trái: ",
            "turn left onto ", "turn right onto ", "continue onto ", "head toward "
        ]
        for prefix in actionPrefixes {
            if text.lowercased().hasPrefix(prefix) {
                text = String(text.dropFirst(prefix.count))
                break
            }
        }

        // Remove redundant road type words at the beginning
        let roadPrefixes = ["đường ", "phố ", "đ. ", "road ", "street "]
        for prefix in roadPrefixes {
            if text.lowercased().hasPrefix(prefix) {
                text = String(text.dropFirst(prefix.count))
                break
            }
        }

        // Remove trailing postal codes & country names if attached without comma
        text = text
            .replacingOccurrences(of: #"\b(Việt Nam|Vietnam)\b"#, with: "", options: [.regularExpression, .caseInsensitive])
            .replacingOccurrences(of: #"\b\d{5,6}\b"#, with: "", options: .regularExpression)
            .replacingOccurrences(of: "\\s+", with: " ", options: .regularExpression)
            .trimmingCharacters(in: CharacterSet.whitespacesAndNewlines.union(CharacterSet(charactersIn: ".,:-")))

        if text.count > 34 {
            let truncated = String(text.prefix(33)).trimmingCharacters(in: .whitespaces)
            return "\(truncated)…"
        }
        return text
    }

    private static func isAdministrativeClutter(_ segment: String) -> Bool {
        let lower = segment.lowercased()
        if lower == "việt nam" || lower == "vietnam" {
            return true
        }
        if segment.range(of: #"^\d{5,6}$"#, options: .regularExpression) != nil {
            return true
        }
        let adminPrefixes = [
            "phường ", "xã ", "thị trấn ", "quận ", "huyện ", "thị xã ",
            "thành phố ", "tp.", "tp ", "tỉnh ", "p.", "q.", "h.",
            "ward ", "district ", "province "
        ]
        return adminPrefixes.contains { lower.hasPrefix($0) }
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

    var osrmProfile: String {
        switch self {
        case .driving, .twoWheeler: return "driving"
        case .walking: return "foot"
        }
    }
}

enum RouteProvider: String, CaseIterable, Identifiable {
    case auto = "auto"
    case osrm = "osrm"
    case appleMaps = "apple_maps"
    case googleMaps = "google_maps"

    var id: String { rawValue }

    var displayName: String {
        switch self {
        case .auto: return "Tự động (OSM + Apple)"
        case .osrm: return "OpenStreetMap (Miễn phí)"
        case .appleMaps: return "Apple Maps (Miễn phí)"
        case .googleMaps: return "Google Maps (Link / Key)"
        }
    }

    var shortBadge: String {
        switch self {
        case .auto: return "Auto"
        case .osrm: return "OSRM"
        case .appleMaps: return "Apple"
        case .googleMaps: return "Google"
        }
    }
}

enum RouteSource: String {
    case simulation = "Giả lập (Mock Route)"
    case osrm = "OpenStreetMap (OSRM)"
    case googleMaps = "Google Directions API"
    case appleMapsFallback = "Apple Maps"

    var shortTag: String {
        switch self {
        case .simulation: return "MOCK"
        case .osrm: return "OSRM"
        case .googleMaps: return "GMAP"
        case .appleMapsFallback: return "AMAP"
        }
    }
}

struct PlaceSuggestion: Identifiable, Equatable {
    let id = UUID()
    let title: String
    let subtitle: String
    let coordinate: CLLocationCoordinate2D
    let sourceLabel: String

    static func == (lhs: PlaceSuggestion, rhs: PlaceSuggestion) -> Bool {
        lhs.id == rhs.id
    }

    var queryString: String {
        "\(coordinate.latitude),\(coordinate.longitude)"
    }
}

struct BLEDeviceInfo: Identifiable, Equatable {
    let id: UUID
    let name: String
    let rssi: Int
    let isSystemConnected: Bool
    let isMiBandCandidate: Bool
}

struct GATTCharacteristicInfo: Identifiable, Equatable {
    var id: String { uuid }
    let uuid: String
    let serviceUUID: String
    let propertiesDescription: String
    let canRead: Bool
    let canWrite: Bool
    let canWriteWithoutResponse: Bool
    let canNotify: Bool
    let isNotifying: Bool
    let lastValueHex: String?
    let isXiaomiProtobufEndpoint: Bool
}

struct GATTServiceInfo: Identifiable, Equatable {
    var id: String { uuid }
    let uuid: String
    let isPrimary: Bool
    let characteristics: [GATTCharacteristicInfo]
}

struct BLEPacketLogEntry: Identifiable, Equatable {
    enum Direction: String {
        case tx = "TX"
        case rx = "RX"
        case info = "INFO"
    }

    let id = UUID()
    let timestamp: Date
    let direction: Direction
    let characteristicUUID: String
    let hexPayload: String
    let note: String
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
