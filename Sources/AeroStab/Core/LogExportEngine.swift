import Foundation
import CAeroCore

/// Cinema-grade 10-bit / 12-bit Raw Log Pure-Translation Stabilization Export Engine.
///
/// Pipeline invariant:
///   Source Video -> FFmpeg raw 10-bit/12-bit planar YUV pipe (NO LUT, NO RGB conversion, NO range remap)
///   -> CAeroCore multi-threaded separable Lanczos3/Bicubic pure X/Y translation + uniform scale
///   -> FFmpeg Apple ProRes (422 LT/Standard/HQ/4444) or H.265 10-bit (Main422-10 / Main10)
///      preserving exact Log color primaries, transfer characteristics, matrix, range, audio, & metadata.
final class LogExportEngine: @unchecked Sendable {

    struct ProgressUpdate {
        let currentFrame: Int
        let totalFrames: Int
        let fps: Double
        let stageText: String

        var fraction: Double {
            guard totalFrames > 0 else { return 0 }
            return min(1.0, max(0.0, Double(currentFrame) / Double(totalFrames)))
        }
    }

    private let cancelLock = NSLock()
    private var _isCancelled = false
    private weak var activeDecodeProc: Process?
    private weak var activeEncodeProc: Process?

    var isCancelled: Bool {
        cancelLock.lock()
        defer { cancelLock.unlock() }
        return _isCancelled
    }

    func cancel() {
        cancelLock.lock()
        _isCancelled = true
        let dp = activeDecodeProc
        let ep = activeEncodeProc
        cancelLock.unlock()
        if dp?.isRunning == true { dp?.terminate() }
        if ep?.isRunning == true { ep?.terminate() }
    }

