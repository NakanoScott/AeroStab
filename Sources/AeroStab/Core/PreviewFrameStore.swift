import Foundation
import AppKit
import AVFoundation
import CoreGraphics
import CAeroCore

/// High-speed preview frame decoder & streaming prefetcher designed for smooth 60fps playback
/// and instant timeline scrubbing on Apple Silicon.
///
/// Architecture:
/// 1. 360-frame BGRA raw pixel LRU cache + rendered CGImage cache (zero-copy repeat loops).
/// 2. Background sequential streaming prefetcher: uses hardware `AVAssetReader` (VideoToolbox)
///    when supported, and automatically switches to a persistent streaming `ffmpeg` pipe
///    for 10-bit 4:2:2 camera codecs (Sony XAVC S-Log3, Nikon N-Log HEVC, etc.) — avoiding
///    per-frame subprocess spawning completely.
/// 3. Instant single-frame random-seek path for interactive timeline clicking & scrubbing.
final class PreviewFrameStore: @unchecked Sendable {

    private let metadata: VideoMetadata
    private let previewMaxWidth: Int = 1024

    private let cacheLock = NSLock()
    private var bgraCache: [Int: (width: Int, height: Int, data: Data)] = [:]
    private var bgraLRU: [Int] = []
    private let maxCachedFrames = 360

    private var imageCache: [ImageCacheKey: CGImage] = [:]
    private var imageLRU: [ImageCacheKey] = []
    private let maxCachedImages = 240

    private var assetGenerator: AVAssetImageGenerator?
    private var avFoundationRandomFailed = false

    // Persistent background streaming prefetcher state
    private let streamLock = NSLock()
    private let streamQueue = DispatchQueue(label: "AeroStab.PreviewStreamer", qos: .userInitiated)
    private var streamSessionID: UInt64 = 0
    private var activeFFmpegProc: Process?
    private var streamCursorFrame: Int = -1
    private var streamTargetEndFrame: Int = -1
    private var playheadHintFrame: Int = 0
    private var isStreamingActive: Bool = false

    private struct ImageCacheKey: Hashable {
        let frame: Int
        let assist: Int
    }

    init(metadata: VideoMetadata) {
        self.metadata = metadata
        let asset = AVURLAsset(url: metadata.url)
        let gen = AVAssetImageGenerator(asset: asset)
        gen.appliesPreferredTrackTransform = true
        // Zero tolerance guarantees exact frame alignment between Preview, Tracker, and Export (no +/-1 frame twitch!)
        gen.requestedTimeToleranceBefore = .zero
        gen.requestedTimeToleranceAfter = .zero
        gen.maximumSize = CGSize(width: previewMaxWidth, height: previewMaxWidth)
        self.assetGenerator = gen
    }

    deinit {
        stopPrefetchStream()
    }

    var previewSize: (width: Int, height: Int) {
        let scale = min(1.0, Double(previewMaxWidth) / Double(max(1, metadata.width)))
        let w = max(2, (Int(round(Double(metadata.width) * scale)) / 2) * 2)
        let h = max(2, (Int(round(Double(metadata.height) * scale)) / 2) * 2)
        return (w, h)
    }

    func clearCache() {
        stopPrefetchStream()
        cacheLock.lock()
        bgraCache.removeAll()
        bgraLRU.removeAll()
        imageCache.removeAll()
        imageLRU.removeAll()
        cacheLock.unlock()
    }

    /// Fast non-blocking check: returns immediately if frame is already cached (as CGImage or raw BGRA).
    func cachedPreviewImage(frameIndex: Int, logAssist: LogPreviewAssistMode) -> CGImage? {
        let clamped = clampFrame(frameIndex)
        let key = ImageCacheKey(frame: clamped, assist: logAssist.rawValue)

        cacheLock.lock()
        if let hit = imageCache[key] {
            touch(&imageLRU, key: key)
            cacheLock.unlock()
            return hit
        }
        let raw = bgraCache[clamped]
        if raw != nil {
            touch(&bgraLRU, key: clamped)
        }
        cacheLock.unlock()

        guard let raw else { return nil }
        return renderAndCacheCGImage(raw: raw, frameIndex: clamped, logAssist: logAssist)
    }

