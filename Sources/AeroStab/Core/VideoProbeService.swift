import Foundation

/// Probes video files via ffprobe and extracts exact technical + Log color metadata.
final class VideoProbeService {

    static func probe(url: URL) throws -> VideoMetadata {
        guard let ffprobePath = FFmpegLocator.shared.locateFFprobe() else {
            throw AeroError.ffprobeNotFound
        }

        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: ffprobePath)
        proc.arguments = [
            "-v", "error",
            "-print_format", "json",
            "-show_format",
            "-show_streams",
            url.path
        ]

        let outPipe = Pipe()
        let errPipe = Pipe()
        proc.standardInput = FileHandle.nullDevice
        proc.standardOutput = outPipe
        proc.standardError = errPipe

        try proc.run()
        let outData = outPipe.fileHandleForReading.readDataToEndOfFile()
        let errData = errPipe.fileHandleForReading.readDataToEndOfFile()
        proc.waitUntilExit()

        guard proc.terminationStatus == 0 else {
            let errStr = String(data: errData, encoding: .utf8) ?? "ffprobe exit \(proc.terminationStatus)"
            throw AeroError.probeFailed(errStr)
        }

        guard let json = try JSONSerialization.jsonObject(with: outData) as? [String: Any],
              let streams = json["streams"] as? [[String: Any]] else {
            throw AeroError.probeFailed("无法解析 JSON 输出")
        }

        guard let videoStream = streams.first(where: { ($0["codec_type"] as? String) == "video" }) else {
            throw AeroError.probeFailed("文件中未找到视频流")
        }

        let audioStream = streams.first(where: { ($0["codec_type"] as? String) == "audio" })
        let formatDict = json["format"] as? [String: Any] ?? [:]
        let formatTags = formatDict["tags"] as? [String: Any] ?? [:]
        let streamTags = videoStream["tags"] as? [String: Any] ?? [:]

        let width = videoStream["width"] as? Int ?? 0
        let height = videoStream["height"] as? Int ?? 0
        guard width > 0 && height > 0 else {
            throw AeroError.probeFailed("视频分辨率无效 (\(width)x\(height))")
        }

        // Parse exact rational frame rate (prefer avg_frame_rate if non-zero, fallback r_frame_rate)
        let (fpsNum, fpsDen) = parseRational(videoStream["avg_frame_rate"] as? String)
            ?? parseRational(videoStream["r_frame_rate"] as? String)
            ?? (60, 1)

        let durationStr = (videoStream["duration"] as? String) ?? (formatDict["duration"] as? String) ?? "0"
        let duration = Double(durationStr) ?? 0.0

        let fps = Double(fpsNum) / Double(max(1, fpsDen))
        var frameCount = Int(videoStream["nb_frames"] as? String ?? "") ?? 0
        if frameCount <= 0 && duration > 0 {
            frameCount = max(1, Int(round(duration * fps)))
        }
        if frameCount <= 0 { frameCount = 1 }

        let codecName = (videoStream["codec_name"] as? String) ?? "unknown"
        let profile = (videoStream["profile"] as? String) ?? ""
        let pixFmt = (videoStream["pix_fmt"] as? String) ?? "yuv420p"

        let (bitDepth, chroma) = parsePixFmtDetails(pixFmt: pixFmt, rawBits: videoStream["bits_per_raw_sample"] as? String)

        let colorRange = cleanTag(videoStream["color_range"] as? String)
        let colorSpace = cleanTag(videoStream["color_space"] as? String)
        let colorTransfer = cleanTag(videoStream["color_transfer"] as? String)
        let colorPrimaries = cleanTag(videoStream["color_primaries"] as? String)

        let timecode = (streamTags["timecode"] as? String)
            ?? (formatTags["timecode"] as? String)

        let allMetadataText = collectAllStrings(formatTags: formatTags, streamTags: streamTags, url: url)
        let cameraHint = detectCameraHint(formatTags: formatTags, streamTags: streamTags, allText: allMetadataText)
        let logProfile = detectLogProfile(
            allText: allMetadataText,
            bitDepth: bitDepth,
            colorPrimaries: colorPrimaries,
            colorTransfer: colorTransfer,
            colorRange: colorRange
        )

