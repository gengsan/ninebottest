import SwiftUI
import CoreLocation

struct NavigationSheetView: View {
    @ObservedObject var controller: DashboardController
    @Environment(\.dismiss) private var dismiss
    @State private var destination: String = ""
    @State private var locationManager = CLLocationManager()
    @State private var currentLocation: CLLocation?

    var body: some View {
        NavigationStack {
            Form {
                Section("骑行导航") {
                    TextField("目的地（支持中文 POI）", text: $destination)
                    Button("规划路线") {
                        Task {
                            let near = currentLocation.map {
                                GeoCoordMath.GeoPoint(latitude: $0.coordinate.latitude,
                                                      longitude: $0.coordinate.longitude)
                            }
                            await controller.planNavigation(destination: destination, near: near)
                        }
                    }
                    .disabled(destination.isEmpty)
                }

                Section("v1.4.1 简易导航") {
                    Toggle("简易导航模式", isOn: Binding(
                        get: { controller.navSimpleModeEnabled },
                        set: { controller.setNavSimpleMode($0) }
                    ))
                }

                Section("演示") {
                    Button("模拟骑行预览（实时刷新车机画面）") {
                        controller.startDemoRide()
                    }
                }

                if let hud = controller.navHUD {
                    Section("导航状态") {
                        LabeledContent("状态", value: hud.status.rawValue)
                        LabeledContent("目的地", value: hud.destinationName)
                        LabeledContent("下一步", value: hud.maneuverText)
                        LabeledContent("距离", value: hud.nextTurnDistanceText)
                        LabeledContent("剩余", value: String(format: "%.1f km",
                                                              hud.remainingDistanceMeters / 1000))
                        if hud.isArriving {
                            Text("即将到达终点").fontWeight(.medium)
                        }
                    }
                }
            }
            .navigationTitle("导航")
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("完成") { dismiss() }
                }
            }
            .onAppear {
                locationDelegate.controller = controller
                locationManager.delegate = locationDelegate
                locationManager.requestWhenInUseAuthorization()
                locationManager.desiredAccuracy = kCLLocationAccuracyBest
                locationManager.startUpdatingLocation()
                currentLocation = locationManager.location
            }
        }
    }

    /// 定位回调：把 GNSS 位置喂给导航引擎，驱动 HUD 实时更新。
    private final class LocationDelegate: NSObject, CLLocationManagerDelegate {
        weak var controller: DashboardController?
        var onLocation: ((CLLocation) -> Void)?

        func locationManager(_ manager: CLLocationManager,
                             didUpdateLocations locations: [CLLocation]) {
            guard let loc = locations.last else { return }
            onLocation?(loc)
            let point = GeoCoordMath.GeoPoint(latitude: loc.coordinate.latitude,
                                              longitude: loc.coordinate.longitude)
            Task { @MainActor in
                controller?.updateLocation(point,
                                           accuracy: loc.horizontalAccuracy,
                                           heading: loc.course,
                                           speedKmh: max(0, loc.speed * 3.6))
            }
        }
    }

    @State private var locationDelegate = LocationDelegate()
}
