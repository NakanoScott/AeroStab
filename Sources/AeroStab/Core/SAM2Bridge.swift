import Foundation

/// Diagnostics and bridge for the optional Meta SAM 2 (Segment Anything Model 2) Video Predictor
/// running locally on Apple Silicon PyTorch MPS.
final class SAM2Bridge {
    static let shared = SAM2Bridge()

    private let pythonPathKey = "AeroStab.SAM2.PythonPath"
    private let checkpointPathKey = "AeroStab.SAM2.CheckpointPath"
    private let modelConfigKey = "AeroStab.SAM2.ModelConfig"

    var pythonPath: String {
        get { UserDefaults.standard.string(forKey: pythonPathKey) ?? defaultPythonCandidate() }
        set { UserDefaults.standard.setValue(newValue, forKey: pythonPathKey) }
    }

    var checkpointPath: String {
        get { UserDefaults.standard.string(forKey: checkpointPathKey) ?? "" }
        set { UserDefaults.standard.setValue(newValue, forKey: checkpointPathKey) }
    }

    var modelConfigName: String {
        get { UserDefaults.standard.string(forKey: modelConfigKey) ?? "configs/sam2.1/sam2.1_hiera_small.yaml" }
        set { UserDefaults.standard.setValue(newValue, forKey: modelConfigKey) }
    }

    struct EnvironmentStatus: Equatable {
        let pythonFound: Bool
        let torchMPSAvailable: Bool
        let sam2Installed: Bool
        let checkpointExists: Bool
        let summary: String

        var isReady: Bool {
            pythonFound && sam2Installed && checkpointExists
        }
    }

    func locateWorkerScript() -> String? {
        if let bundled = Bundle.main.path(forResource: "sam2_tracker_worker", ofType: "py") {
            return bundled
        }
        // Fallback for `swift run` development launches
        let cwd = FileManager.default.currentDirectoryPath
        let candidates = [
            cwd + "/Resources/sam2_tracker_worker.py",
            (Bundle.main.bundlePath as NSString).deletingLastPathComponent + "/Resources/sam2_tracker_worker.py"
        ]
        for p in candidates where FileManager.default.fileExists(atPath: p) {
            return p
        }
        return nil
    }

