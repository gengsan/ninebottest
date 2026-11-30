import SwiftUI
import CoreGraphics

/// UIKit 承载的 CoreGraphics 画布视图。
struct DashboardCanvasView: UIViewRepresentable {
    let controller: DashboardController

    func makeUIView(context: Context) -> CanvasUIView {
        let view = CanvasUIView()
        view.backgroundColor = .black
        view.isOpaque = true
        // 顶栏时钟每秒刷新一次（仅在视图在窗口时）
        view.refreshTimer = Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { [weak view] _ in
            guard let view, view.window != nil else { return }
            view.setNeedsDisplay()
        }
        return view
    }

    func updateUIView(_ uiView: CanvasUIView, context: Context) {
        uiView.controller = controller
        uiView.setNeedsDisplay()
    }

    static func dismantleUIView(_ uiView: CanvasUIView, coordinator: Void) {
        uiView.refreshTimer?.invalidate()
        uiView.refreshTimer = nil
    }

    final class CanvasUIView: UIView {
        weak var controller: DashboardController?
        var refreshTimer: Timer?

        override func draw(_ rect: CGRect) {
            guard let context = UIGraphicsGetCurrentContext(),
                  let controller else { return }
            let canvas = CoreGraphicsDashCanvas(context: context, size: rect.size)
            // App 内预览铺满整块画布（不避让原厂右区）。
            let layout = MzMixLayout(width: rect.width, height: rect.height, previewMode: true)
            let renderer = DashboardRenderer(
                theme: controller.theme,
                layout: layout,
                navHUD: controller.navHUD,
                navSimpleMode: controller.navSimpleModeEnabled,
                density: controller.dashboardDensity
            )
            renderer.render(snapshot: controller.snapshot, on: canvas)
        }
    }
}