        return VideoMetadata(
            url: url,
            width: width,
            height: height,
            fpsNum: fpsNum,
            fpsDen: fpsDen,
            duration: duration,
            estimatedFrameCount: frameCount,
            codecName: codecName,
            profile: profile,
            pixFmt: pixFmt,
            bitDepth: bitDepth,
            chromaSubsampling: chroma,
            colorRange: colorRange,
            colorSpace: colorSpace,
            colorTransfer: colorTransfer,
            colorPrimaries: colorPrimaries,
            hasAudio: audioStream != nil,
            audioCodec: audioStream?["codec_name"] as? String,
            timecode: timecode,
            cameraModelHint: cameraHint,
            detectedLogProfile: logProfile
        )
    }

    private static func parseRational(_ s: String?) -> (Int, Int)? {
        guard let s = s, s.contains("/") else { return nil }
        let parts = s.split(separator: "/")
        guard parts.count == 2,
              let n = Int(parts[0]),
              let d = Int(parts[1]),
              n > 0, d > 0 else { return nil }
        return (n, d)
    }

    private static func cleanTag(_ raw: String?) -> String? {
        guard let s = raw?.trimmingCharacters(in: .whitespacesAndNewlines),
              !s.isEmpty,
              s != "unknown",
              s != "unspecified",
              s != "reserved" else {
            return nil
        }
        return s
    }

    private static func parsePixFmtDetails(pixFmt: String, rawBits: String?) -> (Int, String) {
        let lower = pixFmt.lowercased()
        var bits = Int(rawBits ?? "") ?? 8
        if lower.contains("16") { bits = max(bits, 16) }
        else if lower.contains("12") { bits = max(bits, 12) }
        else if lower.contains("10") || lower.contains("p010") || lower.contains("p210") { bits = max(bits, 10) }

        let chroma: String
        if lower.contains("444") || lower.contains("gbr") || lower.contains("rgb") || lower.contains("ayuv") {
            chroma = "4:4:4"
        } else if lower.contains("422") || lower.contains("p210") || lower.contains("yuyv") || lower.contains("uyvy") {
            chroma = "4:2:2"
        } else {
            chroma = "4:2:0"
        }
        return (bits, chroma)
    }

    private static func collectAllStrings(formatTags: [String: Any], streamTags: [String: Any], url: URL) -> String {
        var parts: [String] = [url.lastPathComponent]
        for (k, v) in formatTags { parts.append("\(k)=\(v)") }
        for (k, v) in streamTags { parts.append("\(k)=\(v)") }
        return parts.joined(separator: " ").lowercased()
    }

    private static func detectCameraHint(formatTags: [String: Any], streamTags: [String: Any], allText: String) -> String? {
        for key in ["com.apple.quicktime.model", "model", "camera_model", "encoder", "handler_name"] {
            if let val = formatTags[key] as? String, !val.isEmpty { return val }
            if let val = streamTags[key] as? String, !val.isEmpty, !val.lowercased().contains("videohandler") { return val }
        }
        if allText.contains("nikon") || allText.contains("z 8") || allText.contains("z8") || allText.contains("z9") {
            return "Nikon"
        }
        if allText.contains("sony") || allText.contains("zv-e1") || allText.contains("ilce") || allText.contains("xavc") {
            return "Sony"
        }
        if allText.contains("apple") || allText.contains("iphone") {
            return "Apple"
        }
        return nil
    }

    private static func detectLogProfile(
        allText: String,
        bitDepth: Int,
        colorPrimaries: String?,
        colorTransfer: String?,
        colorRange: String?
    ) -> DetectedLogProfile {
        if allText.contains("s-log3") || allText.contains("slog3") || allText.contains("s-gamut3") || allText.contains("zv-e1") {
            return .sonySLog3
        }
        if allText.contains("n-log") || allText.contains("nlog") || allText.contains("nikon") {
            return .nikonNLog
        }
        if allText.contains("apple log") || allText.contains("applelog") {
            return .appleLog
        }
        if allText.contains("c-log") || allText.contains("clog") {
            return .canonCLog
        }
        if allText.contains("v-log") || allText.contains("vlog") {
            return .panasonicVLog
        }
        if allText.contains("f-log") || allText.contains("flog") {
            return .fujiFLog
        }
        if allText.contains("d-log") || allText.contains("dlog") {
            return .djiDLog
        }
        if bitDepth >= 10 && (colorPrimaries == "bt2020" || colorTransfer == nil || colorRange == "pc") {
            return .genericLog10Bit
        }
        return .unknown
    }
}
