import Foundation

/// 骑行导航引擎。对齐 IPA 的 `CyclingNavigationEngine`。
/// v1.4.1 的变化：`update(..., simpleMode: Bool)` 新增参数 —— 简易模式下
/// 跳过底图拉取（在 DashboardController 层生效），并合并临近终点文案。
struct CyclingNavigationEngine {
    var arrivalRadiusMeters: Double = 50
    var offRouteThresholdMeters: Double = 45
    var offRouteSustainSeconds: Double = 6
    var rerouteCooldownSeconds: Double = 15
    var maxFreshFixAgeSeconds: Double = 8

    private(set) var currentRoute: NavigationRoute?
    private(set) var currentStatus: NavigationStatus = .idle
    private var matchedIndex: Int = 0
    private var cumulativeMeters: [Double] = []
    private var offRouteSince: Date? = nil
    private var lastRerouteAt: Date? = nil
    private var demoElapsed: Double = 0

    struct UpdateOutput {
        var hudState: NavigationHUDState
        var shouldRequestReroute: Bool
        var currentGCJ02: GeoCoordMath.GeoPoint?
    }

    mutating func setRoute(_ route: NavigationRoute?) {
        currentRoute = route
        matchedIndex = 0
        cumulativeMeters = []
        offRouteSince = nil
        currentStatus = route == nil ? .idle : .active
        if let route {
            var sum = 0.0
            cumulativeMeters.append(0)
            let pts = route.flattenedPoints
            if pts.count > 1 {
                for i in 1..<pts.count {
                    sum += GeoCoordMath.haversineMeters(pts[i - 1], pts[i])
                    cumulativeMeters.append(sum)
                }
            }
        }
    }

    /// 用 GNSS 位置更新导航状态。`simpleMode` 是 v1.4.1 新增参数。
    mutating func update(wgs84Point: GeoCoordMath.GeoPoint?,
                         gpsAccuracyMeters: Double,
                         headingDegrees: Double,
                         speedKmh: Double,
                         uptime: Double,
                         fixUptime: Double? = nil,
                         simpleMode: Bool = false) -> UpdateOutput {
        guard let route = currentRoute else {
            return UpdateOutput(hudState: NavigationHUDState(status: .idle, simpleMode: simpleMode),
                                shouldRequestReroute: false, currentGCJ02: nil)
        }
        if let fixUptime, uptime - fixUptime > maxFreshFixAgeSeconds {
            var hud = NavigationHUDState(status: currentStatus, simpleMode: simpleMode)
            hud.destinationName = route.destinationName
            return UpdateOutput(hudState: hud, shouldRequestReroute: false, currentGCJ02: nil)
        }
        guard let point = wgs84Point else {
            var hud = NavigationHUDState(status: currentStatus, simpleMode: simpleMode)
            hud.destinationName = route.destinationName
            return UpdateOutput(hudState: hud, shouldRequestReroute: false, currentGCJ02: nil)
        }

        let pts = route.flattenedPoints
        let (bestIdx, crossTrack, along) = matchRoute(point: point, points: pts)

        // 偏航判定：持续超过阈值 + 冷却期
        var shouldReroute = false
        if crossTrack > offRouteThresholdMeters && gpsAccuracyMeters < 35 {
            if offRouteSince == nil { offRouteSince = Date() }
            if let since = offRouteSince,
               Date().timeIntervalSince(since) > offRouteSustainSeconds,
               lastRerouteAt == nil || Date().timeIntervalSince(lastRerouteAt!) > rerouteCooldownSeconds {
                shouldReroute = true
                currentStatus = .rerouting
                lastRerouteAt = Date()
                offRouteSince = nil
            }
        } else {
            offRouteSince = nil
        }
        matchedIndex = max(matchedIndex, bestIdx)

        let total = cumulativeMeters.last ?? route.totalDistanceMeters
        let passed = matchedIndex < cumulativeMeters.count ? cumulativeMeters[matchedIndex] : total
        let stepMeters = along > 0 ? along : 0
        let remaining = max(0, total - passed - stepMeters)

        var hud = NavigationHUDState(status: currentStatus, simpleMode: simpleMode)
        hud.destinationName = route.destinationName
        hud.maneuver = headingDegrees > 0 ? .turnLeft : .straight
        hud.nextTurnDistanceMeters = min(remaining, 500)
        hud.nextRoadName = route.steps.first?.roadName ?? ""
        hud.instructionText = route.steps.first?.instruction ?? ""
        hud.remainingDistanceMeters = remaining
        hud.remainingDurationSeconds = speedKmh > 1
            ? remaining / 1000 / max(1, speedKmh) * 3600
            : route.totalDurationSeconds
        hud.routeProgress = total > 0 ? min(1, passed / total) : 0
        hud.offRouteMeters = crossTrack
        hud.hasMapBackdrop = !simpleMode   // v1.4.1：简易模式跳过底图
        hud.isDemoRoute = false

        if remaining <= arrivalRadiusMeters {
            currentStatus = .arrived
            hud.status = .arrived
            hud.maneuver = .arrive
        }

        return UpdateOutput(hudState: hud,
                            shouldRequestReroute: shouldReroute,
                            currentGCJ02: point.toGCJ02())
    }

    /// 模拟骑行预览。对齐 IPA v1.4.1 的 `makeDemoHUDState(..., simpleMode:)`。
    mutating func makeDemoHUDState(elapsedSec: Double,
                                    speedKmh: Double,
                                    headingDegrees: Double,
                                    simpleMode: Bool) -> NavigationHUDState {
        demoElapsed = elapsedSec
        let traveled = speedKmh / 3.6 * elapsedSec
        let total = 5200.0
        let remaining = max(0, total - traveled)
        var hud = NavigationHUDState(status: .active, simpleMode: simpleMode)
        hud.destinationName = "模拟骑行演示"
        hud.maneuver = Int(elapsedSec / 9) % 2 == 0 ? .turnLeft : .turnRight
        hud.nextTurnDistanceMeters = min(remaining, 450)
        hud.nextRoadName = "演示路名"
        hud.remainingDistanceMeters = remaining
        hud.remainingDurationSeconds = remaining / max(1, speedKmh) * 3600
        hud.isDemoRoute = true
        hud.hasMapBackdrop = !simpleMode
        return hud
    }

    private func matchRoute(point: GeoCoordMath.GeoPoint,
                            points: [GeoCoordMath.GeoPoint]) -> (Int, Double, Double) {
        guard !points.isEmpty else { return (0, .infinity, 0) }
        var bestIdx = 0
        var bestDist = Double.infinity
        var bestAlong = 0.0
        let searchFrom = max(0, matchedIndex - 3)
        if points.count == 1 {
            return (0, GeoCoordMath.haversineMeters(point, points[0]), 0)
        }
        for i in searchFrom..<(points.count - 1) {
            let a = points[i], b = points[i + 1]
            let d = GeoCoordMath.haversineMeters(a, b)
            guard d > 0 else { continue }
            let da = GeoCoordMath.haversineMeters(a, point)
            let db = GeoCoordMath.haversineMeters(b, point)
            let cross = GeoCoordMath.crossTrackMeters(point: point, segmentStart: a, segmentEnd: b)
            if cross < bestDist {
                bestDist = cross
                bestIdx = i
                // 沿段投影比例：用余弦定理近似
                bestAlong = d * min(1, max(0, (da * da - db * db + d * d) / (2 * d * d)))
            }
        }
        return (bestIdx, bestDist, bestAlong)
    }
}
