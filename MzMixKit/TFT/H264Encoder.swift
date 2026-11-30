import Foundation
import VideoToolbox
import CoreVideo

/// H.264 编码器，对齐 1.4.1 的 NinebotH264Encoder。
/// 实证：kVTProfileLevel_H264_Baseline_3.1、848×480、5–30 FPS。
/// 输出 Annex-B（AVCC → Annex-B 转换），供 KCP 分片推流。
final class H264Encoder {
    private var session: VTCompressionSession?
    private let width: Int
    private let height: Int
    private var frameIndex: UInt32 = 0
    /// 每次编码出一帧 Annex-B（含 SPS/PPS，IDR 帧时）。
    var onFrame: (([UInt8], Bool) -> Void)?

    init(width: Int, height: Int) {
        self.width = width
        self.height = height
    }

    deinit { if let s = session { VTCompressionSessionInvalidate(s) } }

    func setup(fps: Int, bitrateKbps: Int) -> Bool {
        var s: VTCompressionSession?
        let status = VTCompressionSessionCreate(
            allocator: nil, width: Int32(width), height: Int32(height),
            codecType: kCMVideoCodecType_H264,
            encoderSpecification: nil, imageBufferAttributes: nil,
            compressedDataAllocator: nil, outputCallback: nil, refcon: nil,
            compressionSessionOut: &s)
        guard status == noErr, let s else { return false }
        session = s

        // Baseline 3.1（1.4.1 实证）
        VTSessionSetProperty(s, key: kVTCompressionPropertyKey_ProfileLevel,
                             value: kVTProfileLevel_H264_Baseline_3_1)
        VTSessionSetProperty(s, key: kVTCompressionPropertyKey_RealTime, value: kCFBooleanTrue)
        VTSessionSetProperty(s, key: kVTCompressionPropertyKey_ExpectedFrameRate, value: NSNumber(value: fps))
        VTSessionSetProperty(s, key: kVTCompressionPropertyKey_AverageBitRate,
                             value: NSNumber(value: bitrateKbps * 1000))
        VTSessionSetProperty(s, key: kVTCompressionPropertyKey_MaxKeyFrameInterval,
                             value: NSNumber(value: fps * 2))
        VTCompressionSessionPrepareToEncodeFrames(s)
        return true
    }

    /// 输入 BGRA CVPixelBuffer，异步编码。
    func encode(pixelBuffer: CVPixelBuffer, forceKeyframe: Bool = false) {
        guard let session else { return }
        frameIndex &+= 1
        let pts = CMTime(value: CMTimeValue(frameIndex), timescale: 30)
        let duration = CMTime(value: 1, timescale: 30)
        var infoBits: VTEncodeInfoFlags = []
        let props: [String: Any]? = forceKeyframe
            ? [kVTEncodeFrameOptionKey_ForceKeyFrame as String: true] : nil
        let cfProps: CFDictionary? = props.map { $0 as CFDictionary }

        // 新版 Swift VideoToolbox API：outputHandler 闭包（不传 sourceFrameRefcon）。
        VTCompressionSessionEncodeFrame(
            session, imageBuffer: pixelBuffer, presentationTimeStamp: pts,
            duration: duration, frameProperties: cfProps,
            infoFlagsOut: &infoBits) { [weak self] status, _, sampleBuffer in
                guard status == noErr, let sb = sampleBuffer else { return }
                self?.onFrame?(Self.sampleToAnnexB(sb), forceKeyframe)
            }
    }

    /// CMSampleBuffer → Annex-B 字节流（AVCC length 前缀转 0x00000001 start code）。
    private static func sampleToAnnexB(_ sb: CMSampleBuffer) -> [UInt8] {
        guard let dataBuffer = CMSampleBufferGetDataBuffer(sb) else { return [] }
        var length = 0
        var dataPtr: UnsafeMutablePointer<Int8>?
        CMBlockBufferGetDataPointer(dataBuffer, atOffset: 0, lengthAtOffsetOut: nil,
                                    totalLengthOut: &length, dataPointerOut: &dataPtr)
        guard let ptr = dataPtr, length > 0 else { return [] }
        // ptr 为 Int8 指针，用 raw buffer 视图读成 UInt8，避免指针类型不匹配。
        let raw = Array(UnsafeRawBufferPointer(start: ptr, count: length))
        var out: [UInt8] = []
        var pos = 0
        // 需要 SPS/PPS 描述（IDR 帧时 sampleBuffer 携带 formatDescription）
        var parameterSets: [[UInt8]] = []
        if let fmt = CMSampleBufferGetFormatDescription(sb) {
            var count: Int = 0
            CMVideoFormatDescriptionGetH264ParameterSetAtIndex(
                fmt, parameterSetIndex: 0, parameterSetPointerOut: nil,
                parameterSetSizeOut: nil, parameterSetCountOut: &count,
                nalUnitHeaderLengthOut: nil)
            for i in 0..<count {
                var psetPtr: UnsafePointer<UInt8>?
                var psetLen: Int = 0
                if CMVideoFormatDescriptionGetH264ParameterSetAtIndex(
                    fmt, parameterSetIndex: i, parameterSetPointerOut: &psetPtr,
                    parameterSetSizeOut: &psetLen, parameterSetCountOut: nil,
                    nalUnitHeaderLengthOut: nil) == noErr, let p = psetPtr {
                    parameterSets.append([UInt8](UnsafeBufferPointer(start: p, count: psetLen)))
                }
            }
        }
        for pset in parameterSets { out += [0, 0, 0, 1] + pset }
        while pos + 4 <= raw.count {
            // 拆成独立变量，避免复合位运算表达式触发类型检查超时。
            let b0 = Int(raw[pos])
            let b1 = Int(raw[pos + 1])
            let b2 = Int(raw[pos + 2])
            let b3 = Int(raw[pos + 3])
            let nalLen = (b0 << 24) | (b1 << 16) | (b2 << 8) | b3
            pos += 4
            guard nalLen > 0, pos + nalLen <= raw.count else { break }
            out += [0, 0, 0, 1] + Array(raw[pos..<(pos + nalLen)])
            pos += nalLen
        }
        return out
    }
}