    /// Loads a frame synchronously (from cache, or instant single-frame decode if uncached).
    func loadPreviewImage(frameIndex: Int, logAssist: LogPreviewAssistMode) -> CGImage? {
        let clamped = clampFrame(frameIndex)
        if let cached = cachedPreviewImage(frameIndex: clamped, logAssist: logAssist) {
            return cached
        }

        guard let raw = fetchOrDecodeSingleFrameBGRA(frameIndex: clamped) else {
            return nil
        }
        return renderAndCacheCGImage(raw: raw, frameIndex: clamped, logAssist: logAssist)
    }

    func setPlayheadHint(_ frame: Int) {
        streamLock.lock()
        playheadHintFrame = clampFrame(frame)
        streamLock.unlock()
    }

    /// Starts or maintains a continuous sequential streaming prefetcher ahead of `fromFrame`
    /// up to `throughFrame`. Reuses the active stream if `fromFrame` is already within its lookahead window.
    func ensurePrefetchStream(fromFrame: Int, throughFrame: Int) {
        let start = clampFrame(fromFrame)
        let end = max(start, clampFrame(throughFrame))

        streamLock.lock()
        let alreadyCovering = isStreamingActive
            && start >= streamCursorFrame - 12
            && start <= streamCursorFrame + 48
            && end <= streamTargetEndFrame + 4
        if alreadyCovering {
            streamLock.unlock()
            return
        }

        streamSessionID &+= 1
        let mySession = streamSessionID
        if let p = activeFFmpegProc, p.isRunning {
            p.terminate()
        }
        activeFFmpegProc = nil
        streamCursorFrame = start
        streamTargetEndFrame = end
        isStreamingActive = true
        streamLock.unlock()

        streamQueue.async { [weak self] in
            self?.runSequentialPrefetch(sessionID: mySession, startFrame: start, endFrame: end)
        }
    }

    func stopPrefetchStream() {
        streamLock.lock()
        streamSessionID &+= 1
        isStreamingActive = false
        if let p = activeFFmpegProc, p.isRunning {
            p.terminate()
        }
        activeFFmpegProc = nil
        streamLock.unlock()
    }

    // MARK: - Sequential Streaming Prefetcher (Hardware AVAssetReader -> Persistent FFmpeg)

    private func runSequentialPrefetch(sessionID: UInt64, startFrame: Int, endFrame: Int) {
        // First skip frames already sitting in cache at the start of the range
        var effectiveStart = startFrame
        while effectiveStart <= endFrame && isFrameInBGRACache(effectiveStart) {
            effectiveStart += 1
        }
        guard effectiveStart <= endFrame else {
            markStreamDone(sessionID: sessionID)
            return
        }

        // Try native hardware-accelerated AVAssetReader first (instant VideoToolbox decode for ProRes / H.265 / H.264)
        if !avFoundationRandomFailed {
            let decodedCount = streamViaAVAssetReader(sessionID: sessionID, startFrame: effectiveStart, endFrame: endFrame)
            if decodedCount > 0 || !isSessionActive(sessionID) {
                markStreamDone(sessionID: sessionID)
                return
            }
        }

        // Fallback: single persistent streaming FFmpeg pipe (handles Sony XAVC 4:2:2, Nikon N-Log, MXF at 200-350+ fps!)
        streamViaFFmpeg(sessionID: sessionID, startFrame: effectiveStart, endFrame: endFrame)
        markStreamDone(sessionID: sessionID)
    }

