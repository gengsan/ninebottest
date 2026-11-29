import Foundation

enum NavigationStatus: String, Codable {
    case idle
    case planning
    case active
    case rerouting
    case arrived
    case failed
}

enum NavigationTravelMode: String, Codable {
    case cycling = "cycling"
    case driving = "driving"
    case walking = "walking"
}

enum NavigationManeuver: Int, Codable {
    case straight = 0
    case turnLeft = 1
    case turnRight = 2
    case slightLeft = 3
    case slightRight = 4
    case sharpLeft = 5
    case sharpRight = 6
    case uturn = 7
    case roundabout = 8
    case arrive = 9
    case depart = 10
}

struct NavigationPOI: Codable, Equatable {
    var name: String
    var address: String
    var latitude: Double
    var longitude: Double
    var id: String?
}

struct NavigationRouteStep: Codable {
    var instruction: String
    var roadName: String
    var maneuver: NavigationManeuver
    var distanceMeters: Double
    var durationSeconds: Double
    var polyline: [GeoCoordMath.GeoPoint]
}

struct NavigationRoute: Codable {
    var steps: [NavigationRouteStep]
    var totalDistanceMeters: Double
    var totalDurationSeconds: Double
    var destinationName: String

    var flattenedPoints: [GeoCoordMath.GeoPoint] {
        steps.flatMap { $0.polyline }
    }
}

/// 导航 HUD 状态。对齐 IPA `NavigationHUDState`；
/// v1.4.1 新增字段 `simpleMode`（符号实证）。
struct NavigationHUDState: Equatable {
    var status: NavigationStatus = .idle
    var travelMode: NavigationTravelMode = .cycling
    var destinationName: String = ""
    var maneuver: NavigationManeuver = .straight
    var nextTurnDistanceMeters: Double = 0
    var nextRoadName: String = ""
    var instructionText: String = ""
    var remainingDistanceMeters: Double = 0
    var remainingDurationSeconds: Double = 0
    var routeProgress: Double = 0
    var offRouteMeters: Double = 0
    var hasMapBackdrop: Bool = false
    var isDemoRoute: Bool = false
    var simpleMode: Bool = false

    var isActive: Bool {
        status == .active || status == .rerouting
    }

    /// 临近终点：IPA v1.4.1 的「即将到达终点」合并逻辑。
    var isArriving: Bool {
        remainingDistanceMeters > 0 && remainingDistanceMeters < 300
    }

    var nextTurnDistanceText: String {
        if nextTurnDistanceMeters >= 1000 {
            return String(format: "%.1fkm", nextTurnDistanceMeters / 1000)
        }
        return "\(Int(nextTurnDistanceMeters.rounded()))米"
    }

    var maneuverText: String {
        switch maneuver {
        case .turnLeft: return "左转"
        case .turnRight: return "右转"
        case .slightLeft: return "向左"
        case .slightRight: return "向右"
        case .sharpLeft: return "急左转"
        case .sharpRight: return "急右转"
        case .uturn: return "掉头"
        case .roundabout: return "环岛"
        case .arrive: return "到达"
        case .depart: return "出发"
        case .straight: return "直行"
        }
    }

    var arrowGlyph: String {
        switch maneuver {
        case .turnLeft, .sharpLeft, .slightLeft: return "↰"
        case .turnRight, .sharpRight, .slightRight: return "↱"
        case .uturn: return "↶"
        case .arrive: return "◆"
        case .roundabout: return "⟳"
        default: return "↑"
        }
    }
}
