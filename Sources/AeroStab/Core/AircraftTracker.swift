import Foundation
import CoreGraphics
import CoreVideo
import Vision
import CAeroCore

/// Multi-Cue Aerospace Aircraft Tracker designed specifically for telephoto airshow fighter jets.
///
/// Solves all 4 core airshow failure modes:
/// 1. High-G rolls / silhouette topology changes -> Semantic ANE Instance Mask + Sky-Adaptive Silhouette Centroid.
/// 2. Multi-jet formations -> Connected-component isolation + Kalman gating + negative/exclusion zone rejection.
/// 3. Brief occlusions (0.1-0.3s crossing jet / cloud / flares) -> 6-state Inertial Kalman coasting & auto re-lock.
/// 4. Arbitrary entry frame & AdjustTrack refinement -> Full Bidirectional Multi-Keyframe tracking & smooth fusion.
final class AircraftTracker: @unchecked Sendable {

    struct Progress {
        let currentFrame: Int
        let totalFrames: Int
        let stageText: String
        var fraction: Double {
            guard totalFrames > 0 else { return 0 }
            return min(1.0, max(0.0, Double(currentFrame) / Double(totalFrames)))
        }
    }

    private let cancelLock = NSLock()
    private var _isCancelled = false

    var isCancelled: Bool {
        cancelLock.lock()
        defer { cancelLock.unlock() }
        return _isCancelled
    }

    func cancel() {
        cancelLock.lock()
        _isCancelled = true
        cancelLock.unlock()
    }

    /// Runs clip tracking over `[trimStartFrame, trimEndFrame]` using the selected engine and keyframes
    /// (supports bidirectional + multi-keyframe AdjustTrack).
    func trackClip(
        metadata: VideoMetadata,
        keyframes: [TrackKeyframe],
        exclusionZones: [ExclusionZone],
        engine: TrackingEngineMode,
        trimStartFrame: Int = 0,
        trimEndFrame: Int? = nil,
        trackingMaxWidth: Int = 1280,
        enableANEMask: Bool = true,
        onProgress: @escaping (Progress) -> Void
    ) throws -> [TrackSample] {
        cancelLock.lock()
        _isCancelled = false
        cancelLock.unlock()

        let maxFrame = max(0, metadata.estimatedFrameCount - 1)
        let startF = max(0, min(maxFrame, trimStartFrame))
        let endF = max(startF, min(maxFrame, trimEndFrame ?? maxFrame))
        let isTrimmed = (startF > 0 || endF < maxFrame)
        let trimCount = max(1, endF - startF + 1)

        let activeKFs = keyframes
            .filter { $0.frameIndex >= startF && $0.frameIndex <= endF }
            .sorted { $0.frameIndex < $1.frameIndex }
        guard !activeKFs.isEmpty else {
            if keyframes.isEmpty {
                throw AeroError.trackingFailed("请先在画面中点击或框选目标战斗机。")
            } else {
                throw AeroError.trackingFailed("当前截取区间 [帧 \(startF)–\(endF)] 内没有锁定点，请在该区间内点击战机机身锁定目标。")
            }
        }

        if engine == .sam2Python {
            return try SAM2Bridge.shared.runTracking(
                metadata: metadata,
                keyframes: activeKFs,
                trimStartFrame: startF,
                trimEndFrame: endF,
                onProgress: onProgress
            )
        }

        // Compute optimal tracking dimensions preserving exact aspect ratio
        let scale = min(1.0, Double(trackingMaxWidth) / Double(max(1, metadata.width)))
        let trackW = max(64, (Int(round(Double(metadata.width) * scale)) / 2) * 2)
        let trackH = max(64, (Int(round(Double(metadata.height) * scale)) / 2) * 2)
        let scaleX = Double(trackW) / Double(metadata.width)
        let scaleY = Double(trackH) / Double(metadata.height)

        let needsBidirectional = (activeKFs.count > 1) || (activeKFs[0].frameIndex > startF)

        onProgress(Progress(currentFrame: 0, totalFrames: trimCount, stageText: "准备追踪帧流 (\(trackW)×\(trackH) • \(trimCount) 帧)..."))

        if !needsBidirectional {
            // Fast single-pass forward streaming from `startF` (constant O(1) memory, works even on 10-minute 4K clips!)
            return try trackForwardStreaming(
                metadata: metadata,
                initialKF: activeKFs[0],
                exclusionZones: exclusionZones,
                engine: engine,
                trimStartFrame: startF,
                trimEndFrame: endF,
                isTrimmed: isTrimmed,
                trackW: trackW,
                trackH: trackH,
                scaleX: scaleX,
                scaleY: scaleY,
                enableANEMask: enableANEMask,
                onProgress: onProgress
            )
        } else {
            // Decode trimmed segment at memory-safe resolution for bidirectional multi-keyframe AdjustTrack
            let memSafeMaxW = trimCount > 900 ? min(trackW, 640) : (trimCount > 400 ? min(trackW, 960) : trackW)
            let bScale = min(1.0, Double(memSafeMaxW) / Double(max(1, metadata.width)))
            let bW = max(64, (Int(round(Double(metadata.width) * bScale)) / 2) * 2)
            let bH = max(64, (Int(round(Double(metadata.height) * bScale)) / 2) * 2)
            let bSX = Double(bW) / Double(metadata.width)
            let bSY = Double(bH) / Double(metadata.height)

            let frames = try decodeTrimmedFramesRGBA(
                metadata: metadata,
                trimStartFrame: startF,
                trimEndFrame: endF,
                isTrimmed: isTrimmed,
                width: bW,
                height: bH,
                onProgress: { cur, tot in
                    onProgress(Progress(currentFrame: cur / 2, totalFrames: tot, stageText: "解码多关键帧双向缓冲 (\(cur)/\(tot))..."))
                }
            )
            guard !frames.isEmpty else {
                throw AeroError.trackingFailed("无法解码视频帧。")
            }

            return try trackBidirectionalMultiKeyframe(
                frames: frames,
                trimStartFrame: startF,
                width: bW,
                height: bH,
                scaleX: bSX,
                scaleY: bSY,
                keyframes: activeKFs,
                exclusionZones: exclusionZones,
                engine: engine,
                enableANEMask: enableANEMask,
                onProgress: onProgress
            )
        }
    }