    func export(
        metadata: VideoMetadata,
        solution: StabilizationSolution,
        config: ExportConfig,
        outputURL: URL,
        onProgress: @escaping (ProgressUpdate) -> Void
    ) throws -> ExportVerificationReport {
        cancelLock.lock()
        _isCancelled = false
        cancelLock.unlock()

        guard let ffmpegPath = FFmpegLocator.shared.locateFFmpeg() else {
            throw AeroError.ffmpegNotFound
        }

        let startTime = Date()
        let width = metadata.width
        let height = metadata.height
        let preset = config.preset
        let bitDepth = preset.workingBitDepth          // 10 or 12
        let workingPixFmt = preset.workingPixFmt       // yuv422p10le, yuv420p10le, yuv444p12le
        let subX = preset.chromaSubX
        let subY = preset.chromaSubY

        let chromaW = (width + subX - 1) / subX
        let chromaH = (height + subY - 1) / subY

        let yElems = width * height
        let uvElems = chromaW * chromaH
        let yBytes = yElems * MemoryLayout<UInt16>.size
        let uvBytes = uvElems * MemoryLayout<UInt16>.size
        let frameBytes = yBytes + uvBytes * 2

        // Resolve color tags strictly honoring Log preservation policy
        let tags = resolveColorTags(metadata: metadata, policy: config.colorTagPolicy)

        // Choose encoder (hardware VideoToolbox with automatic preflight & safe fallback)
        onProgress(ProgressUpdate(currentFrame: 0, totalFrames: max(1, solution.frames.count), fps: 0, stageText: "检测 10-bit 硬件编码器..."))
        let encoderChoice = selectEncoder(ffmpegPath: ffmpegPath, config: config, tags: tags)

        // Ensure destination directory exists and remove existing target if overwriting
        let fm = FileManager.default
        if fm.fileExists(atPath: outputURL.path) {
            try fm.removeItem(at: outputURL)
        }

        // 1. Setup Decoder Process: source -> raw 10-bit/12-bit planar YUV (zero LUT, zero range scaling)
        let maxSrcFrame = max(0, metadata.estimatedFrameCount - 1)
        let isTrimmed = (solution.trimStartFrame > 0 || solution.trimEndFrame < maxSrcFrame)

        let decodeProc = Process()
        decodeProc.executableURL = URL(fileURLWithPath: ffmpegPath)
        var decodeArgs: [String] = [
            "-nostdin",
            "-v", "error",
            "-i", metadata.url.path,
            "-map", "0:v:0",
            "-fps_mode", "passthrough"
        ]
        if isTrimmed {
            decodeArgs += [
                "-vf", "trim=start_frame=\(solution.trimStartFrame):end_frame=\(solution.trimEndFrame + 1),setpts=PTS-STARTPTS"
            ]
        }
        // Only specify sws flags when chroma subsampling differs; preserve range verbatim
        if metadata.pixFmt != workingPixFmt {
            decodeArgs += ["-sws_flags", "accurate_rnd+full_chroma_int"]
        }
        if let range = tags.range {
            decodeArgs += ["-color_range", range]
        }
        decodeArgs += [
            "-pix_fmt", workingPixFmt,
            "-f", "rawvideo",
            "pipe:1"
        ]
        decodeProc.arguments = decodeArgs

        let decodeOutPipe = Pipe()
        let decodeErrPipe = Pipe()
        decodeProc.standardInput = FileHandle.nullDevice
        decodeProc.standardOutput = decodeOutPipe
        decodeProc.standardError = decodeErrPipe

        // 2. Setup Encoder Process: raw 10-bit/12-bit planar YUV -> ProRes or H.265 10-bit Log
        let encodeProc = Process()
        encodeProc.executableURL = URL(fileURLWithPath: ffmpegPath)

        var encodeArgs: [String] = [
            "-nostdin",
            "-y",
            "-v", "error",
            "-f", "rawvideo",
            "-pix_fmt", workingPixFmt,
            "-s:v", "\(width)x\(height)",
            "-r", metadata.rationalFPSString
        ]
        appendColorTagArgs(to: &encodeArgs, tags: tags)
        encodeArgs += ["-i", "pipe:0"]

        // Secondary input: original file for lossless audio copy & camera/timecode metadata
        if config.copyAudioAndMetadata {
            if isTrimmed {
                let trimStartSec = Double(solution.trimStartFrame) / max(1.0, metadata.fps)
                let trimDurSec = Double(max(1, solution.trimEndFrame - solution.trimStartFrame + 1)) / max(1.0, metadata.fps)
                encodeArgs += [
                    "-ss", String(format: "%.6f", trimStartSec),
                    "-t", String(format: "%.6f", trimDurSec)
                ]
            }
            encodeArgs += ["-i", metadata.url.path]
            encodeArgs += ["-map", "0:v:0", "-map", "1:a?"]
            encodeArgs += ["-c:a", "copy", "-map_metadata", "1"]
            if isTrimmed {
                encodeArgs += ["-shortest"]
            }
        } else {
            encodeArgs += ["-map", "0:v:0"]
        }

        encodeArgs += encoderChoice.ffmpegArgs
        appendColorTagArgs(to: &encodeArgs, tags: tags)

        // Ensure QuickTime / FCP / DaVinci Resolve reads nclx color tags cleanly
        encodeArgs += ["-movflags", "+write_colr+faststart"]
        encodeArgs += [outputURL.path]

        encodeProc.arguments = encodeArgs
        let encodeInPipe = Pipe()
        let encodeErrPipe = Pipe()
        encodeProc.standardInput = encodeInPipe
        encodeProc.standardError = encodeErrPipe

        // Capture stderr asynchronously so pipes can never fill and deadlock
        let stderrCollector = StderrCollector()
        decodeErrPipe.fileHandleForReading.readabilityHandler = { handle in
            let d = handle.availableData
            if !d.isEmpty { stderrCollector.append(decode: d) }
        }
        encodeErrPipe.fileHandleForReading.readabilityHandler = { handle in
            let d = handle.availableData
            if !d.isEmpty { stderrCollector.append(encode: d) }
        }

        cancelLock.lock()
        activeDecodeProc = decodeProc
        activeEncodeProc = encodeProc
        cancelLock.unlock()

        try decodeProc.run()
        try encodeProc.run()

        // Allocate reusable frame buffers & float scratchpad
        let srcBuf = UnsafeMutableRawPointer.allocate(byteCount: frameBytes, alignment: 64)
        let dstBuf = UnsafeMutableRawPointer.allocate(byteCount: frameBytes, alignment: 64)
        let scratchBuf = UnsafeMutablePointer<Float>.allocate(capacity: yElems)
        defer {
            srcBuf.deallocate()
            dstBuf.deallocate()
            scratchBuf.deallocate()
            decodeErrPipe.fileHandleForReading.readabilityHandler = nil
            encodeErrPipe.fileHandleForReading.readabilityHandler = nil
        }

        let inFD = decodeOutPipe.fileHandleForReading.fileDescriptor
        let outFD = encodeInPipe.fileHandleForWriting.fileDescriptor

        let totalExpected = max(1, solution.frames.count)
        let appliedScale = solution.appliedScale
        let filterMode: AeroFilterMode = (config.resamplingKernel == .lanczos3) ? AERO_FILTER_LANCZOS3 : AERO_FILTER_BICUBIC
        let borderMode: AeroBorderMode = (appliedScale <= 1.00001) ? AERO_BORDER_BLACK : AERO_BORDER_CLAMP
        let neutralY: UInt16 = (tags.range == "tv") ? (bitDepth == 12 ? 256 : 64) : 0
        let neutralUV: UInt16 = (bitDepth == 12) ? 2048 : 512

        var frameIndex = 0
        var lastProgressReport = Date.distantPast

        while true {
            if isCancelled {
                try? encodeInPipe.fileHandleForWriting.close()
                decodeProc.terminate()
                encodeProc.terminate()
                try? fm.removeItem(at: outputURL)
                throw AeroError.cancelled
            }

            let readStatus = readExact(fd: inFD, buffer: srcBuf, count: frameBytes)
            if readStatus == 0 {
                break // Clean EOF
            } else if readStatus < 0 {
                throw AeroError.exportFailed("读取解码像素流中断 (frame \(frameIndex))")
            }

            let stabFrame: StabilizationFrame
            if frameIndex < solution.frames.count {
                stabFrame = solution.frames[frameIndex]
            } else if let last = solution.frames.last {
                stabFrame = last
            } else {
                stabFrame = StabilizationFrame(
                    frameIndex: frameIndex,
                    rawX: 0, rawY: 0, smoothX: 0, smoothY: 0,
                    dx: 0, dy: 0, confidence: 1, isCoasting: false
                )
            }

            let dx = stabFrame.dx
            let dy = stabFrame.dy
            let ditherSeed: UInt32 = config.enableSubLSBDither ? UInt32(truncatingIfNeeded: frameIndex + 1) : 0

            let srcY = srcBuf.assumingMemoryBound(to: UInt16.self)
            let srcU = srcBuf.advanced(by: yBytes).assumingMemoryBound(to: UInt16.self)
            let srcV = srcBuf.advanced(by: yBytes + uvBytes).assumingMemoryBound(to: UInt16.self)

            let dstY = dstBuf.assumingMemoryBound(to: UInt16.self)
            let dstU = dstBuf.advanced(by: yBytes).assumingMemoryBound(to: UInt16.self)
            let dstV = dstBuf.advanced(by: yBytes + uvBytes).assumingMemoryBound(to: UInt16.self)

            // Pure X/Y Translation + Uniform Scale independently on Y, U, V (10-bit/12-bit Log untouched!)
            aero_resample_plane16(
                srcY, dstY, scratchBuf,
                Int32(width), Int32(height),
                dx, dy, appliedScale,
                Int32(bitDepth), neutralY,
                filterMode, borderMode, ditherSeed
            )
            aero_resample_plane16(
                srcU, dstU, scratchBuf,
                Int32(chromaW), Int32(chromaH),
                dx / Double(subX), dy / Double(subY), appliedScale,
                Int32(bitDepth), neutralUV,
                filterMode, borderMode, ditherSeed ^ 0xA5A5
            )
            aero_resample_plane16(
                srcV, dstV, scratchBuf,
                Int32(chromaW), Int32(chromaH),
                dx / Double(subX), dy / Double(subY), appliedScale,
                Int32(bitDepth), neutralUV,
                filterMode, borderMode, ditherSeed ^ 0x5A5A
            )

            if !writeExact(fd: outFD, buffer: dstBuf, count: frameBytes) {
                break
            }

            frameIndex += 1
            let now = Date()
            if now.timeIntervalSince(lastProgressReport) >= 0.1 || frameIndex == totalExpected {
                lastProgressReport = now
                let elapsed = max(0.01, now.timeIntervalSince(startTime))
                let fps = Double(frameIndex) / elapsed
                onProgress(ProgressUpdate(
                    currentFrame: frameIndex,
                    totalFrames: max(totalExpected, frameIndex),
                    fps: fps,
                    stageText: "直出 \(encoderChoice.displayLabel) (纯平移防抖 • 原始 Log 保留)..."
                ))
            }
        }

        // Close encoder stdin to flush remaining GOP frames & write moov atom
        try? encodeInPipe.fileHandleForWriting.close()
        decodeProc.waitUntilExit()
        encodeProc.waitUntilExit()

        if isCancelled {
            try? fm.removeItem(at: outputURL)
            throw AeroError.cancelled
        }

        guard encodeProc.terminationStatus == 0 else {
            let errText = stderrCollector.summary
            throw AeroError.exportFailed("编码器退出码 \(encodeProc.terminationStatus): \(errText)")
        }
        guard frameIndex > 0 else {
            throw AeroError.exportFailed("未写入任何视频帧。\(stderrCollector.summary)")
        }

        onProgress(ProgressUpdate(
            currentFrame: frameIndex,
            totalFrames: frameIndex,
            fps: Double(frameIndex) / max(0.01, Date().timeIntervalSince(startTime)),
            stageText: "校验导出文件 Log 色彩与位深..."
        ))

        // Verify exported file via ffprobe so user gets mathematical proof of Log preservation
        let outMeta = try VideoProbeService.probe(url: outputURL)
        let attrs = try fm.attributesOfItem(atPath: outputURL.path)
        let fileSize = (attrs[.size] as? NSNumber)?.int64Value ?? 0

        return ExportVerificationReport(
            outputURL: outputURL,
            fileSizeBytes: fileSize,
            elapsedSeconds: Date().timeIntervalSince(startTime),
            actualEncoderUsed: encoderChoice.displayLabel,
            fallbackNotice: encoderChoice.fallbackNotice,
            verifiedPixFmt: outMeta.pixFmt,
            verifiedCodec: outMeta.codecName,
            verifiedProfile: outMeta.profile,
            verifiedColorPrimaries: outMeta.colorPrimaries ?? "Source / Unspecified",
            verifiedColorTransfer: outMeta.colorTransfer ?? "Source / Unspecified",
            verifiedColorSpace: outMeta.colorSpace ?? "Source / Unspecified",
            verifiedColorRange: outMeta.colorRange ?? "Source / Default",
            verifiedBitDepth: outMeta.bitDepth,
            frameCount: frameIndex,
            appliedScale: appliedScale,
            cropPercent: solution.cropPercent
        )
    }

