import Foundation

/// Log-preserving video export codecs (H.265 10-bit & Apple ProRes).
enum ExportCodecPreset: String, Codable, CaseIterable, Identifiable {
    case prores422HQ = "Apple ProRes 422 HQ (10-bit 4:2:2)"
    case prores422 = "Apple ProRes 422 (10-bit 4:2:2)"
    case prores422LT = "Apple ProRes 422 LT (10-bit 4:2:2)"
    case prores4444 = "Apple ProRes 4444 (12-bit 4:4:4)"
    case hevc10Bit422 = "H.265 10-bit 4:2:2 Master (x265)"
    case hevc10Bit420HW = "H.265 10-bit 4:2:0 (VideoToolbox 硬件加速)"

    var id: String { rawValue }

    var fileExtension: String {
        switch self {
        case .prores422HQ, .prores422, .prores422LT, .prores4444:
            return "mov"
        case .hevc10Bit422, .hevc10Bit420HW:
            return "mov"
        }
    }

    var shortBadge: String {
        switch self {
        case .prores422HQ: return "ProRes 422 HQ • 10-bit 4:2:2"
        case .prores422: return "ProRes 422 • 10-bit 4:2:2"
        case .prores422LT: return "ProRes 422 LT • 10-bit 4:2:2"
        case .prores4444: return "ProRes 4444 • 12-bit 4:4:4"
        case .hevc10Bit422: return "HEVC Main422-10 • 10-bit 4:2:2"
        case .hevc10Bit420HW: return "HEVC Main10 • 10-bit 4:2:0"
        }
    }

    var isProRes: Bool {
        switch self {
        case .prores422HQ, .prores422, .prores422LT, .prores4444: return true
        case .hevc10Bit422, .hevc10Bit420HW: return false
        }
    }

    var isHEVC: Bool { !isProRes }

    var workingBitDepth: Int {
        switch self {
        case .prores4444: return 12
        default: return 10
        }
    }

    var workingPixFmt: String {
        switch self {
        case .prores422HQ, .prores422, .prores422LT, .hevc10Bit422:
            return "yuv422p10le"
        case .prores4444:
            return "yuv444p12le"
        case .hevc10Bit420HW:
            return "yuv420p10le"
        }
    }

    var chromaSubX: Int {
        switch self {
        case .prores4444: return 1
        default: return 2
        }
    }

    var chromaSubY: Int {
        switch self {
        case .hevc10Bit420HW: return 2
        default: return 1
        }
    }
}

/// Resampling kernel for sub-pixel pure translation.
enum ResamplingKernelChoice: Int, Codable, CaseIterable, Identifiable {
    case bicubic = 0
    case lanczos3 = 1

    var id: Int { rawValue }

    var displayName: String {
        switch self {
        case .bicubic: return "Catmull-Rom Bicubic (无振铃，推荐 Log 高光)"
        case .lanczos3: return "Lanczos-3 (超长焦极限锐度)"
        }
    }
}

/// How output color metadata tags are written.
enum ColorTagPolicy: String, Codable, CaseIterable, Identifiable {
    case mirrorSource = "严格继承原素材色彩标签 (推荐)"
    case bt2020Full = "强制标记 BT.2020 / Full Range (S-Log3)"
    case bt2020Video = "强制标记 BT.2020 / Video Range (N-Log)"

    var id: String { rawValue }
}

/// Complete configuration for exporting a Log-preserved stabilized video.
struct ExportConfig: Codable, Equatable {
    var preset: ExportCodecPreset = .prores422HQ
    var containerExtension: String = "mov"     // "mov" or "mp4" (for H.265)
    var preferHardwareEncoder: Bool = true     // Use Apple VideoToolbox when available, auto-fallback to prores_ks/libx265
    var hevcBitrateMbps: Int = 120             // Target bitrate for VideoToolbox H.265
    var hevcCRF: Int = 14                      // CRF for libx265 10-bit 4:2:2 (10-22; lower = higher quality)
    var hevcSpeedPreset: String = "fast"       // ultrafast, superfast, veryfast, faster, fast, medium
    var resamplingKernel: ResamplingKernelChoice = .bicubic
    var enableSubLSBDither: Bool = true        // Prevents 10-bit banding in smooth Log skies
    var copyAudioAndMetadata: Bool = true      // Zero-loss audio stream copy + timecode/camera tags
    var colorTagPolicy: ColorTagPolicy = .mirrorSource
}

/// Verified report returned after an export finishes.
struct ExportVerificationReport: Equatable {
    let outputURL: URL
    let fileSizeBytes: Int64
    let elapsedSeconds: Double
    let actualEncoderUsed: String
    let fallbackNotice: String?
    let verifiedPixFmt: String
    let verifiedCodec: String
    let verifiedProfile: String
    let verifiedColorPrimaries: String
    let verifiedColorTransfer: String
    let verifiedColorSpace: String
    let verifiedColorRange: String
    let verifiedBitDepth: Int
    let frameCount: Int
    let appliedScale: Double
    let cropPercent: Double

    var formattedFileSize: String {
        let formatter = ByteCountFormatter()
        formatter.allowedUnits = [.useMB, .useGB]
        formatter.countStyle = .file
        return formatter.string(fromByteCount: fileSizeBytes)
    }
}