    // MARK: - Single-Pass Streaming Forward Tracker (Zero-RAM-Limit)

    private func trackForwardStreaming(
        metadata: VideoMetadata,
        initialKF: TrackKeyframe,
        exclusionZones: [ExclusionZone],
        engine: TrackingEngineMode,
        trimStartFrame: Int,
        trimEndFrame: Int,
        isTrimmed: Bool,
        trackW: Int,
        trackH: Int,
        scaleX: Double,
        scaleY: Double,
        enableANEMask: Bool,
        onProgress: @escaping (Progress) -> Void
    ) throws -> [TrackSample] {
        guard let ffmpegPath = FFmpegLocator.shared.locateFFmpeg() else {
            throw AeroError.ffmpegNotFound
        }

        let vfFilter: String
        if isTrimmed {
            vfFilter = "trim=start_frame=\(trimStartFrame):end_frame=\(trimEndFrame + 1),setpts=PTS-STARTPTS,scale=\(trackW):\(trackH):flags=area"
        } else {
            vfFilter = "scale=\(trackW):\(trackH):flags=area"
        }

        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: ffmpegPath)
        proc.arguments = [
            "-nostdin",
            "-v", "error",
            "-i", metadata.url.path,
            "-map", "0:v:0",
            "-fps_mode", "passthrough",
            "-vf", vfFilter,
            "-pix_fmt", "rgba",
            "-f", "rawvideo",
            "pipe:1"
        ]
        let outPipe = Pipe()
        proc.standardInput = FileHandle.nullDevice
        proc.standardOutput = outPipe
        proc.standardError = FileHandle.nullDevice
        try proc.run()

        let frameBytes = trackW * trackH * 4
        var buffer = Data(count: frameBytes)
        let fd = outPipe.fileHandleForReading.fileDescriptor

        var state = SinglePassTrackerState(
            trackW: trackW,
            trackH: trackH,
            scaleX: scaleX,
            scaleY: scaleY,
            engine: engine,
            enableANEMask: enableANEMask
        )

        let expectedCount = max(1, trimEndFrame - trimStartFrame + 1)
        var results: [TrackSample] = []
        results.reserveCapacity(expectedCount)

        var localIndex = 0

        while true {
            if isCancelled {
                proc.terminate()
                throw AeroError.cancelled
            }
            let readOK = buffer.withUnsafeMutableBytes { ptr -> Int in
                guard let base = ptr.baseAddress else { return -1 }
                return readExact(fd: fd, buffer: base, count: frameBytes)
            }
            if readOK == 0 { break }
            if readOK < 0 { break }

            let srcFrameIdx = trimStartFrame + localIndex
            let sample: TrackSample
            if localIndex == 0 {
                sample = state.initialize(frameRGBA: buffer, frameIndex: srcFrameIdx, keyframe: initialKF)
            } else {
                sample = state.step(
                    frameRGBA: buffer,
                    frameIndex: srcFrameIdx,
                    exclusionZones: exclusionZones,
                    negativePoints: initialKF.negativePoints
                )
            }
            results.append(sample)
            localIndex += 1

            if localIndex % 5 == 0 || localIndex == expectedCount {
                onProgress(Progress(
                    currentFrame: localIndex,
                    totalFrames: max(expectedCount, localIndex),
                    stageText: "正在追踪目标 (\(engine.rawValue)) — 帧 \(localIndex)/\(max(expectedCount, localIndex))"
                ))
            }
        }