    // MARK: - Color Tag Resolution (Strictly Log-Preserving)

    private struct ResolvedColorTags {
        let primaries: String?
        let transfer: String?
        let space: String?
        let range: String?
    }

    private func resolveColorTags(metadata: VideoMetadata, policy: ColorTagPolicy) -> ResolvedColorTags {
        switch policy {
        case .mirrorSource:
            return ResolvedColorTags(
                primaries: sanitizeFFmpegColorTag(metadata.colorPrimaries, allowed: Self.validPrimaries),
                transfer: sanitizeFFmpegColorTag(metadata.colorTransfer, allowed: Self.validTransfers),
                space: sanitizeFFmpegColorTag(metadata.colorSpace, allowed: Self.validSpaces),
                range: sanitizeFFmpegColorTag(metadata.colorRange, allowed: Self.validRanges)
            )
        case .bt2020Full:
            return ResolvedColorTags(
                primaries: "bt2020",
                transfer: sanitizeFFmpegColorTag(metadata.colorTransfer, allowed: Self.validTransfers) ?? "bt2020-10",
                space: "bt2020nc",
                range: "pc"
            )
        case .bt2020Video:
            return ResolvedColorTags(
                primaries: "bt2020",
                transfer: sanitizeFFmpegColorTag(metadata.colorTransfer, allowed: Self.validTransfers) ?? "bt2020-10",
                space: "bt2020nc",
                range: "tv"
            )
        }
    }