    func checkEnvironment() -> EnvironmentStatus {
        let py = pythonPath.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !py.isEmpty, FileManager.default.isExecutableFile(atPath: py) else {
            return EnvironmentStatus(
                pythonFound: false,
                torchMPSAvailable: false,
                sam2Installed: false,
                checkpointExists: false,
                summary: "未找到指定的 Python 解释器 (\(py.isEmpty ? "未设置" : py))。内置 AeroMask 混合引擎无需 Python 即可直接使用。"
            )
        }

        let ckptExists = !checkpointPath.isEmpty && FileManager.default.fileExists(atPath: checkpointPath)

        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: py)
        proc.arguments = [
            "-c",
            """
            import json
            res = {"torch": False, "mps": False, "sam2": False}
            try:
                import torch
                res["torch"] = True
                res["mps"] = bool(getattr(torch.backends, "mps", None) and torch.backends.mps.is_available())
            except Exception:
                pass
            try:
                import sam2
                res["sam2"] = True
            except Exception:
                pass
            print(json.dumps(res))
            """
        ]
        let outPipe = Pipe()
        proc.standardInput = FileHandle.nullDevice
        proc.standardOutput = outPipe
        proc.standardError = FileHandle.nullDevice
        do {
            try proc.run()
            let data = outPipe.fileHandleForReading.readDataToEndOfFile()
            proc.waitUntilExit()
            if let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Bool] {
                let mps = obj["mps"] ?? false
                let sam2 = obj["sam2"] ?? false
                let summary: String
                if sam2 && ckptExists {
                    summary = mps
                        ? "SAM 2 已就绪（Apple Silicon MPS GPU 加速已启用）。"
                        : "SAM 2 已就绪（CPU 模式）。"
                } else if !sam2 {
                    summary = "当前 Python 尚未安装 sam2 包（可在配置面板一键复制安装命令）。"
                } else {
                    summary = "sam2 包已安装，请选择 SAM 2 权重文件 (.pt)。"
                }
                return EnvironmentStatus(
                    pythonFound: true,
                    torchMPSAvailable: mps,
                    sam2Installed: sam2,
                    checkpointExists: ckptExists,
                    summary: summary
                )
            }
        } catch {}

        return EnvironmentStatus(
            pythonFound: true,
            torchMPSAvailable: false,
            sam2Installed: false,
            checkpointExists: ckptExists,
            summary: "无法查询 Python 环境。"
        )
    }

    func runTracking(
        metadata: VideoMetadata,
        keyframes: [TrackKeyframe],
        trimStartFrame: Int = 0,
        trimEndFrame: Int? = nil,
        onProgress: @escaping (AircraftTracker.Progress) -> Void
    ) throws -> [TrackSample] {
        let status = checkEnvironment()
        guard status.isReady else {
            throw AeroError.sam2NotConfigured(status.summary)
        }
        guard let scriptPath = locateWorkerScript() else {
            throw AeroError.sam2NotConfigured("找不到 sam2_tracker_worker.py 桥接脚本。")
        }
        guard let ffmpegPath = FFmpegLocator.shared.locateFFmpeg() else {
            throw AeroError.ffmpegNotFound
        }

        let tmpDir = FileManager.default.temporaryDirectory.appendingPathComponent("aerostab_sam2_\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: tmpDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tmpDir) }

        let kfURL = tmpDir.appendingPathComponent("keyframes.json")
        let outJSONURL = tmpDir.appendingPathComponent("track_result.json")

        let kfPayload: [[String: Any]] = keyframes.map { kf in
            [
                "frameIndex": kf.frameIndex,
                "centerX": kf.centerX,
                "centerY": kf.centerY,
                "boxWidth": kf.boxWidth,
                "boxHeight": kf.boxHeight,
                "negativePoints": kf.negativePoints.map { ["x": Double($0.x), "y": Double($0.y)] }
            ]
        }
        let kfData = try JSONSerialization.data(withJSONObject: kfPayload, options: [.prettyPrinted])
        try kfData.write(to: kfURL)

        let maxFrame = max(0, metadata.estimatedFrameCount - 1)
        let startF = max(0, min(maxFrame, trimStartFrame))
        let endF = max(startF, min(maxFrame, trimEndFrame ?? maxFrame))

        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: pythonPath)
        proc.arguments = [
            scriptPath,
            "--video", metadata.url.path,
            "--ffmpeg", ffmpegPath,
            "--keyframes", kfURL.path,
            "--output", outJSONURL.path,
            "--checkpoint", checkpointPath,
            "--model-cfg", modelConfigName,
            "--width", "\(metadata.width)",
            "--height", "\(metadata.height)",
            "--trim-start", "\(startF)",
            "--trim-end", "\(endF)"
        ]

        let outPipe = Pipe()
        let errPipe = Pipe()
        proc.standardInput = FileHandle.nullDevice
        proc.standardOutput = outPipe
        proc.standardError = errPipe

        var errText = ""
        errPipe.fileHandleForReading.readabilityHandler = { handle in
            let d = handle.availableData
            if let s = String(data: d, encoding: .utf8), !s.isEmpty { errText += s }
        }

        onProgress(AircraftTracker.Progress(
            currentFrame: 0,
            totalFrames: max(1, metadata.estimatedFrameCount),
            stageText: "正在启动 SAM 2 Video Predictor (MPS)..."
        ))

        try proc.run()

        // Stream PROGRESS lines from stdout
        let readHandle = outPipe.fileHandleForReading
        var lineBuf = ""
        while true {
            let chunk = readHandle.availableData
            if chunk.isEmpty { break }
            if let s = String(data: chunk, encoding: .utf8) {
                lineBuf += s
                while let nl = lineBuf.firstIndex(of: "\n") {
                    let line = String(lineBuf[..<nl]).trimmingCharacters(in: .whitespacesAndNewlines)
                    lineBuf = String(lineBuf[lineBuf.index(after: nl)...])
                    if line.hasPrefix("PROGRESS ") {
                        let parts = line.split(separator: " ", maxSplits: 3)
                        if parts.count >= 3, let cur = Int(parts[1]), let tot = Int(parts[2]) {
                            let msg = parts.count == 4 ? String(parts[3]) : "SAM 2 语义掩膜追踪中..."
                            onProgress(AircraftTracker.Progress(currentFrame: cur, totalFrames: max(1, tot), stageText: msg))
                        }
                    }
                }
            }
        }

        proc.waitUntilExit()
        errPipe.fileHandleForReading.readabilityHandler = nil

        guard proc.terminationStatus == 0, FileManager.default.fileExists(atPath: outJSONURL.path) else {
            throw AeroError.trackingFailed("SAM 2 执行失败: \(errText.suffix(600))")
        }

        let resData = try Data(contentsOf: outJSONURL)
        guard let arr = try JSONSerialization.jsonObject(with: resData) as? [[String: Any]] else {
            throw AeroError.trackingFailed("SAM 2 输出 JSON 格式无效")
        }

        return arr.compactMap { item -> TrackSample? in
            guard let f = item["frameIndex"] as? Int,
                  let x = item["rawX"] as? Double,
                  let y = item["rawY"] as? Double else { return nil }
            return TrackSample(
                frameIndex: f,
                rawX: x,
                rawY: y,
                boxWidth: item["boxWidth"] as? Double ?? 80,
                boxHeight: item["boxHeight"] as? Double ?? 80,
                confidence: item["confidence"] as? Double ?? 0.9,
                isCoasting: item["isCoasting"] as? Bool ?? false,
                isKeyframe: item["isKeyframe"] as? Bool ?? false,
                methodTag: "SAM2"
            )
        }
    }

    private func defaultPythonCandidate() -> String {
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        let candidates = [
            home + "/.aerostab-sam2/bin/python",
            home + "/miniconda3/envs/sam2/bin/python",
            home + "/anaconda3/envs/sam2/bin/python",
            "/opt/homebrew/bin/python3",
            "/usr/local/bin/python3",
            "/usr/bin/python3"
        ]
        for c in candidates where FileManager.default.isExecutableFile(atPath: c) {
            return c
        }
        return "/opt/homebrew/bin/python3"
    }

    static var setupShellSnippet: String {
        """
        # 1. 创建独立的 Python 虚拟环境 (推荐 Python 3.11+)
        python3 -m venv ~/.aerostab-sam2
        source ~/.aerostab-sam2/bin/activate

        # 2. 安装 Apple Silicon PyTorch (含 MPS GPU 加速) 与 Meta SAM 2
        pip install --upgrade pip
        pip install torch torchvision numpy pillow
        pip install git+https://github.com/facebookresearch/sam2.git

        # 3. 下载 SAM 2.1 Hiera Small 权重 (~185MB, M1 Max 速度极快且精度极高)
        mkdir -p ~/.aerostab-sam2/checkpoints
        curl -L -o ~/.aerostab-sam2/checkpoints/sam2.1_hiera_small.pt \\
          https://dl.fbaipublicfiles.com/segment_anything_2/092824/sam2.1_hiera_small.pt
        """
    }
}
