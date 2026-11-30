import SwiftUI
import CoreGraphics
import CoreVideo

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

    /// 离屏渲染当前仪表画面为 BGRA CVPixelBuffer，供 H.264 编码投屏。
    /// 复用与屏幕预览完全相同的 renderer/layout，保证投屏画面 = 手机所见。
    static func renderOffscreen(controller: DashboardController, width: Int, height: Int) -> CVPixelBuffer? {
        var pb: CVPixelBuffer?
        let attrs: [String: Any] = [
            kCVPixelBufferCGImageCompatibilityKey as String: true,
            kCVPixelBufferCGBitmapContextCompatibilityKey as String: true,
        ]
        let createStatus = CVPixelBufferCreate(kCFAllocatorDefault, width, height,
                                               kCVPixelFormatType_32BGRA, attrs as CFDictionary, &pb)
        guard createStatus == kCVReturnSuccess, let pixelBuffer = pb else { return nil }
        CVPixelBufferLockBaseAddress(pixelBuffer, [])
        defer { CVPixelBufferUnlockBaseAddress(pixelBuffer, []) }
        guard let base = CVPixelBufferGetBaseAddress(pixelBuffer) else { return nil }
        let bytesPerRow = CVPixelBufferGetBytesPerRow(pixelBuffer)
        guard let ctx = CGContext(data: base, width: width, height: height,
                                  bitsPerComponent: 8, bytesPerRow: bytesPerRow,
                                  space: CGColorSpaceCreateDeviceRGB(),
                                  bitmapInfo: CGImageAlphaInfo.premultipliedFirst.rawValue |
                                              CGBitmapInfo.byteOrder32Little.rawValue) else { return nil }
        let canvas = CoreGraphicsDashCanvas(context: ctx, size: CGSize(width: width, height: height))
        let layout = MzMixLayout(width: CGFloat(width), height: CGFloat(height), previewMode: true)
        let renderer = DashboardRenderer(
            theme: controller.theme,
            layout: layout,
            navHUD: controller.navHUD,
            navSimpleMode: controller.navSimpleModeEnabled,
            density: controller.dashboardDensity
        )
        renderer.render(snapshot: controller.snapshot, on: canvas)
        return pixelBuffer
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