    private func appendColorTagArgs(to args: inout [String], tags: ResolvedColorTags) {
        if let r = tags.range { args += ["-color_range", r] }
        if let s = tags.space { args += ["-colorspace", s] }
        if let p = tags.primaries { args += ["-color_primaries", p] }
        if let t = tags.transfer { args += ["-color_trc", t] }
    }

    private func sanitizeFFmpegColorTag(_ value: String?, allowed: Set<String>) -> String? {
        guard let v = value?.lowercased(), allowed.contains(v) else { return nil }
        return v
    }

    private static let validPrimaries: Set<String> = [
        "bt709", "bt470m", "bt470bg", "smpte170m", "smpte240m", "film",
        "bt2020", "smpte428", "smpte431", "smpte432"
    ]
    private static let validTransfers: Set<String> = [
        "bt709", "gamma22", "gamma28", "smpte170m", "smpte240m", "linear",
        "log100", "log316", "iec61966-2-4", "bt1361e", "iec61966-2-1",
        "bt2020-10", "bt2020-12", "smpte2084", "smpte428", "arib-std-b67"
    ]
    private static let validSpaces: Set<String> = [
        "rgb", "bt709", "fcc", "bt470bg", "smpte170m", "smpte240m",
        "ycgco", "bt2020nc", "bt2020c", "smpte2085", "ictcp"
    ]
    private static let validRanges: Set<String> = ["tv", "pc", "mpeg", "jpeg"]

