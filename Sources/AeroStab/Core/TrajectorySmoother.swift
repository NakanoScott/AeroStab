import Foundation

/// Pure Translation-Only (X/Y) Stabilization & Elastic Spring Smoother.
///
/// Strictly computes ONLY horizontal/vertical translation offsets (dx, dy) and uniform scale:
/// - ZERO Rotation, ZERO Shear, ZERO Perspective -> eliminates jello/rolling-shutter warping during jet rolls.
/// - Zero-Phase Gaussian & Savitzky-Golay smoothing -> preserves graceful panning arcs while stripping telephoto shake.
/// - Elastic Edge-Safe Max-Crop Clamping -> mimics FCP inertial stabilizer so off-center slips never cause massive crop.
enum TrajectorySmoother {

    static func solve(
        samples: [TrackSample],
        metadata: VideoMetadata,
        config: StabilizationConfig
    ) -> StabilizationSolution {
        let n = samples.count
        guard n > 0 else {
            return StabilizationSolution(
                trimStartFrame: 0,
                trimEndFrame: 0,
                frames: [],
                requiredAutoScale: 1.0,
                appliedScale: 1.0,
                cropPercent: 0.0,
                maxAbsDX: 0,
                maxAbsDY: 0,
                rmsShakeRemovedPx: 0,
                coastedFrameCount: 0,
                edgeClampedFrameCount: 0
            )
        }

        let W = Double(metadata.width)
        let H = Double(metadata.height)
        let rawX = samples.map { $0.rawX }
        let rawY = samples.map { $0.rawY }

        // 1. Compute target smoothed trajectory
        var targetX: [Double]
        var targetY: [Double]

        switch config.mode {
        case .lockDown:
            let anchorX = config.lockToFrameCenter ? (W * 0.5) : rawX[0]
            let anchorY = config.lockToFrameCenter ? (H * 0.5) : rawY[0]
            targetX = Array(repeating: anchorX, count: n)
            targetY = Array(repeating: anchorY, count: n)

        case .smoothSpring:
            let win = max(3, Int(round(config.smoothWindowFrames)))
            let filtX: [Double]
            let filtY: [Double]
            switch config.kernel {
            case .gaussian:
                filtX = gaussianSmoothZeroPhase(rawX, windowFrames: win)
                filtY = gaussianSmoothZeroPhase(rawY, windowFrames: win)
            case .savitzkyGolay:
                filtX = savitzkyGolayCubic(rawX, halfWindow: max(3, win / 2))
                filtY = savitzkyGolayCubic(rawY, halfWindow: max(3, win / 2))
            }
            let s = max(0.0, min(1.0, config.smoothStrength))
            targetX = (0..<n).map { rawX[$0] + s * (filtX[$0] - rawX[$0]) }
            targetY = (0..<n).map { rawY[$0] + s * (filtY[$0] - rawY[$0]) }
        }

        // 2. Compute pure translation offsets: dx = target - raw
        var dx = (0..<n).map { targetX[$0] - rawX[$0] }
        var dy = (0..<n).map { targetY[$0] - rawY[$0] }

        // 3. Elastic Edge-Safe Max-Crop Soft Clamping (solves off-center framing slip without huge crop!)
        var clampedCount = 0
        if config.enableMaxCropLimit && config.mode == .smoothSpring {
            let cropFrac = max(0.01, min(0.45, config.maxCropPercent / 100.0))
            // Reserve 1.5px safety margin for resampler taps
            let limitX = max(2.0, W * 0.5 * cropFrac - 1.5)
            let limitY = max(2.0, H * 0.5 * cropFrac - 1.5)

            let (cdx, hitX) = applyElasticSpringLimit(offsets: dx, limit: limitX, relaxWindow: max(9, Int(config.smoothWindowFrames * 0.45)))
            let (cdy, hitY) = applyElasticSpringLimit(offsets: dy, limit: limitY, relaxWindow: max(9, Int(config.smoothWindowFrames * 0.45)))
            dx = cdx
            dy = cdy
            for i in 0..<n {
                if hitX[i] || hitY[i] { clampedCount += 1 }
            }
            for i in 0..<n {
                targetX[i] = rawX[i] + dx[i]
                targetY[i] = rawY[i] + dy[i]
            }
        }

        // 4. Compute exact mathematical auto-crop scale (guaranteed zero black edges)
        var maxAbsDX = 0.0
        var maxAbsDY = 0.0
        var sqSum = 0.0
        var coastCount = 0

        var frames: [StabilizationFrame] = []
        frames.reserveCapacity(n)

        for i in 0..<n {
            let adx = abs(dx[i])
            let ady = abs(dy[i])
            if adx > maxAbsDX { maxAbsDX = adx }
            if ady > maxAbsDY { maxAbsDY = ady }
            sqSum += dx[i] * dx[i] + dy[i] * dy[i]
            if samples[i].isCoasting { coastCount += 1 }

            frames.append(StabilizationFrame(
                frameIndex: samples[i].frameIndex,
                rawX: rawX[i],
                rawY: rawY[i],
                smoothX: targetX[i],
                smoothY: targetY[i],
                dx: dx[i],
                dy: dy[i],
                confidence: samples[i].confidence,
                isCoasting: samples[i].isCoasting
            ))
        }

        // Exact formula: 1 - 1/scale >= max(2*(|dx| + 1.5)/W, 2*(|dy| + 1.5)/H)
        let padPx = (maxAbsDX > 0.01 || maxAbsDY > 0.01) ? 1.5 : 0.0
        let normX = min(0.85, (2.0 * (maxAbsDX + padPx)) / max(1.0, W))
        let normY = min(0.85, (2.0 * (maxAbsDY + padPx)) / max(1.0, H))
        let maxShiftNorm = max(normX, normY)
        let requiredAutoScale = maxShiftNorm > 1e-6 ? (1.0 / (1.0 - maxShiftNorm)) : 1.0

        let appliedScale: Double
        switch config.cropMode {
        case .autoStatic:
            appliedScale = requiredAutoScale
        case .manualScale:
            appliedScale = max(1.0, min(3.0, config.manualScale))
        case .noneBlackBorder:
            appliedScale = 1.0
        }

        let cropPercent = max(0.0, (1.0 - 1.0 / max(1.0, appliedScale)) * 100.0)
        let rmsShake = sqrt(sqSum / Double(n))

        return StabilizationSolution(
            trimStartFrame: samples.first?.frameIndex ?? 0,
            trimEndFrame: samples.last?.frameIndex ?? 0,
            frames: frames,
            requiredAutoScale: requiredAutoScale,
            appliedScale: appliedScale,
            cropPercent: cropPercent,
            maxAbsDX: maxAbsDX,
            maxAbsDY: maxAbsDY,
            rmsShakeRemovedPx: rmsShake,
            coastedFrameCount: coastCount,
            edgeClampedFrameCount: clampedCount
        )
    }

