import Foundation

/// Detected Log / gamma profile hint from camera metadata & color tags (informational + monitoring assist default).
enum DetectedLogProfile: String, Codable, CaseIterable, Identifiable {
    case unknown = "Standard / Unknown"
    case sonySLog3 = "Sony S-Log3"
    case nikonNLog = "Nikon N-Log"
    case appleLog = "Apple Log"
    case canonCLog = "Canon C-Log"
    case panasonicVLog = "Panasonic V-Log"
    case fujiFLog = "Fujifilm F-Log"
    case djiDLog = "DJI D-Log"
    case genericLog10Bit = "10-bit Wide Gamut / Log"

    var id: String { rawValue }

    var suggestedPreviewAssist: LogPreviewAssistMode {
        switch self {
        case .sonySLog3: return .sLog3
        case .nikonNLog: return .nLog
        case .appleLog, .canonCLog, .panasonicVLog, .fujiFLog, .djiDLog, .genericLog10Bit:
            return .genericLog
        case .unknown: return .off
        }
    }
}

/// Preview-ONLY monitoring LUT mode (strictly visual in viewport; NEVER applied during export).
enum LogPreviewAssistMode: Int, Codable, CaseIterable, Identifiable {
    case off = 0
    case sLog3 = 1
    case nLog = 2
    case genericLog = 3

    var id: Int { rawValue }

    var displayName: String {
        switch self {
        case .off: return "原始 Log (直看)"
        case .sLog3: return "S-Log3 监看辅助"
        case .nLog: return "N-Log 监看辅助"
        case .genericLog: return "通用 Log 监看辅助"
        }
    }
}

/// Complete probed technical metadata of an input video clip.
struct VideoMetadata: Codable, Equatable {
    let url: URL
    let width: Int
    let height: Int
    let fpsNum: Int
    let fpsDen: Int
    let duration: Double
    let estimatedFrameCount: Int
    let codecName: String
    let profile: String
    let pixFmt: String
    let bitDepth: Int
    let chromaSubsampling: String   // "4:2:0", "4:2:2", "4:4:4"
    let colorRange: String?         // "pc", "tv", nil
    let colorSpace: String?         // "bt2020nc", "bt709", nil
    let colorTransfer: String?      // "bt2020-10", "arib-std-b67", "smpte2084", "bt709", nil
    let colorPrimaries: String?     // "bt2020", "bt709", nil
    let hasAudio: Bool
    let audioCodec: String?
    let timecode: String?
    let cameraModelHint: String?
    let detectedLogProfile: DetectedLogProfile

    var fps: Double {
        guard fpsDen > 0 else { return 60.0 }
        return Double(fpsNum) / Double(fpsDen)
    }

    var rationalFPSString: String {
        "\(fpsNum)/\(max(1, fpsDen))"
    }

    var formattedFPS: String {
        let f = fps
        if abs(f - round(f)) < 0.01 {
            return String(format: "%.0f fps", f)
        }
        return String(format: "%.2f fps", f)
    }

    var resolutionString: String {
        "\(width) × \(height)"
    }

    var colorSummaryBadge: String {
        let rangeStr: String
        switch colorRange {
        case "pc": rangeStr = "Full"
        case "tv": rangeStr = "Video"
        default: rangeStr = "Source Range"
        }
        let primariesStr = colorPrimaries?.uppercased() ?? "Raw"
        return "\(bitDepth)-bit \(chromaSubsampling) • \(primariesStr) • \(rangeStr)"
    }

    var isHighBitDepthOrLog: Bool {
        bitDepth >= 10 || detectedLogProfile != .unknown
    }
}