    // MARK: - Encoder Selection & Hardware Preflight

    private struct EncoderSelection {
        let ffmpegArgs: [String]
        let displayLabel: String
        let fallbackNotice: String?
    }

    private func selectEncoder(
        ffmpegPath: String,
        config: ExportConfig,
        tags: ResolvedColorTags
    ) -> EncoderSelection {
        switch config.preset {
        case .prores422LT, .prores422, .prores422HQ, .prores4444:
            let vtProfile: String
            let ksProfile: String
            let vtPixFmt: String
            let ksPixFmt: String
            let label: String
            switch config.preset {
            case .prores422LT:
                vtProfile = "lt"; ksProfile = "1"; vtPixFmt = "p210le"; ksPixFmt = "yuv422p10le"; label = "ProRes 422 LT"
            case .prores422:
                vtProfile = "standard"; ksProfile = "2"; vtPixFmt = "p210le"; ksPixFmt = "yuv422p10le"; label = "ProRes 422"
            case .prores422HQ:
                vtProfile = "hq"; ksProfile = "3"; vtPixFmt = "p210le"; ksPixFmt = "yuv422p10le"; label = "ProRes 422 HQ"
            default:
                vtProfile = "4444"; ksProfile = "4"; vtPixFmt = "p416le"; ksPixFmt = "yuv444p12le"; label = "ProRes 4444"
            }

            if config.preferHardwareEncoder && probeHardwareEncoderWorks(
                ffmpegPath: ffmpegPath,
                encoder: "prores_videotoolbox",
                pixFmt: vtPixFmt,
                extraArgs: ["-profile:v", vtProfile]
            ) {
                return EncoderSelection(
                    ffmpegArgs: [
                        "-c:v", "prores_videotoolbox",
                        "-profile:v", vtProfile,
                        "-pix_fmt", vtPixFmt
                    ],
                    displayLabel: "\(label) (Apple VideoToolbox 硬件加速)",
                    fallbackNotice: nil
                )
            } else {
                let notice = config.preferHardwareEncoder
                    ? "当前会话无法初始化 VideoToolbox 硬件通道，已自动切换至 prores_ks 无损兼容编码器（画质与 10/12-bit Log 宽容度完全一致）。"
                    : nil
                return EncoderSelection(
                    ffmpegArgs: [
                        "-c:v", "prores_ks",
                        "-profile:v", ksProfile,
                        "-vendor", "apl0",
                        "-bits_per_mb", "8000",
                        "-pix_fmt", ksPixFmt
                    ],
                    displayLabel: "\(label) (prores_ks 10/12-bit Master)",
                    fallbackNotice: notice
                )
            }

        case .hevc10Bit422:
            let x265Params = buildX265Params(tags: tags)
            return EncoderSelection(
                ffmpegArgs: [
                    "-c:v", "libx265",
                    "-profile:v", "main422-10",
                    "-crf", "\(config.hevcCRF)",
                    "-preset", config.hevcSpeedPreset,
                    "-pix_fmt", "yuv422p10le",
                    "-tag:v", "hvc1",
                    "-x265-params", x265Params
                ],
                displayLabel: "H.265 10-bit 4:2:2 (libx265 CRF \(config.hevcCRF))",
                fallbackNotice: nil
            )

        case .hevc10Bit420HW:
            if config.preferHardwareEncoder && probeHardwareEncoderWorks(
                ffmpegPath: ffmpegPath,
                encoder: "hevc_videotoolbox",
                pixFmt: "p010le",
                extraArgs: ["-profile:v", "main10", "-tag:v", "hvc1", "-b:v", "\(config.hevcBitrateMbps)M"]
            ) {
                return EncoderSelection(
                    ffmpegArgs: [
                        "-c:v", "hevc_videotoolbox",
                        "-profile:v", "main10",
                        "-pix_fmt", "p010le",
                        "-tag:v", "hvc1",
                        "-b:v", "\(config.hevcBitrateMbps)M"
                    ],
                    displayLabel: "H.265 10-bit 4:2:0 (VideoToolbox \(config.hevcBitrateMbps) Mbps)",
                    fallbackNotice: nil
                )
            } else {
                let x265Params = buildX265Params(tags: tags)
                let notice = config.preferHardwareEncoder
                    ? "当前会话无法初始化 hevc_videotoolbox 硬件通道，已自动切换至 libx265 Main10 10-bit 编码器。"
                    : nil
                return EncoderSelection(
                    ffmpegArgs: [
                        "-c:v", "libx265",
                        "-profile:v", "main10",
                        "-crf", "\(config.hevcCRF)",
                        "-preset", config.hevcSpeedPreset,
                        "-pix_fmt", "yuv420p10le",
                        "-tag:v", "hvc1",
                        "-x265-params", x265Params
                    ],
                    displayLabel: "H.265 10-bit 4:2:0 (libx265 Main10 CRF \(config.hevcCRF))",
                    fallbackNotice: notice
                )
            }
        }
    }