        proc.waitUntilExit()
        if results.isEmpty {
            throw AeroError.trackingFailed("视频解码返回 0 帧。")
        }
        Self.bridgeCoastedGaps(&results)
        return results
    }

    // MARK: - Bidirectional Multi-Keyframe AdjustTrack Engine

    private func trackBidirectionalMultiKeyframe(
        frames: [Data],
        trimStartFrame: Int,
        width: Int,
        height: Int,
        scaleX: Double,
        scaleY: Double,
        keyframes: [TrackKeyframe],
        exclusionZones: [ExclusionZone],
        engine: TrackingEngineMode,
        enableANEMask: Bool,
        onProgress: @escaping (Progress) -> Void
    ) throws -> [TrackSample] {
        let n = frames.count
        // Map source keyframe indices into local [0 ..< n]
        let clampedKFs: [TrackKeyframe] = keyframes.map { kf in
            let localIdx = max(0, min(n - 1, kf.frameIndex - trimStartFrame))
            return TrackKeyframe(
                id: kf.id,
                frameIndex: localIdx,
                centerX: kf.centerX,
                centerY: kf.centerY,
                boxWidth: kf.boxWidth,
                boxHeight: kf.boxHeight,
                negativePoints: kf.negativePoints,
                isCorrection: kf.isCorrection
            )
        }
        // Deduplicate by local frame index (keep latest correction)
        var kfByFrame: [Int: TrackKeyframe] = [:]
        for kf in clampedKFs { kfByFrame[kf.frameIndex] = kf }
        let uniqueKFs = kfByFrame.values.sorted { $0.frameIndex < $1.frameIndex }

        var output = Array<TrackSample?>(repeating: nil, count: n)
        var processed = 0
        let reportProgress: (String) -> Void = { label in
            processed += 1
            if processed % 6 == 0 || processed >= n {
                let cur = n / 2 + min(n / 2, processed / 2)
                onProgress(Progress(currentFrame: cur, totalFrames: n, stageText: label))
            }
        }

        // 1. Segment before first keyframe: track backward
        let firstKF = uniqueKFs[0]
        if firstKF.frameIndex > 0 {
            var backState = SinglePassTrackerState(
                trackW: width, trackH: height, scaleX: scaleX, scaleY: scaleY,
                engine: engine, enableANEMask: enableANEMask
            )
            output[firstKF.frameIndex] = backState.initialize(
                frameRGBA: frames[firstKF.frameIndex], frameIndex: trimStartFrame + firstKF.frameIndex, keyframe: firstKF
            )
            for f in stride(from: firstKF.frameIndex - 1, through: 0, by: -1) {
                if isCancelled { throw AeroError.cancelled }
                let srcF = trimStartFrame + f
                output[f] = backState.step(
                    frameRGBA: frames[f], frameIndex: srcF,
                    exclusionZones: exclusionZones, negativePoints: firstKF.negativePoints
                )
                reportProgress("反向追踪至入点 (帧 \(srcF))...")
            }
        }

        // 2. Segments between consecutive keyframes: bidirectional forward + backward fusion!
        for segIdx in 0..<(uniqueKFs.count - 1) {
            let kfA = uniqueKFs[segIdx]
            let kfB = uniqueKFs[segIdx + 1]
            let segLen = kfB.frameIndex - kfA.frameIndex
            guard segLen > 0 else { continue }

            var fwdSamples: [TrackSample] = []
            fwdSamples.reserveCapacity(segLen + 1)
            var fwdState = SinglePassTrackerState(
                trackW: width, trackH: height, scaleX: scaleX, scaleY: scaleY,
                engine: engine, enableANEMask: enableANEMask
            )
            fwdSamples.append(fwdState.initialize(frameRGBA: frames[kfA.frameIndex], frameIndex: trimStartFrame + kfA.frameIndex, keyframe: kfA))
            for f in (kfA.frameIndex + 1)...kfB.frameIndex {
                if isCancelled { throw AeroError.cancelled }
                let srcF = trimStartFrame + f
                fwdSamples.append(fwdState.step(
                    frameRGBA: frames[f], frameIndex: srcF,
                    exclusionZones: exclusionZones, negativePoints: kfA.negativePoints
                ))
                reportProgress("双向 AdjustTrack 前向融合 (帧 \(srcF))...")
            }

            var bwdSamples = Array<TrackSample?>(repeating: nil, count: segLen + 1)
            var bwdState = SinglePassTrackerState(
                trackW: width, trackH: height, scaleX: scaleX, scaleY: scaleY,
                engine: engine, enableANEMask: enableANEMask
            )
            bwdSamples[segLen] = bwdState.initialize(frameRGBA: frames[kfB.frameIndex], frameIndex: trimStartFrame + kfB.frameIndex, keyframe: kfB)
            for f in stride(from: kfB.frameIndex - 1, through: kfA.frameIndex, by: -1) {
                if isCancelled { throw AeroError.cancelled }
                let srcF = trimStartFrame + f
                bwdSamples[f - kfA.frameIndex] = bwdState.step(
                    frameRGBA: frames[f], frameIndex: srcF,
                    exclusionZones: exclusionZones, negativePoints: kfB.negativePoints
                )
                reportProgress("双向 AdjustTrack 反向融合 (帧 \(srcF))...")
            }

            // Smooth confidence-weighted C² raised-cosine fusion between forward & backward passes
            for offset in 0...segLen {
                let localF = kfA.frameIndex + offset
                let srcF = trimStartFrame + localF
                if offset == 0 {
                    output[localF] = fwdSamples[0]
                } else if offset == segLen {
                    output[localF] = bwdSamples[segLen]
                } else {
                    let sF = fwdSamples[offset]
                    let sB = bwdSamples[offset] ?? sF
                    let u = Double(offset) / Double(segLen)
                    let cosineB = 0.5 - 0.5 * cos(Double.pi * u)
                    let cosineA = 1.0 - cosineB

                    let wF = cosineA * max(0.05, sF.confidence) * (sF.isCoasting ? 0.35 : 1.0)
                    let wB = cosineB * max(0.05, sB.confidence) * (sB.isCoasting ? 0.35 : 1.0)
                    let wSum = max(1e-6, wF + wB)

                    output[localF] = TrackSample(
                        frameIndex: srcF,
                        rawX: (sF.rawX * wF + sB.rawX * wB) / wSum,
                        rawY: (sF.rawY * wF + sB.rawY * wB) / wSum,
                        boxWidth: (sF.boxWidth * wF + sB.boxWidth * wB) / wSum,
                        boxHeight: (sF.boxHeight * wF + sB.boxHeight * wB) / wSum,
                        confidence: max(sF.confidence, sB.confidence),
                        isCoasting: sF.isCoasting && sB.isCoasting,
                        isKeyframe: false,
                        methodTag: "BiDir"
                    )
                }
            }
        }

        // 3. Segment after last keyframe: track forward to trim end
        let lastKF = uniqueKFs[uniqueKFs.count - 1]
        var tailState = SinglePassTrackerState(
            trackW: width, trackH: height, scaleX: scaleX, scaleY: scaleY,
            engine: engine, enableANEMask: enableANEMask
        )
        let initTail = tailState.initialize(frameRGBA: frames[lastKF.frameIndex], frameIndex: trimStartFrame + lastKF.frameIndex, keyframe: lastKF)
        if output[lastKF.frameIndex] == nil {
            output[lastKF.frameIndex] = initTail
        }
        if lastKF.frameIndex < n - 1 {
            for f in (lastKF.frameIndex + 1)..<n {
                if isCancelled { throw AeroError.cancelled }
                let srcF = trimStartFrame + f
                output[f] = tailState.step(
                    frameRGBA: frames[f], frameIndex: srcF,
                    exclusionZones: exclusionZones, negativePoints: lastKF.negativePoints
                )
                reportProgress("追踪中 (帧 \(srcF))...")
            }
        }

        var finalResults = output.enumerated().map { idx, s in
            s ?? TrackSample(
                frameIndex: trimStartFrame + idx,
                rawX: firstKF.centerX,
                rawY: firstKF.centerY,
                boxWidth: firstKF.boxWidth,
                boxHeight: firstKF.boxHeight,
                confidence: 0,
                isCoasting: true,
                isKeyframe: false,
                methodTag: "Fallback"
            )
        }
        Self.bridgeCoastedGaps(&finalResults)
        return finalResults
    }

    /// Smoothly bridges brief inertial-coasting occlusion gaps (1..45 frames) using cubic Hermite
    /// interpolation anchored to the clean lock-on frames immediately before and after the occlusion.
    private static func bridgeCoastedGaps(_ samples: inout [TrackSample]) {
        let n = samples.count
        guard n >= 4 else { return }
        var i = 0
        while i < n {
            if !samples[i].isCoasting {
                i += 1
                continue
            }
            let gapStart = i
            while i < n && samples[i].isCoasting { i += 1 }
            let gapEnd = i - 1
            let gapLen = gapEnd - gapStart + 1
            guard gapStart > 0 && gapEnd < n - 1 && gapLen <= 45 else { continue }

            let pre = samples[gapStart - 1]
            let post = samples[gapEnd + 1]
            let span = Double(gapLen + 1)

            // Estimate clean entry/exit tangents over up to 3 clean frames (avoids single-frame shake velocity spikes)
            let prePrevIdx = max(0, gapStart - 4)
            let postNextIdx = min(n - 1, gapEnd + 4)
            let dtPre = Double(max(1, (gapStart - 1) - prePrevIdx))
            let dtPost = Double(max(1, postNextIdx - (gapEnd + 1)))
            let vx0 = ((pre.rawX - samples[prePrevIdx].rawX) / dtPre) * span
            let vy0 = ((pre.rawY - samples[prePrevIdx].rawY) / dtPre) * span
            let vx1 = ((samples[postNextIdx].rawX - post.rawX) / dtPost) * span
            let vy1 = ((samples[postNextIdx].rawY - post.rawY) / dtPost) * span

            for k in gapStart...gapEnd {
                let u = Double(k - (gapStart - 1)) / span
                let u2 = u * u
                let u3 = u2 * u
                let h00 = 2*u3 - 3*u2 + 1
                let h10 = u3 - 2*u2 + u
                let h01 = -2*u3 + 3*u2
                let h11 = u3 - u2
                samples[k].rawX = h00 * pre.rawX + h10 * vx0 + h01 * post.rawX + h11 * vx1
                samples[k].rawY = h00 * pre.rawY + h10 * vy0 + h01 * post.rawY + h11 * vy1
            }
        }
    }

    // MARK: - Core Per-Frame Zero-Twitch Sub-Pixel Pyramid IRLS Lucas-Kanade Tracker

    private struct SinglePassTrackerState {
        let trackW: Int
        let trackH: Int
        let scaleX: Double
        let scaleY: Double
        let engine: TrackingEngineMode
        var enableANEMask: Bool

        // Exact sub-pixel differential LK state (zero rounding jitter!)
        var prevGray: [Float] = []
        var cleanPrevX: Double = 0
        var cleanPrevY: Double = 0
        var lastMeasX: Double = 0
        var lastMeasY: Double = 0
        var smoothPosX: Double = 0
        var smoothPosY: Double = 0
        var flightVx: Double = 0
        var flightVy: Double = 0

        // Exact sub-pixel keyframe reference patch (gentle zero-drift anchor)
        var patchW: Int = 40
        var patchH: Int = 40
        var refPatch: [Float] = []

        // Low-frequency silhouette envelope (for roll centering & crossing wingman merge detection)
        var anchorOffsetX: Double = 0
        var anchorOffsetY: Double = 0
        var boxW: Double = 60
        var boxH: Double = 60
        var maxCleanBoxW: Double = 60
        var maxCleanBoxH: Double = 60
        var prevSilhouetteArea: Double = 0
        var maxCleanArea: Double = 0
        var coastStreak: Int = 0
        var mergeCooldown: Int = 0
        var stepCount: Int = 0

        mutating func initialize(frameRGBA: Data, frameIndex: Int, keyframe: TrackKeyframe) -> TrackSample {
            let cx = keyframe.centerX * scaleX
            let cy = keyframe.centerY * scaleY
            boxW = max(24.0, keyframe.boxWidth * scaleX)
            boxH = max(24.0, keyframe.boxHeight * scaleY)
            maxCleanBoxW = boxW
            maxCleanBoxH = boxH

            // Build exact float luma image for frame 0
            let total = trackW * trackH
            prevGray = [Float](repeating: 0, count: total)
            frameRGBA.withUnsafeBytes { ptr in
                guard let base = ptr.baseAddress?.assumingMemoryBound(to: UInt8.self) else { return }
                prevGray.withUnsafeMutableBufferPointer { outBuf in
                    aero_rgba_to_track_luma(base, outBuf.baseAddress, Int32(trackW), Int32(trackH))
                }
            }

            var initX = cx
            var initY = cy
            anchorOffsetX = 0
            anchorOffsetY = 0
            prevSilhouetteArea = 0
            maxCleanArea = 0
            coastStreak = 0
            mergeCooldown = 0
            stepCount = 0
            flightVx = 0
            flightVy = 0

            // Optional sky silhouette calibration on frame 0 (for AeroMask roll centering & merge detection)
            if engine == .aeroMaskHybrid {
                let roi = computeROI(cx: cx, cy: cy)
                let roiBytes = extractROIRGBA(frameRGBA: frameRGBA, roi: roi)
                let sil = roiBytes.withUnsafeBytes { ptr -> AeroSilhouetteResult in
                    guard let base = ptr.baseAddress?.assumingMemoryBound(to: UInt8.self) else {
                        return AeroSilhouetteResult()
                    }
                    return aero_sky_silhouette_track(
                        base, Int32(roi.w), Int32(roi.h),
                        cx - Double(roi.x), cy - Double(roi.y),
                        0, nil, nil
                    )
                }
                if sil.found && sil.confidence > 0.35 && sil.meanContrast >= 2.4 {
                    prevSilhouetteArea = Double(sil.pixelCount)
                    maxCleanArea = Double(sil.pixelCount)
                    let silW0 = max(24.0, sil.bboxMaxX - sil.bboxMinX + 6.0)
                    let silH0 = max(24.0, sil.bboxMaxY - sil.bboxMinY + 6.0)
                    maxCleanBoxW = max(boxW, silW0)
                    maxCleanBoxH = max(boxH, silH0)
                    let silAbsX = Double(roi.x) + sil.centroidX
                    let silAbsY = Double(roi.y) + sil.centroidY
                    if keyframe.boxWidth <= 70 && hypot(silAbsX - cx, silAbsY - cy) < max(boxW, boxH) * 0.40 {
                        initX = silAbsX
                        initY = silAbsY
                        boxW = silW0
                        boxH = silH0
                    } else if hypot(silAbsX - cx, silAbsY - cy) < max(boxW, boxH) * 0.45 {
                        anchorOffsetX = cx - silAbsX
                        anchorOffsetY = cy - silAbsY
                    }
                }
            }

            cleanPrevX = initX
            cleanPrevY = initY
            lastMeasX = initX
            lastMeasY = initY
            smoothPosX = initX
            smoothPosY = initY

            // Choose rigid core patch size (28..84px) & extract exact sub-pixel keyframe reference patch
            patchW = max(28, min(84, (Int(round(boxW * 0.82)) / 2) * 2))
            patchH = max(28, min(84, (Int(round(boxH * 0.82)) / 2) * 2))
            refPatch = [Float](repeating: 0, count: patchW * patchH)
            prevGray.withUnsafeBufferPointer { gBuf in
                refPatch.withUnsafeMutableBufferPointer { pBuf in
                    aero_extract_subpixel_patch(
                        gBuf.baseAddress, Int32(trackW), Int32(trackH),
                        initX, initY, Int32(patchW), Int32(patchH), pBuf.baseAddress
                    )
                }
            }

            return TrackSample(
                frameIndex: frameIndex,
                rawX: initX / scaleX,
                rawY: initY / scaleY,
                boxWidth: boxW / scaleX,
                boxHeight: boxH / scaleY,
                confidence: 1.0,
                isCoasting: false,
                isKeyframe: true,
                methodTag: "Keyframe"
            )
        }

        mutating func step(
            frameRGBA: Data,
            frameIndex: Int,
            exclusionZones: [ExclusionZone],
            negativePoints: [CGPoint]
        ) -> TrackSample {
            stepCount += 1

            // 1. Convert current frame to linear tracking luma
            var currGray = [Float](repeating: 0, count: trackW * trackH)
            frameRGBA.withUnsafeBytes { ptr in
                guard let base = ptr.baseAddress?.assumingMemoryBound(to: UInt8.self) else { return }
                currGray.withUnsafeMutableBufferPointer { outBuf in
                    aero_rgba_to_track_luma(base, outBuf.baseAddress, Int32(trackW), Int32(trackH))
                }
            }

            // 2. Predict initial search center using shake-immune smooth flight velocity
            let predX: Double
            let predY: Double
            if coastStreak > 0 {
                let decay = pow(0.95, Double(coastStreak))
                predX = max(4.0, min(Double(trackW - 5), lastMeasX + flightVx * decay))
                predY = max(4.0, min(Double(trackH - 5), lastMeasY + flightVy * decay))
            } else {
                predX = max(4.0, min(Double(trackW - 5), lastMeasX + flightVx))
                predY = max(4.0, min(Double(trackH - 5), lastMeasY + flightVy))
            }

            // Optional full-frame exclusion mask (only allocated when user placed exclusion zones/negative points)
            let exclFull = buildFullExclusionMask(frameIndex: frameIndex, exclusionZones: exclusionZones, negativePoints: negativePoints)

            // 3. Primary Continuous Sub-Pixel Tracker:
            //    3-Level Pyramid Weighted-ZNCC + Robust IRLS Huber Gauss-Newton + Forward-Backward Check
            let searchRad = Int32(max(52.0, min(110.0, max(maxCleanBoxW, maxCleanBoxH) * (coastStreak > 0 ? 1.25 : 0.95))))
            let lk: AeroLKTrackResult = prevGray.withUnsafeBufferPointer { prevBuf in
                currGray.withUnsafeBufferPointer { currBuf in
                    if let ex = exclFull {
                        return ex.withUnsafeBufferPointer { exBuf in
                            aero_pyramid_lk_track(
                                prevBuf.baseAddress, currBuf.baseAddress,
                                Int32(trackW), Int32(trackH),
                                cleanPrevX, cleanPrevY,
                                predX, predY,
                                Int32(patchW), Int32(patchH),
                                searchRad,
                                exBuf.baseAddress
                            )
                        }
                    } else {
                        return aero_pyramid_lk_track(
                            prevBuf.baseAddress, currBuf.baseAddress,
                            Int32(trackW), Int32(trackH),
                            cleanPrevX, cleanPrevY,
                            predX, predY,
                            Int32(patchW), Int32(patchH),
                            searchRad,
                            nil
                        )
                    }
                }
            }

            // 4. Optional Silhouette Inspection (AeroMask mode only: gentle roll centering + crossing-jet merge guard)
            var sil = AeroSilhouetteResult()
            var roi = (x: 0, y: 0, w: 0, h: 0)
            var isMergeOrSplit = false
            let silProbeX = (lk.valid && coastStreak == 0) ? lk.newX : predX
            let silProbeY = (lk.valid && coastStreak == 0) ? lk.newY : predY

            if engine == .aeroMaskHybrid {
                roi = computeROI(cx: silProbeX, cy: silProbeY)
                let roiRGBA = extractROIRGBA(frameRGBA: frameRGBA, roi: roi)
                let exclROI = buildROIExclusionMask(roi: roi, frameIndex: frameIndex, exclusionZones: exclusionZones, negativePoints: negativePoints)
                let refArea = max(prevSilhouetteArea, maxCleanArea)
                sil = roiRGBA.withUnsafeBytes { ptr -> AeroSilhouetteResult in
                    guard let base = ptr.baseAddress?.assumingMemoryBound(to: UInt8.self) else {
                        return AeroSilhouetteResult()
                    }
                    if let ex = exclROI {
                        return ex.withUnsafeBytes { exPtr in
                            aero_sky_silhouette_track(
                                base, Int32(roi.w), Int32(roi.h),
                                silProbeX - Double(roi.x), silProbeY - Double(roi.y),
                                refArea,
                                exPtr.baseAddress?.assumingMemoryBound(to: UInt8.self),
                                nil
                            )
                        }
                    } else {
                        return aero_sky_silhouette_track(
                            base, Int32(roi.w), Int32(roi.h),
                            silProbeX - Double(roi.x), silProbeY - Double(roi.y),
                            refArea,
                            nil, nil
                        )
                    }
                }

                // Conservative merge detector: ONLY triggers when a solid aircraft silhouette jumps strongly
                // in BOTH area & envelope (avoids false triggers on wispy clouds/vapor while catching wingman crossings!)
                let silBBoxW = sil.bboxMaxX - sil.bboxMinX + 6.0
                let silBBoxH = sil.bboxMaxY - sil.bboxMinY + 6.0
                let areaRatio = (refArea > 40.0) ? (Double(sil.pixelCount) / refArea) : 1.0
                let isMergeNow = sil.found
                    && refArea > 40.0
                    && sil.meanContrast >= 2.5
                    && (
                        areaRatio > 1.46
                        || (areaRatio > 1.30 && (silBBoxW > max(maxCleanBoxW * 1.30, maxCleanBoxW + 20.0) || silBBoxH > max(maxCleanBoxH * 1.30, maxCleanBoxH + 20.0)))
                    )
                if isMergeNow {
                    mergeCooldown = 4
                } else if mergeCooldown > 0 {
                    mergeCooldown -= 1
                }
                isMergeOrSplit = isMergeNow || (mergeCooldown > 0)
            }

            // 5. Continuous Zero-Twitch Arbitration
            var measX = predX
            var measY = predY
            var measConf = 0.0
            var methodTag = "Coast"
            var isCoasting = false

            let maxAllowedJump = max(56.0, max(maxCleanBoxW, maxCleanBoxH) * (coastStreak > 0 ? 1.15 : 0.92))
            let lkDistance = hypot(lk.newX - predX, lk.newY - predY)
            let lkReliable = !isMergeOrSplit
                && lk.valid
                && lk.znccScore >= 0.48
                && lk.fbError <= 3.2
                && lkDistance <= maxAllowedJump

            if lkReliable {
                measX = lk.newX
                measY = lk.newY
                let fbFactor = max(0.5, 1.0 - lk.fbError / 6.0)
                measConf = min(1.0, max(0.35, lk.znccScore * fbFactor))
                methodTag = (engine == .rigidCore) ? "LK-Core" : "LK"

                // Anchor 1: Ultra-gentle sub-pixel spring toward Keyframe Reference Patch (eliminates long-clip drift with ZERO twitch!)
                let refMatch: AeroLKTrackResult = refPatch.withUnsafeBufferPointer { rBuf in
                    currGray.withUnsafeBufferPointer { cBuf in
                        aero_match_ref_patch(
                            rBuf.baseAddress, Int32(patchW), Int32(patchH),
                            cBuf.baseAddress, Int32(trackW), Int32(trackH),
                            measX, measY, 10
                        )
                    }
                }
                if refMatch.valid && refMatch.znccScore >= 0.78 && hypot(refMatch.newX - measX, refMatch.newY - measY) <= 10.0 {
                    let dxRef = max(-0.65, min(0.65, 0.20 * (refMatch.newX - measX)))
                    let dyRef = max(-0.65, min(0.65, 0.20 * (refMatch.newY - measY)))
                    measX += dxRef
                    measY += dyRef
                    methodTag = "LK+Ref"
                } else if engine == .aeroMaskHybrid && sil.found && sil.confidence >= 0.55 && !isMergeOrSplit {
                    // Anchor 2: Jet has rolled away from initial keyframe angle -> apply ultra-gentle low-freq
                    // silhouette centering (clamped <= 0.45px/frame so silhouette flicker can NEVER cause twitch!)
                    let silX = Double(roi.x) + sil.centroidX + anchorOffsetX
                    let silY = Double(roi.y) + sil.centroidY + anchorOffsetY
                    if hypot(silX - measX, silY - measY) <= max(24.0, max(maxCleanBoxW, maxCleanBoxH) * 0.45) {
                        measX += max(-0.45, min(0.45, 0.08 * (silX - measX)))
                        measY += max(-0.45, min(0.45, 0.08 * (silY - measY)))
                        methodTag = "LK+Roll"
                    }
                    // Slowly adapt reference patch at exact sub-pixel coordinates once new roll angle is steady
                    if lk.znccScore >= 0.88 && lk.fbError <= 0.35 && refMatch.znccScore < 0.65 {
                        blendRefPatchSubpixel(currGray: currGray, cx: measX, cy: measY, alpha: 0.07)
                    }
                }

                if engine == .aeroMaskHybrid && sil.found && sil.confidence >= 0.50 && !isMergeOrSplit {
                    updateAdaptiveBox(w: sil.bboxMaxX - sil.bboxMinX + 6.0, h: sil.bboxMaxY - sil.bboxMinY + 6.0, area: Double(sil.pixelCount))
                }
            } else if !isMergeOrSplit && coastStreak > 0 {
                // Emerging from an occlusion: attempt clean re-acquisition via Keyframe RefPatch or clean single-jet Silhouette
                let refReacq: AeroLKTrackResult = refPatch.withUnsafeBufferPointer { rBuf in
                    currGray.withUnsafeBufferPointer { cBuf in
                        aero_match_ref_patch(
                            rBuf.baseAddress, Int32(patchW), Int32(patchH),
                            cBuf.baseAddress, Int32(trackW), Int32(trackH),
                            predX, predY, 56
                        )
                    }
                }
                if refReacq.valid && refReacq.znccScore >= 0.72 && hypot(refReacq.newX - predX, refReacq.newY - predY) <= 58.0 {
                    measX = refReacq.newX
                    measY = refReacq.newY
                    measConf = refReacq.znccScore
                    methodTag = "ReLock"
                } else if engine == .aeroMaskHybrid && sil.found && sil.confidence >= 0.52 {
                    let silX = Double(roi.x) + sil.centroidX + anchorOffsetX
                    let silY = Double(roi.y) + sil.centroidY + anchorOffsetY
                    if hypot(silX - predX, silY - predY) <= 58.0 {
                        measX = silX
                        measY = silY
                        measConf = sil.confidence
                        methodTag = "SilReLock"
                    } else {
                        isCoasting = true
                    }
                } else {
                    isCoasting = true
                }
            } else {
                isCoasting = true
            }

            // 6. State Update (Freeze `prevGray` during coasting so re-lock matches the clean pre-occlusion jet!)
            let outX: Double
            let outY: Double
            if !isCoasting {
                coastStreak = 0
                let prevSmX = smoothPosX
                let prevSmY = smoothPosY
                smoothPosX = smoothPosX * 0.80 + measX * 0.20
                smoothPosY = smoothPosY * 0.80 + measY * 0.20
                flightVx = max(-35.0, min(35.0, flightVx * 0.78 + (smoothPosX - prevSmX) * 0.22))
                flightVy = max(-35.0, min(35.0, flightVy * 0.78 + (smoothPosY - prevSmY) * 0.22))

                lastMeasX = measX
                lastMeasY = measY
                cleanPrevX = measX
                cleanPrevY = measY
                prevGray = currGray

                outX = max(0.0, min(Double(trackW - 1), measX))
                outY = max(0.0, min(Double(trackH - 1), measY))
            } else {
                coastStreak += 1
                measConf = max(0.05, 0.35 * pow(0.92, Double(coastStreak)))
                methodTag = "Coast"
                if coastStreak == 1 {
                    lastMeasX = smoothPosX + flightVx
                    lastMeasY = smoothPosY + flightVy
                } else {
                    lastMeasX = predX
                    lastMeasY = predY
                }
                outX = max(0.0, min(Double(trackW - 1), lastMeasX))
                outY = max(0.0, min(Double(trackH - 1), lastMeasY))
            }

            return TrackSample(
                frameIndex: frameIndex,
                rawX: outX / scaleX,
                rawY: outY / scaleY,
                boxWidth: boxW / scaleX,
                boxHeight: boxH / scaleY,
                confidence: measConf,
                isCoasting: isCoasting,
                isKeyframe: false,
                methodTag: methodTag
            )
        }

        // MARK: - Sub-Pixel Patch, ROI & Exclusion Helpers

        private mutating func blendRefPatchSubpixel(currGray: [Float], cx: Double, cy: Double, alpha: Float) {
            var sample = [Float](repeating: 0, count: patchW * patchH)
            currGray.withUnsafeBufferPointer { gBuf in
                sample.withUnsafeMutableBufferPointer { sBuf in
                    aero_extract_subpixel_patch(
                        gBuf.baseAddress, Int32(trackW), Int32(trackH),
                        cx, cy, Int32(patchW), Int32(patchH), sBuf.baseAddress
                    )
                }
            }
            let keep = 1.0 - alpha
            for i in 0..<refPatch.count {
                refPatch[i] = refPatch[i] * keep + sample[i] * alpha
            }
        }

        private mutating func updateAdaptiveBox(w: Double, h: Double, area: Double) {
            let clampedW = max(24.0, min(Double(trackW) * 0.45, w))
            let clampedH = max(24.0, min(Double(trackH) * 0.45, h))
            boxW = boxW * 0.90 + clampedW * 0.10
            boxH = boxH * 0.90 + clampedH * 0.10
            if clampedW <= maxCleanBoxW * 1.25 { maxCleanBoxW = max(maxCleanBoxW, clampedW) }
            if clampedH <= maxCleanBoxH * 1.25 { maxCleanBoxH = max(maxCleanBoxH, clampedH) }
            if area > 16.0 {
                prevSilhouetteArea = prevSilhouetteArea > 0 ? (prevSilhouetteArea * 0.85 + area * 0.15) : area
                if maxCleanArea <= 0 || area <= maxCleanArea * 1.25 {
                    maxCleanArea = max(maxCleanArea, area)
                }
            }
        }

        private func computeROI(cx: Double, cy: Double) -> (x: Int, y: Int, w: Int, h: Int) {
            let side = Int(max(160.0, min(460.0, max(maxCleanBoxW, maxCleanBoxH) * (coastStreak > 0 ? 4.0 : 3.0))))
            let half = side / 2
            var x0 = Int(round(cx)) - half
            var y0 = Int(round(cy)) - half
            x0 = max(0, min(max(0, trackW - side), x0))
            y0 = max(0, min(max(0, trackH - side), y0))
            let w = min(side, trackW - x0)
            let h = min(side, trackH - y0)
            return (x0, y0, w, h)
        }

        private func extractROIRGBA(frameRGBA: Data, roi: (x: Int, y: Int, w: Int, h: Int)) -> Data {
            var out = Data(count: roi.w * roi.h * 4)
            frameRGBA.withUnsafeBytes { srcPtr in
                out.withUnsafeMutableBytes { dstPtr in
                    guard let s = srcPtr.baseAddress?.assumingMemoryBound(to: UInt8.self),
                          let d = dstPtr.baseAddress?.assumingMemoryBound(to: UInt8.self) else { return }
                    let rowBytes = roi.w * 4
                    for y in 0..<roi.h {
                        let srcRow = s + ((roi.y + y) * trackW + roi.x) * 4
                        let dstRow = d + y * rowBytes
                        memcpy(dstRow, srcRow, rowBytes)
                    }
                }
            }
            return out
        }

        private func buildFullExclusionMask(
            frameIndex: Int,
            exclusionZones: [ExclusionZone],
            negativePoints: [CGPoint]
        ) -> [UInt8]? {
            let activeZones = exclusionZones.filter { frameIndex >= $0.startFrame && frameIndex <= $0.endFrame }
            guard !activeZones.isEmpty || !negativePoints.isEmpty else { return nil }
            var mask = [UInt8](repeating: 0, count: trackW * trackH)
            for zone in activeZones {
                let x0 = max(0, Int(floor(zone.rect.minX * scaleX)))
                let y0 = max(0, Int(floor(zone.rect.minY * scaleY)))
                let x1 = min(trackW - 1, Int(ceil(zone.rect.maxX * scaleX)))
                let y1 = min(trackH - 1, Int(ceil(zone.rect.maxY * scaleY)))
                if x0 <= x1 && y0 <= y1 {
                    for y in y0...y1 {
                        for x in x0...x1 { mask[y * trackW + x] = 255 }
                    }
                }
            }
            for pt in negativePoints {
                let nx = Int(round(pt.x * scaleX))
                let ny = Int(round(pt.y * scaleY))
                let rad = 16
                let x0 = max(0, nx - rad), x1 = min(trackW - 1, nx + rad)
                let y0 = max(0, ny - rad), y1 = min(trackH - 1, ny + rad)
                if x0 <= x1 && y0 <= y1 {
                    for y in y0...y1 {
                        for x in x0...x1 {
                            if (x - nx)*(x - nx) + (y - ny)*(y - ny) <= rad * rad {
                                mask[y * trackW + x] = 255
                            }
                        }
                    }
                }
            }
            return mask
        }

        private func buildROIExclusionMask(
            roi: (x: Int, y: Int, w: Int, h: Int),
            frameIndex: Int,
            exclusionZones: [ExclusionZone],
            negativePoints: [CGPoint]
        ) -> Data? {
            let activeZones = exclusionZones.filter { frameIndex >= $0.startFrame && frameIndex <= $0.endFrame }
            guard !activeZones.isEmpty || !negativePoints.isEmpty else { return nil }

            var mask = Data(count: roi.w * roi.h)
            mask.withUnsafeMutableBytes { ptr in
                guard let base = ptr.baseAddress?.assumingMemoryBound(to: UInt8.self) else { return }
                for zone in activeZones {
                    let zx0 = Int(floor(zone.rect.minX * scaleX)) - roi.x
                    let zy0 = Int(floor(zone.rect.minY * scaleY)) - roi.y
                    let zx1 = Int(ceil(zone.rect.maxX * scaleX)) - roi.x
                    let zy1 = Int(ceil(zone.rect.maxY * scaleY)) - roi.y
                    let x0 = max(0, zx0), x1 = min(roi.w - 1, zx1)
                    let y0 = max(0, zy0), y1 = min(roi.h - 1, zy1)
                    if x0 <= x1 && y0 <= y1 {
                        for y in y0...y1 {
                            memset(base + y * roi.w + x0, 255, x1 - x0 + 1)
                        }
                    }
                }
                for pt in negativePoints {
                    let nx = Int(round(pt.x * scaleX)) - roi.x
                    let ny = Int(round(pt.y * scaleY)) - roi.y
                    let rad = 16
                    let x0 = max(0, nx - rad), x1 = min(roi.w - 1, nx + rad)
                    let y0 = max(0, ny - rad), y1 = min(roi.h - 1, ny + rad)
                    if x0 <= x1 && y0 <= y1 {
                        for y in y0...y1 {
                            for x in x0...x1 {
                                if (x - nx)*(x - nx) + (y - ny)*(y - ny) <= rad * rad {
                                    base[y * roi.w + x] = 255
                                }
                            }
                        }
                    }
                }
            }
            return mask
        }
    }

    // MARK: - Batch Frame Decode Helper (for Bidirectional Multi-Keyframe Mode)

    private func decodeTrimmedFramesRGBA(
        metadata: VideoMetadata,
        trimStartFrame: Int,
        trimEndFrame: Int,
        isTrimmed: Bool,
        width: Int,
        height: Int,
        onProgress: (Int, Int) -> Void
    ) throws -> [Data] {
        guard let ffmpegPath = FFmpegLocator.shared.locateFFmpeg() else {
            throw AeroError.ffmpegNotFound
        }
        let vfFilter = isTrimmed
            ? "trim=start_frame=\(trimStartFrame):end_frame=\(trimEndFrame + 1),setpts=PTS-STARTPTS,scale=\(width):\(height):flags=area"
            : "scale=\(width):\(height):flags=area"

        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: ffmpegPath)
        proc.arguments = [
            "-nostdin",
            "-v", "error",
            "-i", metadata.url.path,
            "-map", "0:v:0",
            "-fps_mode", "passthrough",
            "-vf", vfFilter,
            "-pix_fmt", "rgba",
            "-f", "rawvideo",
            "pipe:1"
        ]
        let outPipe = Pipe()
        proc.standardInput = FileHandle.nullDevice
        proc.standardOutput = outPipe
        proc.standardError = FileHandle.nullDevice
        try proc.run()

        let frameBytes = width * height * 4
        let fd = outPipe.fileHandleForReading.fileDescriptor
        var frames: [Data] = []
        let est = max(1, trimEndFrame - trimStartFrame + 1)
        frames.reserveCapacity(est)

        while true {
            if isCancelled {
                proc.terminate()
                throw AeroError.cancelled
            }
            var buf = Data(count: frameBytes)
            let status = buf.withUnsafeMutableBytes { ptr -> Int in
                guard let base = ptr.baseAddress else { return -1 }
                return readExact(fd: fd, buffer: base, count: frameBytes)
            }
            if status <= 0 { break }
            frames.append(buf)
            if frames.count % 15 == 0 {
                onProgress(frames.count, max(est, frames.count))
            }
        }
        proc.waitUntilExit()
        return frames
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