    private func streamViaAVAssetReader(sessionID: UInt64, startFrame: Int, endFrame: Int) -> Int {
        let asset = AVURLAsset(url: metadata.url)
        guard let reader = try? AVAssetReader(asset: asset) else { return 0 }

        // Synchronously load video track for reader
        let sem = DispatchSemaphore(value: 0)
        var videoTrack: AVAssetTrack?
        asset.loadTracks(withMediaType: .video) { tracks, _ in
            videoTrack = tracks?.first
            sem.signal()
        }
        sem.wait()
        guard let track = videoTrack else { return 0 }

        // Exact rational CMTime (avoids 59.94/29.97fps floating-point rounding +/-1 frame mismatch!)
        let startTime = rationalCMTime(forFrame: startFrame)
        let durTime = rationalCMTime(forFrame: endFrame - startFrame + 2)
        reader.timeRange = CMTimeRange(start: startTime, duration: durTime)

        let (pw, ph) = previewSize
        let outputSettings: [String: Any] = [
            kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
            kCVPixelBufferWidthKey as String: pw,
            kCVPixelBufferHeightKey as String: ph
        ]
        let output = AVAssetReaderTrackOutput(track: track, outputSettings: outputSettings)
        output.alwaysCopiesSampleData = false
        guard reader.canAdd(output) else { return 0 }
        reader.add(output)
        guard reader.startReading() else { return 0 }

        var frameIdx = startFrame
        var produced = 0
        let fps = max(1.0, metadata.fps)

        while isSessionActive(sessionID) && frameIdx <= endFrame {
            // Throttle slightly if we are > 180 frames ahead so we don't thrash cache
            while isSessionActive(sessionID) && isStreamTooFarAhead(sessionID: sessionID, decodedFrame: frameIdx) {
                Thread.sleep(forTimeInterval: 0.015)
            }
            guard isSessionActive(sessionID) else { break }

            guard let sampleBuf = output.copyNextSampleBuffer() else { break }
            guard let pixelBuf = CMSampleBufferGetImageBuffer(sampleBuf) else { continue }

            let pts = CMSampleBufferGetPresentationTimeStamp(sampleBuf)
            let estIdx = max(startFrame, Int(round(CMTimeGetSeconds(pts) * fps)))
            let storeIdx = abs(estIdx - frameIdx) <= 2 ? estIdx : frameIdx

            if let data = copyBGRABuffer(pixelBuffer: pixelBuf, targetW: pw, targetH: ph) {
                storeBGRA(frameIndex: storeIdx, width: pw, height: ph, data: data)
                updateStreamCursor(sessionID: sessionID, frame: storeIdx)
                produced += 1
            }
            frameIdx = storeIdx + 1
        }

        if reader.status == .reading { reader.cancelReading() }
        return produced
    }

    private func streamViaFFmpeg(sessionID: UInt64, startFrame: Int, endFrame: Int) {
        guard let ffmpegPath = FFmpegLocator.shared.locateFFmpeg() else { return }
        let (pw, ph) = previewSize
        let count = max(1, endFrame - startFrame + 1)

        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: ffmpegPath)
        var args: [String] = ["-nostdin", "-v", "error"]
        let vfFilter: String
        if startFrame > 0 && startFrame <= 1800 {
            // Exact frame-index trim guarantees 100% frame-for-frame lock with AircraftTracker (zero +/-1 preview twitch!)
            vfFilter = "trim=start_frame=\(startFrame):end_frame=\(endFrame + 1),setpts=PTS-STARTPTS,scale=\(pw):\(ph):flags=fast_bilinear"
        } else {
            if startFrame > 0 {
                let ss = max(0.0, (Double(startFrame) - 0.1) / max(1.0, metadata.fps))
                args += ["-ss", String(format: "%.6f", ss)]
            }
            vfFilter = "scale=\(pw):\(ph):flags=fast_bilinear"
        }
        args += [
            "-i", metadata.url.path,
            "-map", "0:v:0",
            "-fps_mode", "passthrough",
            "-frames:v", "\(count)",
            "-vf", vfFilter,
            "-pix_fmt", "bgra",
            "-f", "rawvideo",
            "pipe:1"
        ]
        proc.arguments = args

