import Foundation

/// 坐标与墨卡托投影工具。对齐 IPA 的 `GeoCoordMath`
/// （MercatorPixel / QuantizedTileCell / haversineMeters）。
struct GeoCoordMath {
    struct GeoPoint: Codable, Equatable {
        var latitude: Double   // WGS84
        var longitude: Double

        /// 高德 Web 服务使用 GCJ-02；偏移量在境内约数百米，导航必须转换。
        func toGCJ02() -> GeoPoint {
            guard outOfChina(self) == false else { return self }
            let (lat, lon) = GeoCoordMath.wgs84ToGCJ02(latitude, longitude)
            return GeoPoint(latitude: lat, longitude: lon)
        }

        func toWGS84() -> GeoPoint {
            guard outOfChina(self) == false else { return self }
            let (lat, lon) = GeoCoordMath.gcj02ToWGS84(latitude, longitude)
            return GeoPoint(latitude: lat, longitude: lon)
        }
    }

    struct MercatorPixel: Equatable {
        var x: Double
        var y: Double
    }

    static func mercator(_ p: GeoPoint, zoom: Int) -> MercatorPixel {
        let scale = 256.0 * pow(2.0, Double(zoom))
        let x = (p.longitude + 180.0) / 360.0 * scale
        let latRad = p.latitude * .pi / 180
        let y = (1.0 - log(tan(latRad) + 1.0 / cos(latRad)) / .pi) / 2.0 * scale
        return MercatorPixel(x: x, y: y)
    }

    static func haversineMeters(_ a: GeoPoint, _ b: GeoPoint) -> Double {
        let r = 6371000.0
        let dLat = (b.latitude - a.latitude) * .pi / 180
        let dLon = (b.longitude - a.longitude) * .pi / 180
        let lat1 = a.latitude * .pi / 180
        let lat2 = b.latitude * .pi / 180
        let h = sin(dLat / 2) * sin(dLat / 2)
            + cos(lat1) * cos(lat2) * sin(dLon / 2) * sin(dLon / 2)
        return 2 * r * atan2(sqrt(h), sqrt(1 - h))
    }

    static func bearingDegrees(from a: GeoPoint, to b: GeoPoint) -> Double {
        let lat1 = a.latitude * .pi / 180
        let lat2 = b.latitude * .pi / 180
        let dLon = (b.longitude - a.longitude) * .pi / 180
        let y = sin(dLon) * cos(lat2)
        let x = cos(lat1) * sin(lat2) - sin(lat1) * cos(lat2) * cos(dLon)
        return (atan2(y, x) * 180 / .pi + 360).truncatingRemainder(dividingBy: 360)
    }

    /// 点到线段的投影距离（米），用于路线匹配 crossTrackMeters。
    static func crossTrackMeters(point: GeoPoint,
                                  segmentStart: GeoPoint,
                                  segmentEnd: GeoPoint) -> Double {
        let d = haversineMeters(segmentStart, segmentEnd)
        guard d > 0 else { return haversineMeters(point, segmentStart) }
        let dStart = haversineMeters(segmentStart, point)
        let dEnd = haversineMeters(segmentEnd, point)
        let s = (dStart + d + dEnd) / 2
        let area = max(0, s * (s - dStart) * (s - d) * (s - dEnd)).squareRoot()
        return 2 * area / d
    }

    // MARK: - WGS84 / GCJ-02 互转（高德必需）

    private static let a = 6378245.0
    private static let ee = 0.00669342162296594323

    private static func outOfChina(_ p: GeoPoint) -> Bool {
        p.longitude < 73.66 || p.longitude > 135.05 || p.latitude < 3.86 || p.latitude > 53.55
    }

    private static func transformLat(_ x: Double, _ y: Double) -> Double {
        var ret = -100.0 + 2.0 * x + 3.0 * y + 0.2 * y * y
            + 0.1 * x * y + 0.2 * sqrt(abs(x))
        ret += (20.0 * sin(6.0 * x * .pi) + 20.0 * sin(2.0 * x * .pi)) * 2.0 / 3.0
        ret += (20.0 * sin(y * .pi) + 40.0 * sin(y / 3.0 * .pi)) * 2.0 / 3.0
        ret += (160.0 * sin(y / 12.0 * .pi) + 320.0 * sin(y * .pi / 30.0)) * 2.0 / 3.0
        return ret
    }

    private static func transformLon(_ x: Double, _ y: Double) -> Double {
        var ret = 300.0 + x + 2.0 * y + 0.1 * x * x
            + 0.1 * x * y + 0.1 * sqrt(abs(x))
        ret += (20.0 * sin(6.0 * x * .pi) + 20.0 * sin(2.0 * x * .pi)) * 2.0 / 3.0
        ret += (20.0 * sin(x * .pi) + 40.0 * sin(x / 3.0 * .pi)) * 2.0 / 3.0
        ret += (150.0 * sin(x / 12.0 * .pi) + 300.0 * sin(x / 30.0 * .pi)) * 2.0 / 3.0
        return ret
    }

    private static func wgs84ToGCJ02(_ lat: Double, _ lon: Double) -> (Double, Double) {
        var dLat = transformLat(lon - 105.0, lat - 35.0)
        var dLon = transformLon(lon - 105.0, lat - 35.0)
        let radLat = lat / 180.0 * .pi
        var magic = sin(radLat)
        magic = 1 - ee * magic * magic
        let sqrtMagic = sqrt(magic)
        dLat = (dLat * 180.0) / ((a * (1 - ee)) / (magic * sqrtMagic) * .pi)
        dLon = (dLon * 180.0) / (a / sqrtMagic * cos(radLat) * .pi)
        return (lat + dLat, lon + dLon)
    }

    private static func gcj02ToWGS84(_ lat: Double, _ lon: Double) -> (Double, Double) {
        let (gLat, gLon) = wgs84ToGCJ02(lat, lon)
        return (lat * 2 - gLat, lon * 2 - gLon)
    }
}
