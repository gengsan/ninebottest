import Foundation

/// 高德 Web 服务客户端。对齐 IPA 的 `AmapWebServiceClient`。
/// 注意：申请 key 时必须选「Web服务」类型，IP 白名单留空。
final class AmapWebServiceClient {
    enum AmapError: LocalizedError {
        case missingKey
        case invalidResponse
        case apiError(String, String)

        var errorDescription: String? {
            switch self {
            case .missingKey: return "未配置高德 Web 服务 key"
            case .invalidResponse: return "高德返回数据格式异常"
            case let .apiError(code, message): return "高德错误 \(code): \(message)"
            }
        }
    }

    private let key: String
    private let session: URLSession
    private let baseURL = "https://restapi.amap.com/v3"

    init(key: String, session: URLSession = .shared) {
        self.key = key
        self.session = session
    }

    /// 输入提示 / POI 搜索。
    func searchInputTips(keywords: String,
                         near: GeoCoordMath.GeoPoint?) async throws -> [NavigationPOI] {
        var params = [
            "key": key,
            "keywords": keywords,
            "city": "全国",
            "citylimit": "false",
            "datatype": "poi",
            "output": "json",
        ]
        if let near {
            params["location"] = String(format: "%.6f,%.6f",
                                        near.toGCJ02().longitude, near.toGCJ02().latitude)
        }
        let data = try await get("/assistant/inputtips", params: params)
        guard let json = try JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw AmapError.invalidResponse
        }
        try check(json)
        guard let tips = json["tips"] as? [[String: Any]] else { return [] }
        return tips.compactMap { tip in
            guard let name = tip["name"] as? String,
                  let loc = tip["location"] as? String else { return nil }
            let parts = loc.split(separator: ",").compactMap { Double($0) }
            guard parts.count == 2 else { return nil }
            return NavigationPOI(name: name,
                                 address: tip["address"] as? String ?? "",
                                 latitude: parts[1],
                                 longitude: parts[0],
                                 id: tip["id"] as? String)
        }
    }

    /// 骑行路线规划。高德 cycling 路径的 polyline 为 GCJ-02 坐标串。
    func planCyclingRoute(from: GeoCoordMath.GeoPoint,
                          to: GeoCoordMath.GeoPoint,
                          destinationName: String) async throws -> NavigationRoute {
        let origin = from.toGCJ02()
        let dest = to.toGCJ02()
        let params = [
            "key": key,
            "origin": String(format: "%.6f,%.6f", origin.longitude, origin.latitude),
            "destination": String(format: "%.6f,%.6f", dest.longitude, dest.latitude),
            "output": "json",
        ]
        let data = try await get("/direction/cycling", params: params)
        guard let json = try JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw AmapError.invalidResponse
        }
        try check(json)
        guard let paths = json["paths"] as? [[String: Any]], let path = paths.first else {
            throw AmapError.invalidResponse
        }
        // 简化：把整条路线作为一个 step；IPA 会按 steps 细分，闭环阶段可接受。
        let distance = (path["distance"] as? NSString)?.doubleValue ?? 0
        let duration = (path["duration"] as? NSString)?.doubleValue ?? 0
        let points = parsePolyline(path["polyline"] as? String ?? "")
        let steps = [NavigationRouteStep(instruction: "沿路线骑行",
                                         roadName: destinationName,
                                         maneuver: .straight,
                                         distanceMeters: distance,
                                         durationSeconds: duration,
                                         polyline: points.map { $0.toWGS84() })]
        return NavigationRoute(steps: steps,
                               totalDistanceMeters: distance,
                               totalDurationSeconds: duration,
                               destinationName: destinationName)
    }

    /// 静态地图 PNG（普通模式底图）。简易模式下不调用，省流量。
    func fetchStaticMapPNG(center: GeoCoordMath.GeoPoint,
                           zoom: Int,
                           sizePx: Int) async throws -> Data {
        let c = center.toGCJ02()
        let params = [
            "key": key,
            "location": String(format: "%.6f,%.6f", c.longitude, c.latitude),
            "zoom": String(zoom),
            "size": "\(sizePx)*\(sizePx)",
            "output": "png",
        ]
        return try await get("/staticmap", params: params)
    }

    // MARK: - 内部

    private func get(_ path: String, params: [String: String]) async throws -> Data {
        guard !key.isEmpty else { throw AmapError.missingKey }
        var components = URLComponents(string: baseURL + path)!
        components.queryItems = params.map { URLQueryItem(name: $0.key, value: $0.value) }
        guard let url = components.url else { throw AmapError.invalidResponse }
        let (data, response) = try await session.data(from: url)
        guard let http = response as? HTTPURLResponse, (200..<300).contains(http.statusCode) else {
            throw AmapError.invalidResponse
        }
        return data
    }

    private func check(_ json: [String: Any]) throws {
        guard let status = json["status"] as? String else { return }
        if status != "1" {
            let info = json["info"] as? String ?? "未知错误"
            throw AmapError.apiError(json["errcode"] as? String ?? status, info)
        }
    }

    private func parsePolyline(_ raw: String) -> [GeoCoordMath.GeoPoint] {
        raw.split(separator: ";").compactMap { entry in
            let parts = entry.split(separator: ",").compactMap { Double($0) }
            guard parts.count == 2 else { return nil }
            return GeoCoordMath.GeoPoint(latitude: parts[1], longitude: parts[0])
        }
    }
}