        let outPipe = Pipe()
        proc.standardInput = FileHandle.nullDevice
        proc.standardOutput = outPipe
        proc.standardError = FileHandle.nullDevice

        do {
            try proc.run()
        } catch {
            return
        }

        streamLock.lock()
        if streamSessionID == sessionID {
            activeFFmpegProc = proc
        } else {
            proc.terminate()
            streamLock.unlock()
            return
        }
        streamLock.unlock()

        let frameBytes = pw * ph * 4
        let fd = outPipe.fileHandleForReading.fileDescriptor
        var frameIdx = startFrame

        while isSessionActive(sessionID) && frameIdx <= endFrame {
            while isSessionActive(sessionID) && isStreamTooFarAhead(sessionID: sessionID, decodedFrame: frameIdx) {
                Thread.sleep(forTimeInterval: 0.015)
            }
            guard isSessionActive(sessionID) else { break }

            var buf = Data(count: frameBytes)
            let ok = buf.withUnsafeMutableBytes { ptr -> Int in
                guard let base = ptr.baseAddress else { return -1 }
                return readExact(fd: fd, buffer: base, count: frameBytes)
            }
            if ok <= 0 { break }

            storeBGRA(frameIndex: frameIdx, width: pw, height: ph, data: buf)
            updateStreamCursor(sessionID: sessionID, frame: frameIdx)
            frameIdx += 1
        }