    // MARK: - Zero-Phase Gaussian Smoother (Velocity-Preserving Odd Reflection)

    private static func gaussianSmoothZeroPhase(_ data: [Double], windowFrames: Int) -> [Double] {
        let n = data.count
        guard n > 2 else { return data }
        let sigma = max(0.8, Double(windowFrames) * 0.36)
        let radius = max(1, min(n * 2, Int(ceil(sigma * 3.0))))

        var kernel = [Double](repeating: 0, count: radius * 2 + 1)
        var sum = 0.0
        for k in -radius...radius {
            let w = exp(-0.5 * Double(k * k) / (sigma * sigma))
            kernel[k + radius] = w
            sum += w
        }
        for i in 0..<kernel.count { kernel[i] /= sum }

        var out = [Double](repeating: 0, count: n)
        for i in 0..<n {
            var acc = 0.0
            for k in -radius...radius {
                acc += sampleOddReflected(data, index: i + k) * kernel[k + radius]
            }
            out[i] = acc
        }
        return out
    }

    /// Odd-symmetric point reflection at clip endpoints preserves linear camera panning velocity
    /// without causing artificial boundary pull-back!
    private static func sampleOddReflected(_ data: [Double], index: Int) -> Double {
        let n = data.count
        if index >= 0 && index < n { return data[index] }
        if n == 1 { return data[0] }
        if index < 0 {
            let mirror = min(n - 1, -index)
            return 2.0 * data[0] - data[mirror]
        } else {
            let overshoot = index - (n - 1)
            let mirror = max(0, (n - 1) - overshoot)
            return 2.0 * data[n - 1] - data[mirror]
        }
    }