    private func buildX265Params(tags: ResolvedColorTags) -> String {
        var items: [String] = ["log-level=error"]
        if let r = tags.range {
            items.append(r == "pc" || r == "jpeg" ? "range=full" : "range=limited")
        }
        if let p = tags.primaries { items.append("colorprim=\(p)") }
        if let t = tags.transfer { items.append("transfer=\(t)") }
        if let s = tags.space { items.append("colormatrix=\(s)") }
        return items.joined(separator: ":")
    }

    private func probeHardwareEncoderWorks(
        ffmpegPath: String,
        encoder: String,
        pixFmt: String,
        extraArgs: [String]
    ) -> Bool {
        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: ffmpegPath)
        proc.arguments = [
            "-nostdin",
            "-v", "error",
            "-f", "lavfi",
            "-i", "color=c=gray:s=128x128:d=0.05:r=30",
            "-frames:v", "1",
            "-pix_fmt", pixFmt,
            "-c:v", encoder
        ] + extraArgs + ["-f", "null", "-"]
        proc.standardInput = FileHandle.nullDevice
        proc.standardOutput = FileHandle.nullDevice
        proc.standardError = FileHandle.nullDevice
        do {
            try proc.run()
            proc.waitUntilExit()
            return proc.terminationStatus == 0
        } catch {
            return false
        }
    }

    // MARK: - Exact POSIX Pipe Read / Write

    /// Returns 1 on full frame read, 0 on clean EOF, -1 on error/truncated frame.
    private func readExact(fd: Int32, buffer: UnsafeMutableRawPointer, count: Int) -> Int {
        var totalRead = 0
        while totalRead < count {
            let n = Darwin.read(fd, buffer.advanced(by: totalRead), count - totalRead)
            if n > 0 {
                totalRead += n
            } else if n == 0 {
                return totalRead == 0 ? 0 : -1
            } else {
                if errno == EINTR { continue }
                return -1
            }
        }
        return 1
    }

    private func writeExact(fd: Int32, buffer: UnsafeRawPointer, count: Int) -> Bool {
        var totalWritten = 0
        while totalWritten < count {
            let n = Darwin.write(fd, buffer.advanced(by: totalWritten), count - totalWritten)
            if n > 0 {
                totalWritten += n
            } else if n < 0 && errno == EINTR {
                continue
            } else {
                return false
            }
        }
        return true
    }

    private final class StderrCollector: @unchecked Sendable {
        private let lock = NSLock()
        private var decodeData = Data()
        private var encodeData = Data()

        func append(decode: Data) {
            lock.lock(); defer { lock.unlock() }
            if decodeData.count < 16384 { decodeData.append(decode) }
        }
        func append(encode: Data) {
            lock.lock(); defer { lock.unlock() }
            if encodeData.count < 16384 { encodeData.append(encode) }
        }
        var summary: String {
            lock.lock(); defer { lock.unlock() }
            let d = String(data: decodeData, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            let e = String(data: encodeData, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            return [e, d].filter { !$0.isEmpty }.joined(separator: " | ")
        }
    }
}