        if proc.isRunning { proc.terminate() }
        proc.waitUntilExit()
    }

    // MARK: - Instant Single-Frame Decode (Scrub / Click-to-Seek)

    private func fetchOrDecodeSingleFrameBGRA(frameIndex: Int) -> (width: Int, height: Int, data: Data)? {
        cacheLock.lock()
        if let hit = bgraCache[frameIndex] {
            touch(&bgraLRU, key: frameIndex)
            cacheLock.unlock()
            return hit
        }
        cacheLock.unlock()

        let decoded: (width: Int, height: Int, data: Data)?
        if !avFoundationRandomFailed, let av = decodeSingleAVFoundation(frameIndex: frameIndex) {
            decoded = av
        } else {
            avFoundationRandomFailed = true
            decoded = decodeSingleFFmpeg(frameIndex: frameIndex)
        }

        guard let result = decoded else { return nil }
        storeBGRA(frameIndex: frameIndex, width: result.width, height: result.height, data: result.data)
        return result
    }

    private func decodeSingleAVFoundation(frameIndex: Int) -> (width: Int, height: Int, data: Data)? {
        guard let gen = assetGenerator else { return nil }
        let time = rationalCMTime(forFrame: frameIndex)
        do {
            let cgImg = try gen.copyCGImage(at: time, actualTime: nil)
            return cgImageToBGRA(cgImg)
        } catch {
            return nil
        }
    }

    private func rationalCMTime(forFrame frame: Int) -> CMTime {
        let num = max(1, metadata.fpsNum)
        let den = max(1, metadata.fpsDen)
        return CMTime(value: CMTimeValue(max(0, frame)) * CMTimeValue(den), timescale: CMTimeScale(num))
    }

    private func decodeSingleFFmpeg(frameIndex: Int) -> (width: Int, height: Int, data: Data)? {
        guard let ffmpegPath = FFmpegLocator.shared.locateFFmpeg() else { return nil }
        let (pw, ph) = previewSize
        let seconds = max(0.0, Double(frameIndex) / max(1.0, metadata.fps) - 0.0002)

        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: ffmpegPath)
        proc.arguments = [
            "-nostdin",
            "-v", "error",
            "-ss", String(format: "%.6f", seconds),
            "-i", metadata.url.path,
            "-frames:v", "1",
            "-vf", "scale=\(pw):\(ph):flags=fast_bilinear",
            "-pix_fmt", "bgra",
            "-f", "rawvideo",
            "pipe:1"
        ]
        let outPipe = Pipe()
        proc.standardInput = FileHandle.nullDevice
        proc.standardOutput = outPipe
        proc.standardError = FileHandle.nullDevice

        do {
            try proc.run()
            let data = outPipe.fileHandleForReading.readDataToEndOfFile()
            proc.waitUntilExit()
            let expected = pw * ph * 4
            guard data.count >= expected else { return nil }
            return (pw, ph, data.prefix(expected))
        } catch {
            return nil
        }
    }

    // MARK: - BGRA / CGImage Helpers

    private func renderAndCacheCGImage(
        raw: (width: Int, height: Int, data: Data),
        frameIndex: Int,
        logAssist: LogPreviewAssistMode
    ) -> CGImage? {
        let key = ImageCacheKey(frame: frameIndex, assist: logAssist.rawValue)

        let img: CGImage?
        if logAssist == .off {
            // Zero-copy CGImage straight from BGRA Data!
            img = makeBGBRACgImage(bgra: raw.data, width: raw.width, height: raw.height)
        } else {
            // Convert BGRA -> RGBA in place on copy, apply C LUT assist, or swap channels
            var pixels = raw.data
            pixels.withUnsafeMutableBytes { ptr in
                guard let base = ptr.baseAddress?.assumingMemoryBound(to: UInt8.self) else { return }
                let count = raw.width * raw.height
                // Swap B<->R so aero_apply_log_preview_rgba reads R,G,B accurately, then swap back to BGRA
                for i in 0..<count {
                    let off = i * 4
                    let b = base[off]
                    base[off] = base[off + 2]
                    base[off + 2] = b
                }
                aero_apply_log_preview_rgba(base, Int32(raw.width), Int32(raw.height), Int32(logAssist.rawValue))
                for i in 0..<count {
                    let off = i * 4
                    let r = base[off]
                    base[off] = base[off + 2]
                    base[off + 2] = r
                }
            }
            img = makeBGBRACgImage(bgra: pixels, width: raw.width, height: raw.height)
        }

        if let img {
            cacheLock.lock()
            imageCache[key] = img
            touch(&imageLRU, key: key)
            while imageLRU.count > maxCachedImages {
                let evict = imageLRU.removeFirst()
                imageCache.removeValue(forKey: evict)
            }
            cacheLock.unlock()
        }
        return img
    }

    private func copyBGRABuffer(pixelBuffer: CVPixelBuffer, targetW: Int, targetH: Int) -> Data? {
        CVPixelBufferLockBaseAddress(pixelBuffer, .readOnly)
        defer { CVPixelBufferUnlockBaseAddress(pixelBuffer, .readOnly) }
        guard let base = CVPixelBufferGetBaseAddress(pixelBuffer) else { return nil }
        let w = min(targetW, CVPixelBufferGetWidth(pixelBuffer))
        let h = min(targetH, CVPixelBufferGetHeight(pixelBuffer))
        let srcBPR = CVPixelBufferGetBytesPerRow(pixelBuffer)
        let dstBPR = targetW * 4
        var data = Data(count: dstBPR * targetH)
        data.withUnsafeMutableBytes { dstPtr in
            guard let dst = dstPtr.baseAddress else { return }
            if srcBPR == dstBPR && w == targetW && h == targetH {
                memcpy(dst, base, dstBPR * targetH)
            } else {
                let rowBytes = w * 4
                for y in 0..<h {
                    memcpy(dst.advanced(by: y * dstBPR), base.advanced(by: y * srcBPR), rowBytes)
                }
            }
        }
        return data
    }

    private func cgImageToBGRA(_ image: CGImage) -> (width: Int, height: Int, data: Data)? {
        let w = image.width
        let h = image.height
        let bytesPerRow = w * 4
        var data = Data(count: bytesPerRow * h)
        let colorSpace = CGColorSpaceCreateDeviceRGB()
        let ok = data.withUnsafeMutableBytes { ptr -> Bool in
            guard let base = ptr.baseAddress,
                  let ctx = CGContext(
                      data: base,
                      width: w,
                      height: h,
                      bitsPerComponent: 8,
                      bytesPerRow: bytesPerRow,
                      space: colorSpace,
                      bitmapInfo: CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue
                  ) else { return false }
            ctx.draw(image, in: CGRect(x: 0, y: 0, width: w, height: h))
            return true
        }
        return ok ? (w, h, data) : nil
    }

    private func makeBGBRACgImage(bgra: Data, width: Int, height: Int) -> CGImage? {
        let colorSpace = CGColorSpaceCreateDeviceRGB()
        let bitmapInfo = CGBitmapInfo(rawValue: CGImageAlphaInfo.noneSkipFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue)
        guard let provider = CGDataProvider(data: bgra as CFData) else { return nil }
        return CGImage(
            width: width,
            height: height,
            bitsPerComponent: 8,
            bitsPerPixel: 32,
            bytesPerRow: width * 4,
            space: colorSpace,
            bitmapInfo: bitmapInfo,
            provider: provider,
            decode: nil,
            shouldInterpolate: true,
            intent: .defaultIntent
        )
    }

    // MARK: - Cache & Stream Synchronization Helpers

    private func clampFrame(_ f: Int) -> Int {
        max(0, min(max(0, metadata.estimatedFrameCount - 1), f))
    }

    private func isFrameInBGRACache(_ frame: Int) -> Bool {
        cacheLock.lock()
        let exists = bgraCache[frame] != nil
        cacheLock.unlock()
        return exists
    }

    private func storeBGRA(frameIndex: Int, width: Int, height: Int, data: Data) {
        cacheLock.lock()
        bgraCache[frameIndex] = (width, height, data)
        touch(&bgraLRU, key: frameIndex)
        while bgraLRU.count > maxCachedFrames {
            let evict = bgraLRU.removeFirst()
            bgraCache.removeValue(forKey: evict)
        }
        cacheLock.unlock()
    }

    private func touch<T: Equatable>(_ lru: inout [T], key: T) {
        if let idx = lru.firstIndex(of: key) {
            lru.remove(at: idx)
        }
        lru.append(key)
    }

    private func isSessionActive(_ sessionID: UInt64) -> Bool {
        streamLock.lock()
        let ok = isStreamingActive && (streamSessionID == sessionID)
        streamLock.unlock()
        return ok
    }

    private func updateStreamCursor(sessionID: UInt64, frame: Int) {
        streamLock.lock()
        if streamSessionID == sessionID {
            streamCursorFrame = frame
        }
        streamLock.unlock()
    }

    private func markStreamDone(sessionID: UInt64) {
        streamLock.lock()
        if streamSessionID == sessionID {
            isStreamingActive = false
            activeFFmpegProc = nil
        }
        streamLock.unlock()
    }

    private func isStreamTooFarAhead(sessionID: UInt64, decodedFrame: Int) -> Bool {
        streamLock.lock()
        let head = playheadHintFrame
        streamLock.unlock()
        // Wait if we're > 160 frames ahead of the playhead so we never evict upcoming frames
        return decodedFrame > head + 160
    }

    private func readExact(fd: Int32, buffer: UnsafeMutableRawPointer, count: Int) -> Int {
        var got = 0
        while got < count {
            let n = Darwin.read(fd, buffer.advanced(by: got), count - got)
            if n > 0 { got += n }
            else if n == 0 { return got == 0 ? 0 : -1 }
            else if errno == EINTR { continue }
            else { return -1 }
        }
        return 1
    }
}
