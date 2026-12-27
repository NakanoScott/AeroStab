import Foundation

enum AeroError: LocalizedError {
    case ffmpegNotFound
    case ffprobeNotFound
    case probeFailed(String)
    case trackingFailed(String)
    case exportFailed(String)
    case cancelled
    case sam2NotConfigured(String)

    var errorDescription: String? {
        switch self {
        case .ffmpegNotFound:
            return "未找到 FFmpeg。请确认已通过 Homebrew 安装 FFmpeg (/opt/homebrew/bin/ffmpeg)。"
        case .ffprobeNotFound:
            return "未找到 FFprobe。请确认已通过 Homebrew 安装 FFmpeg 套件。"
        case .probeFailed(let msg):
            return "视频元数据解析失败：\(msg)"
        case .trackingFailed(let msg):
            return "目标追踪失败：\(msg)"
        case .exportFailed(let msg):
            return "10-bit Log 导出失败：\(msg)"
        case .cancelled:
            return "操作已取消"
        case .sam2NotConfigured(let msg):
            return "SAM 2 环境未配置：\(msg)"
        }
    }
}

/// Locates ffmpeg & ffprobe binaries on macOS (App Bundle, Homebrew Apple Silicon, Homebrew Intel, PATH).
final class FFmpegLocator {
    static let shared = FFmpegLocator()

    private let customFFmpegKey = "AeroStab.CustomFFmpegPath"

    var customFFmpegPath: String? {
        get { UserDefaults.standard.string(forKey: customFFmpegKey) }
        set { UserDefaults.standard.setValue(newValue, forKey: customFFmpegKey) }
    }

    func locateFFmpeg() -> String? {
        var candidates: [String] = []
        if let custom = customFFmpegPath, !custom.isEmpty {
            candidates.append(custom)
        }
        if let bundled = Bundle.main.path(forResource: "ffmpeg", ofType: nil) {
            candidates.append(bundled)
        }
        candidates.append(contentsOf: [
            "/opt/homebrew/bin/ffmpeg",
            "/usr/local/bin/ffmpeg",
            "/usr/bin/ffmpeg"
        ])
        for path in candidates {
            if FileManager.default.isExecutableFile(atPath: path) {
                return path
            }
        }
        return which("ffmpeg")
    }

    func locateFFprobe() -> String? {
        if let ffmpeg = locateFFmpeg() {
            let sibling = (ffmpeg as NSString).deletingLastPathComponent + "/ffprobe"
            if FileManager.default.isExecutableFile(atPath: sibling) {
                return sibling
            }
        }
        if let bundled = Bundle.main.path(forResource: "ffprobe", ofType: nil) {
            if FileManager.default.isExecutableFile(atPath: bundled) {
                return bundled
            }
        }
        for path in ["/opt/homebrew/bin/ffprobe", "/usr/local/bin/ffprobe", "/usr/bin/ffprobe"] {
            if FileManager.default.isExecutableFile(atPath: path) {
                return path
            }
        }
        return which("ffprobe")
    }

    private func which(_ binary: String) -> String? {
        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: "/usr/bin/which")
        proc.arguments = [binary]
        let pipe = Pipe()
        proc.standardOutput = pipe
        proc.standardError = Pipe()
        do {
            try proc.run()
            proc.waitUntilExit()
            if proc.terminationStatus == 0 {
                let data = pipe.fileHandleForReading.readDataToEndOfFile()
                let out = String(data: data, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines)
                if let out, !out.isEmpty, FileManager.default.isExecutableFile(atPath: out) {
                    return out
                }
            }
        } catch {}
        return nil
    }
}
