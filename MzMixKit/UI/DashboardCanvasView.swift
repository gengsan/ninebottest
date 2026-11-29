import SwiftUI
import CoreGraphics

/// UIKit 承载的 CoreGraphics 画布视图。
struct DashboardCanvasView: UIViewRepresentable {
    let controller: DashboardController

    func makeUIView(context: Context) -> CanvasUIView {
        let view = CanvasUIView()
        view.backgroundColor = .black
        view.isOpaque = true
        return view
    }

    func updateUIView(_ uiView: CanvasUIView, context: Context) {
        uiView.controller = controller
        uiView.setNeedsDisplay()
    }

    final class CanvasUIView: UIView {
        weak var controller: DashboardController?

        override func draw(_ rect: CGRect) {
            guard let context = UIGraphicsGetCurrentContext(),
                  let controller else { return }
            let canvas = CoreGraphicsDashCanvas(context: context, size: rect.size)
            let layout = MzMixLayout(width: rect.width, height: rect.height)
            let renderer = DashboardRenderer(
                theme: controller.theme,
                layout: layout,
                navHUD: controller.navHUD,
                navSimpleMode: controller.navSimpleModeEnabled
            )
            renderer.render(snapshot: controller.snapshot, on: canvas)
        }
    }
}
