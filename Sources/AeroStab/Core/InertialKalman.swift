import Foundation

/// 6-state Constant-Acceleration Inertial Kalman Filter (independent X & Y 3-state filters).
/// Models aircraft flight momentum [pos, vel, acc] so brief occlusions (0.1-0.3s wingman crossings,
/// clouds, flare smoke) coast smoothly along physical inertia and reject distractor jumps.
struct InertialKalman1D {
    // State: [pos, vel, acc]
    var x0: Double = 0
    var x1: Double = 0
    var x2: Double = 0

    // 3x3 symmetric covariance matrix P (row-major 9 doubles)
    var p00: Double = 10, p01: Double = 0, p02: Double = 0
    var p10: Double = 0,  p11: Double = 25, p12: Double = 0
    var p20: Double = 0,  p21: Double = 0,  p22: Double = 9

    var processNoiseJerk: Double = 2.2
    var baseMeasNoise: Double = 3.5

    mutating func reset(pos: Double, vel: Double = 0, acc: Double = 0) {
        x0 = pos; x1 = vel; x2 = acc
        p00 = 4.0; p01 = 0; p02 = 0
        p10 = 0; p11 = 16.0; p12 = 0
        p20 = 0; p21 = 0; p22 = 4.0
    }

    /// Predict next frame (dt = 1 frame). During coasting, applies mild acceleration decay
    /// so momentum curves remain physically bounded.
    mutating func predict(coasting: Bool = false) {
        let accDecay: Double = coasting ? 0.88 : 0.96
        let velDecay: Double = coasting ? 0.992 : 1.0

        // F = [[1, 1, 0.5], [0, velDecay, accDecay], [0, 0, accDecay]]
        let nx0 = x0 + x1 + 0.5 * x2
        let nx1 = velDecay * x1 + accDecay * x2
        let nx2 = accDecay * x2

        x0 = nx0; x1 = nx1; x2 = nx2

        // P = F * P * F^T + Q
        let f00 = 1.0, f01 = 1.0, f02 = 0.5
        let f10 = 0.0, f11 = velDecay, f12 = accDecay
        let f20 = 0.0, f21 = 0.0, f22 = accDecay

        // FP = F * P
        let fp00 = f00*p00 + f01*p10 + f02*p20
        let fp01 = f00*p01 + f01*p11 + f02*p21
        let fp02 = f00*p02 + f01*p12 + f02*p22

        let fp10 = f10*p00 + f11*p10 + f12*p20
        let fp11 = f10*p01 + f11*p11 + f12*p21
        let fp12 = f10*p02 + f11*p12 + f12*p22

        let fp20 = f20*p00 + f21*p10 + f22*p20
        let fp21 = f20*p01 + f21*p11 + f22*p21
        let fp22 = f20*p02 + f21*p12 + f22*p22

        let q = processNoiseJerk * processNoiseJerk * (coasting ? 0.45 : 1.0)
        // Standard discrete white-jerk process noise approximation
        let q00 = q * 0.25
        let q01 = q * 0.5
        let q02 = q * 0.5
        let q11 = q * 1.0
        let q12 = q * 1.0
        let q22 = q * 1.0

        p00 = fp00*f00 + fp01*f01 + fp02*f02 + q00
        p01 = fp00*f10 + fp01*f11 + fp02*f12 + q01
        p02 = fp00*f20 + fp01*f21 + fp02*f22 + q02

        p10 = fp10*f00 + fp11*f01 + fp12*f02 + q01
        p11 = fp10*f10 + fp11*f11 + fp12*f12 + q11
        p12 = fp10*f20 + fp11*f21 + fp12*f22 + q12

        p20 = fp20*f00 + fp21*f01 + fp22*f02 + q02
        p21 = fp20*f10 + fp21*f11 + fp22*f12 + q12
        p22 = fp20*f20 + fp21*f21 + fp22*f22 + q22
    }

    /// Innovation variance S = P00 + R.
    func innovationStd(measNoiseScale: Double = 1.0) -> Double {
        let r = baseMeasNoise * baseMeasNoise * max(0.2, measNoiseScale)
        return sqrt(max(1.0, p00 + r))
    }

    /// Measurement update with confidence-scaled measurement noise.
    mutating func update(measurement z: Double, confidence: Double) {
        let clampedConf = max(0.08, min(1.0, confidence))
        let rScale = 1.0 / (clampedConf * clampedConf)
        let r = baseMeasNoise * baseMeasNoise * rScale
        let s = p00 + r
        guard s > 1e-6 else { return }

        let y = z - x0
        let k0 = p00 / s
        let k1 = p10 / s
        let k2 = p20 / s

        x0 += k0 * y
        x1 += k1 * y
        x2 += k2 * y

        // P = (I - K H) P, where H = [1, 0, 0]
        let np00 = (1.0 - k0) * p00
        let np01 = (1.0 - k0) * p01
        let np02 = (1.0 - k0) * p02

        let np10 = p10 - k1 * p00
        let np11 = p11 - k1 * p01
        let np12 = p12 - k1 * p02

        let np20 = p20 - k2 * p00
        let np21 = p21 - k2 * p01
        let np22 = p22 - k2 * p02

        p00 = max(0.1, np00); p01 = np01; p02 = np02
        p10 = np10; p11 = max(0.1, np11); p12 = np12
        p20 = np20; p21 = np21; p22 = max(0.05, np22)
    }
}

struct InertialKalman2D {
    var kx = InertialKalman1D()
    var ky = InertialKalman1D()

    var posX: Double { kx.x0 }
    var posY: Double { ky.x0 }
    var velX: Double { kx.x1 }
    var velY: Double { ky.x1 }

    mutating func reset(x: Double, y: Double, vx: Double = 0, vy: Double = 0) {
        kx.reset(pos: x, vel: vx, acc: 0)
        ky.reset(pos: y, vel: vy, acc: 0)
    }

    mutating func predict(coasting: Bool = false) {
        kx.predict(coasting: coasting)
        ky.predict(coasting: coasting)
    }

    func mahalanobisDistance(x: Double, y: Double) -> Double {
        let sx = kx.innovationStd()
        let sy = ky.innovationStd()
        let dx = (x - kx.x0) / sx
        let dy = (y - ky.x0) / sy
        return sqrt(dx * dx + dy * dy)
    }

    mutating func update(x: Double, y: Double, confidence: Double) {
        kx.update(measurement: x, confidence: confidence)
        ky.update(measurement: y, confidence: confidence)
    }
}
