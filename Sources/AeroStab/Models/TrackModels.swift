import Foundation
import CoreGraphics

/// Tracking engine selection matching the airshow workflows.
enum TrackingEngineMode: String, Codable, CaseIterable, Identifiable {
    case aeroMaskHybrid = "精准光流 + 抗滚转掩膜 (推荐)"
    case rigidCore = "纯刚性核心光流 (复杂云层/直线)"
    case sam2Python = "Meta SAM 2 视频 AI (外挂 MPS)"

    var id: String { rawValue }

    var subtitle: String {
        switch self {
        case .aeroMaskHybrid:
            return "亚像素金字塔光流核心 + 防漂移轮廓居中 + 编队交叉惯性滑行，无抽动、抗大滚转"
        case .rigidCore:
            return "纯机身核心亚像素光流对齐（忽略背景云层与轮廓变化），极稳零抖动"
        case .sam2Python:
            return "调用本地 Meta SAM 2 视频分割模型 (Apple Silicon MPS)，支持正负点提示"
        }
    }
}

/// Stabilization mathematical strategy: Smooth Spring (like FCP inertial) vs Lock-down.
enum StabilizationMode: String, Codable, CaseIterable, Identifiable {
    case smoothSpring = "惯性弹簧平滑 (低裁切推荐)"
    case lockDown = "绝对死锁居中 (Lock-Down)"

    var id: String { rawValue }
}

/// Low-pass filter kernel for inertial smoothing.
enum SmoothingKernel: String, Codable, CaseIterable, Identifiable {
    case gaussian = "高斯零相位滤波 (Gaussian)"
    case savitzkyGolay = "Savitzky-Golay 保形滤波"

    var id: String { rawValue }
}

/// Auto-crop framing mode.
enum CropFramingMode: String, Codable, CaseIterable, Identifiable {
    case autoStatic = "自动最小固定裁切 (无黑边)"
    case manualScale = "手动固定缩放"
    case noneBlackBorder = "不裁切 (保留黑边)"

    var id: String { rawValue }
}

/// User-placed tracking anchor or AdjustTrack correction keyframe.
struct TrackKeyframe: Identifiable, Codable, Equatable {
    let id: UUID
    let frameIndex: Int
    /// Target center in full-resolution video pixel coordinates (origin top-left).
    var centerX: Double
    var centerY: Double
    /// Target bounding box size in full-resolution pixels.
    var boxWidth: Double
    var boxHeight: Double
    /// Optional negative prompt points (e.g. nearby wingmen to ignore in SAM 2 / AeroMask).
    var negativePoints: [CGPoint]
    var isCorrection: Bool

    init(
        id: UUID = UUID(),
        frameIndex: Int,
        centerX: Double,
        centerY: Double,
        boxWidth: Double,
        boxHeight: Double,
        negativePoints: [CGPoint] = [],
        isCorrection: Bool = false
    ) {
        self.id = id
        self.frameIndex = frameIndex
        self.centerX = centerX
        self.centerY = centerY
        self.boxWidth = boxWidth
        self.boxHeight = boxHeight
        self.negativePoints = negativePoints
        self.isCorrection = isCorrection
    }

    var rect: CGRect {
        CGRect(
            x: centerX - boxWidth * 0.5,
            y: centerY - boxHeight * 0.5,
            width: boxWidth,
            height: boxHeight
        )
    }
}

/// Optional occlusion / wingman exclusion rectangle (like Mocha upper exclusion layer).
struct ExclusionZone: Identifiable, Codable, Equatable {
    let id: UUID
    var startFrame: Int
    var endFrame: Int
    var rect: CGRect // Full-resolution pixel coordinates

    init(id: UUID = UUID(), startFrame: Int, endFrame: Int, rect: CGRect) {
        self.id = id
        self.startFrame = startFrame
        self.endFrame = endFrame
        self.rect = rect
    }
}

/// Per-frame raw tracked aircraft measurement.
struct TrackSample: Codable, Equatable {
    let frameIndex: Int
    var rawX: Double
    var rawY: Double
    var boxWidth: Double
    var boxHeight: Double
    var confidence: Double        // 0.0 ... 1.0
    var isCoasting: Bool          // True when inertial Kalman coasted through occlusion / merge
    var isKeyframe: Bool
    var methodTag: String         // "ANE+Sil", "Sil+NCC", "NCC", "Coast", "SAM2", "Keyframe"
}

/// Per-frame pure-translation stabilization vector (strictly NO rotation, NO shear, NO perspective).
struct StabilizationFrame: Codable, Equatable {
    let frameIndex: Int
    let rawX: Double
    let rawY: Double
    let smoothX: Double
    let smoothY: Double
    /// Horizontal pixel shift applied to image content (dx = smoothX - rawX).
    let dx: Double
    /// Vertical pixel shift applied to image content (dy = smoothY - rawY).
    let dy: Double
    let confidence: Double
    let isCoasting: Bool
}

/// Complete smoothing + crop solution derived from tracked samples.
struct StabilizationSolution: Equatable {
    var trimStartFrame: Int
    var trimEndFrame: Int
    var frames: [StabilizationFrame]
    /// Optimal uniform scale >= 1.0 required to eliminate all black borders.
    var requiredAutoScale: Double
    /// Effective scale actually applied (based on CropFramingMode).
    var appliedScale: Double
    /// Percentage of linear frame dimension cropped: (1 - 1/appliedScale) * 100.
    var cropPercent: Double
    /// Peak absolute horizontal shift in pixels.
    var maxAbsDX: Double
    /// Peak absolute vertical shift in pixels.
    var maxAbsDY: Double
    /// RMS shake amplitude removed (pixels).
    var rmsShakeRemovedPx: Double
    /// Count of frames that used inertial coasting.
    var coastedFrameCount: Int
    /// Count of frames softly clamped by edge-safe max crop budget.
    var edgeClampedFrameCount: Int

    func frame(atSourceIndex sourceFrameIndex: Int) -> StabilizationFrame? {
        let local = sourceFrameIndex - trimStartFrame
        guard local >= 0, local < frames.count else { return nil }
        return frames[local]
    }
}

/// User-tunable smoothing & framing parameters.
struct StabilizationConfig: Codable, Equatable {
    var mode: StabilizationMode = .smoothSpring
    var kernel: SmoothingKernel = .gaussian
    /// Smooth window radius in frames (e.g., 45 frames @ 60fps = 0.75s).
    var smoothWindowFrames: Double = 45.0
    /// Smoothing strength 0.0 ... 1.0 (blends raw and smoothed trajectory).
    var smoothStrength: Double = 1.0
    /// Enable FCP-style edge-safe soft max-crop clamping so off-center slips don't force huge zoom.
    var enableMaxCropLimit: Bool = true
    /// Maximum allowed linear crop percentage (e.g., 10% -> scale <= 1.111x).
    var maxCropPercent: Double = 10.0
    var cropMode: CropFramingMode = .autoStatic
    var manualScale: Double = 1.08
    /// In Lock-Down mode, anchor to initial keyframe position (false) or frame center (true).
    var lockToFrameCenter: Bool = false
}