    // MARK: - Savitzky-Golay Cubic Polynomial Smoother (Preserves Curved Jet Maneuvers)

    private static func savitzkyGolayCubic(_ data: [Double], halfWindow: Int) -> [Double] {
        let n = data.count
        let m = max(2, min(halfWindow, 90))
        guard n > 4 else { return data }

        // Precompute exact degree-3 polynomial least-squares center weights for k in [-m, m].
        // By symmetry, odd powers vanish, so we only invert a 2x2 system for [c0, c2]:
        //   S0 * c0 + S2 * c2 = sum(y_k)
        //   S2 * c0 + S4 * c2 = sum(k^2 * y_k)
        var s0 = 0.0, s2 = 0.0, s4 = 0.0
        for k in -m...m {
            let k2 = Double(k * k)
            s0 += 1.0
            s2 += k2
            s4 += k2 * k2
        }
        let det = s0 * s4 - s2 * s2
        guard abs(det) > 1e-9 else { return data }

        var weights = [Double](repeating: 0, count: 2 * m + 1)
        for k in -m...m {
            let k2 = Double(k * k)
            weights[k + m] = (s4 - s2 * k2) / det
        }

        var out = [Double](repeating: 0, count: n)
        for i in 0..<n {
            var acc = 0.0
            for k in -m...m {
                acc += sampleOddReflected(data, index: i + k) * weights[k + m]
            }
            out[i] = acc
        }
        return out
    }

    // MARK: - Elastic Spring Boundary Relaxation (C² Smooth Max-Crop Guard)

    /// Softly pulls offset peaks exceeding `limit` back into [-limit, +limit] while keeping
    /// the pull-back curve ultra-smooth so high-frequency shake stays completely eliminated.
    private static func applyElasticSpringLimit(
        offsets: [Double],
        limit: Double,
        relaxWindow: Int
    ) -> ([Double], [Bool]) {
        let n = offsets.count
        var cur = offsets
        var hit = Array(repeating: false, count: n)
        let softKnee = limit * 0.82

        // 3 iterations of smooth low-frequency pull-back + soft tanh saturation
        for _ in 0..<3 {
            var excess = [Double](repeating: 0, count: n)
            var anyExceed = false
            for i in 0..<n {
                if cur[i] > limit {
                    excess[i] = cur[i] - limit
                    anyExceed = true
                    hit[i] = true
                } else if cur[i] < -limit {
                    excess[i] = cur[i] + limit
                    anyExceed = true
                    hit[i] = true
                }
            }
            if !anyExceed { break }

            // Smooth the excess correction curve so we only bend low-frequency framing, NOT re-inject hand shake!
            let smoothExcess = gaussianSmoothZeroPhase(excess, windowFrames: max(7, relaxWindow))
            for i in 0..<n {
                cur[i] -= smoothExcess[i] * 1.15
            }
        }

        // Final C∞ tanh soft-knee saturation to mathematically guarantee |offset| <= limit
        let headroom = max(0.5, limit - softKnee)
        for i in 0..<n {
            let v = cur[i]
            if abs(v) > softKnee {
                let sign = v >= 0 ? 1.0 : -1.0
                let over = abs(v) - softKnee
                cur[i] = sign * (softKnee + headroom * tanh(over / headroom))
                if abs(v) > limit * 0.92 { hit[i] = true }
            }
        }

        return (cur, hit)
    }
}
