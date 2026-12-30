import Foundation
import simd

typealias Vec = SIMD3<Double>
typealias Quat = simd_quatd

/// The one clock everything reads, so a simulation can run on its own time.
var clock: () -> Double = { ProcessInfo.processInfo.systemUptime }

extension Quat {
    static let identity = Quat(ix: 0, iy: 0, iz: 0, r: 1)
    static func about(_ axis: Vec, degrees: Double) -> Quat {
        Quat(angle: degrees * .pi / 180, axis: simd_normalize(axis))
    }
    /// A turn about its own direction, by its length in radians, and back again.
    init(turn: Vec) {
        let angle = simd_length(turn)
        self = angle > 1e-12 ? Quat(angle: angle, axis: turn / angle) : .identity
    }
    var turn: Vec {
        let sign = real < 0 ? -1.0 : 1.0, half = simd_length(imag)
        return half > 1e-12 ? imag * (sign / half * 2 * atan2(half, real * sign)) : .zero
    }
    /// The angle between two orientations, in degrees.
    func degrees(to other: Quat) -> Double {
        let d = min(1, abs(simd_dot(vector, other.vector)))
        return 2 * acos(d) * 180 / .pi
    }
    /// The turn that takes one unit direction onto another, including opposite ones.
    static func turning(_ from: Vec, onto to: Vec) -> Quat {
        let a = simd_normalize(from), b = simd_normalize(to)
        if simd_dot(a, b) < -0.999999 {
            let side = abs(a.x) < 0.9 ? Vec(1, 0, 0) : Vec(0, 1, 0)
            return Quat(angle: .pi, axis: simd_normalize(simd_cross(a, side)))
        }
        return Quat(from: a, to: b)
    }
}

func degreesBetween(_ a: Vec, _ b: Vec) -> Double {
    let n = simd_length(a) * simd_length(b)
    guard n > 1e-12 else { return 0 }
    return acos(max(-1, min(1, simd_dot(a, b) / n))) * 180 / .pi
}

/// Finds stretches where the sensor isn't moving and averages them.
struct Stillness {
    struct Limits { let span, gyro, accel: Double }
    /// A first offset may be measured in a steady hand. Later ones only fine-tune, so they must be steadier.
    static let first = Limits(span: 1.2, gyro: 0.8, accel: 0.03)
    static let refine = Limits(span: 1.8, gyro: 0.35, accel: 0.015)
    /// On a table: steadier than a hand manages, looser than the sensor's own noise.
    static let table = Limits(span: 1.0, gyro: 0.45, accel: 0.02)
    /// Nothing but the sensor's own noise, which is about 0.15°/s and 0.0017 g.
    static let settled = Limits(span: 1.0, gyro: 0.18, accel: 0.0026)

    private var window: [(t: Double, gyro: Vec, accel: Vec)] = []
    private(set) var progress = 0.0

    mutating func reset() { window = []; progress = 0 }

    mutating func feed(t: Double, gyro: Vec, accel: Vec, limits: Limits) -> (gyro: Vec, accel: Vec, table: Bool)? {
        let g = simd_length(accel)
        if g < 0.85 || g > 1.15 || simd_length(gyro) > 6 { reset(); return nil }
        if let last = window.last, t <= last.t || t - last.t > 0.3 { reset() }
        window.append((t, gyro, accel))
        while window.count > 1, t - window[0].t > limits.span + 0.2 { window.removeFirst() }
        let n = Double(window.count)
        let meanGyro = window.reduce(Vec.zero) { $0 + $1.gyro } / n
        let meanAccel = window.reduce(Vec.zero) { $0 + $1.accel } / n
        let gyroSpread = (window.reduce(0) { $0 + simd_length_squared($1.gyro - meanGyro) } / n).squareRoot()
        let accelSpread = (window.reduce(0) { $0 + simd_length_squared($1.accel - meanAccel) } / n).squareRoot()
        guard gyroSpread <= limits.gyro, accelSpread <= limits.accel else {
            // Keep only the newest part, so a bump at the start doesn't hold up a good stretch after it.
            window.removeFirst(window.count / 2); progress = 0; return nil
        }
        progress = min(1, (t - window[0].t) / limits.span)
        guard progress >= 1, window.count >= 8 else { return nil }
        reset(); progress = 1
        // The sensor's own noise is about 0.15°/s and 0.0017 g. The quietest second in a hand was 0.21 and 0.0033.
        return (meanGyro, meanAccel, gyroSpread < 0.18 && accelSpread < 0.0026)
    }
}

/// Turns raw gyroscope and accelerometer readings into an orientation. Everything here is in the
/// sensor's own axes; the world has +Y up. Yaw is relative, because there is no compass.
///
/// A Kalman filter. It keeps track of how unsure it is of the orientation and of the gyroscope's resting offset, so
/// each reading counts for as much as it deserves: the gyroscope while the case moves, gravity once it is calm.
struct OrientationFilter {
    struct Step {
        let t, dt: Double
        let rate: Vec      // radians per second, offset removed
        let up: Vec        // unit vector
    }

    /// Whether a resting accelerometer reads up (+1) or down (-1). Found during calibration.
    var upSign = 1.0 { didSet { if upSign != oldValue { started = false } } }
    /// The gyroscope's resting offset in degrees per second, once something has shown it.
    var bias: Vec? { known ? offset * 180 / .pi : nil }
    private(set) var measured = 0
    private(set) var attitude = Quat.identity
    private(set) var started = false
    private var known = false, offset = Vec.zero          // radians per second
    private var lastTime = 0.0, lastRate = Vec.zero, shake = 0.0
    private var stillness = Stillness()
    // How unsure it is, squared: of the orientation, of the offset, and of the two together.
    private var turnTurn = simd_double3x3(), turnOffset = simd_double3x3(), offsetOffset = simd_double3x3(diagonal: Vec(repeating: 3e-4))

    private static let period = 0.005, degree = Double.pi / 180
    /// The offset creeps as the sensor warms: about 0.01°/s in a second.
    private static let creep = pow(0.01 * degree, 2)
    /// The jolts of a moving hand last a good 0.1 s, so 60 readings in a row say little more than one.
    private static let alike = 60.0

    var settling: Double { known ? 1 : stillness.progress }
    var up: Vec { attitude.inverse.act(Vec(0, 1, 0)) }

    init(bias: Vec? = nil, upSign: Double = 1) {
        self.upSign = upSign
        if let bias { adopt(bias: bias) }
    }

    mutating func restart() { started = false; stillness.reset() }
    /// Uses a saved offset, unless one was already measured in this session.
    mutating func adopt(bias saved: Vec) {
        guard !known, simd_length(saved) < 5 else { return }
        offset = saved * Self.degree; known = true; trust(0.25)
    }
    /// The offset measured on a table beats anything measured in a hand.
    mutating func rested(bias exact: Vec) {
        guard simd_length(exact) < 5 else { return }
        offset = exact * Self.degree; known = true; measured += 1; trust(0.02); stillness.reset()
    }
    private mutating func trust(_ degrees: Double) {
        offsetOffset = simd_double3x3(diagonal: Vec(repeating: pow(degrees * Self.degree, 2))); turnOffset = simd_double3x3()
    }

    /// Turns the picture of the world about the vertical, without touching tilt.
    mutating func turnWorld(degrees: Double) {
        attitude = (Quat.about(Vec(0, 1, 0), degrees: degrees) * attitude).normalized
    }

    mutating func feed(t: Double, gyro: Vec, accel: Vec) -> Step? {
        if let rest = stillness.feed(t: t, gyro: gyro, accel: accel, limits: known ? Stillness.refine : Stillness.first), simd_length(rest.gyro) < 5 {
            // A table shows the offset. The steadiest hand still turns about 0.3°/s without knowing, so it only hints at it.
            correct(offsetSeen: rest.gyro * Self.degree, unsure: (rest.table ? 0.03 : 0.3) * Self.degree)
            known = true; measured += 1
        }
        let g = simd_length(accel)
        guard g > 0.2 else { return nil }
        let measuredUp = accel / g * upSign
        let dt = t - lastTime
        if !started || dt > 2 || dt < 0 {
            guard g > 0.85, g < 1.15 else { return nil }
            attitude = Quat.turning(measuredUp, onto: Vec(0, 1, 0))
            started = true; lastTime = t; lastRate = .zero; shake = 0.05
            turnTurn = simd_double3x3(diagonal: Vec(repeating: 0.002)); turnOffset = simd_double3x3()
            return nil
        }
        guard dt > 0 else { return nil }
        lastTime = t
        let newest = gyro * Self.degree - offset, before = lastRate
        lastRate = newest
        // Readings go missing one at a time and in runs. The two sides of a gap together say most about the turn inside
        // it: hiding parts of the recordings and filling them in this way was off by 27% of the turn for 75 ms.
        let gap = dt - Self.period
        var rate = newest, guess = 0.0
        if gap > 0.0025 {
            let across = (newest + before) / 2, fill = dt < 0.2 ? 1.0 : dt < 0.35 ? 0.7 : 0
            rate = (newest * Self.period + across * gap * fill) / dt
            guess = min(0.7, 2.5 * gap) * max(simd_length(newest), simd_length(before)) * min(gap, 0.5)
        }
        predict(rate * dt, dt: dt, guess: guess)

        // How much the hand is pushing the case about just now. Pushes sideways don't show in the strength of gravity,
        // but in the recordings they come with turning.
        let moving = max(abs(g - 1), min(0.15, 0.002 * simd_length(newest) / Self.degree))
        shake = max(moving, shake * exp(-dt / 0.12))
        if abs(g - 1) < 0.5 { correct(upSeen: measuredUp, unsure: pow(0.005 + shake, 2) * Self.alike) }
        return Step(t: t, dt: dt, rate: rate, up: up)
    }

    /// Follows the gyroscope, growing less sure: noise, a gain that may be half a percent off, and guessed gaps.
    private mutating func predict(_ turn: Vec, dt: Double, guess: Double) {
        let angle = simd_length(turn)
        attitude = (attitude * Quat(turn: turn)).normalized
        let back = simd_double3x3(Quat(turn: -turn))
        let crossed = back * turnOffset
        let noise = pow(0.0015 * Self.degree, 2) * dt / Self.period + 3e-5 * angle + guess * guess / 3
        turnTurn = back * turnTurn * back.transpose - dt * (crossed + crossed.transpose) + dt * dt * offsetOffset + simd_double3x3(diagonal: Vec(repeating: noise))
        turnOffset = crossed - dt * offsetOffset
        offsetOffset += simd_double3x3(diagonal: Vec(repeating: Self.creep * dt))
    }

    private mutating func correct(upSeen: Vec, unsure: Double) {
        let u = up
        let h = simd_double3x3(rows: [Vec(0, -u.z, u.y), Vec(u.z, 0, -u.x), Vec(-u.y, u.x, 0)])
        let s = h * turnTurn * h.transpose + simd_double3x3(diagonal: Vec(repeating: unsure))
        apply(turnTurn * h.transpose * s.inverse, turnOffset.transpose * h.transpose * s.inverse, s, off: upSeen - u)
    }
    private mutating func correct(offsetSeen: Vec, unsure: Double) {
        let s = offsetOffset + simd_double3x3(diagonal: Vec(repeating: unsure * unsure))
        apply(turnOffset * s.inverse, offsetOffset * s.inverse, s, off: offsetSeen - offset)
    }
    private mutating func apply(_ forTurn: simd_double3x3, _ forOffset: simd_double3x3, _ s: simd_double3x3, off: Vec) {
        attitude = (attitude * Quat(turn: forTurn * off)).normalized
        offset += forOffset * off
        turnTurn -= forTurn * s * forTurn.transpose
        turnOffset -= forTurn * s * forOffset.transpose
        offsetOffset -= forOffset * s * forOffset.transpose
        turnTurn = 0.5 * (turnTurn + turnTurn.transpose); offsetOffset = 0.5 * (offsetOffset + offsetOffset.transpose)
    }
}

/// How the streaming earbud sits inside the case: the case's axes written in the sensor's axes.
/// Case axes: +X to your right, +Y to the lid, +Z out of the front.
struct CaseFrame: Codable, Equatable {
    var x: Vec, y: Vec, z: Vec
    var upSign: Double
    /// Which way a finger tap on the front pushes the raw accelerometer.
    var tap: Vec

    func toCase(_ v: Vec) -> Vec { Vec(simd_dot(x, v), simd_dot(y, v), simd_dot(z, v)) }
    var sensorToCase: Quat { Quat(simd_double3x3(rows: [x, y, z])).normalized }

    /// `lying` and `upright` are raw accelerometer means with the case on its back and held up.
    init?(lying: Vec, upright: Vec, upSign: Double) {
        let front = simd_normalize(lying) * upSign, lid = simd_normalize(upright) * upSign
        let right = simd_cross(lid, front)
        guard simd_length(right) > 0.5 else { return nil }
        z = front
        x = simd_normalize(right)
        y = simd_cross(z, x)
        self.upSign = upSign
        // A push on the front moves the case backwards, against the way gravity read while it lay on its back.
        tap = -simd_normalize(lying)
    }

    /// The same poses read with the other accelerometer sign: a half turn about the case's X axis.
    var mirrored: CaseFrame {
        var other = self
        other.y = -y; other.z = -z; other.upSign = -upSign
        return other
    }
}

/// Works out a `CaseFrame` from three natural movements, then learns the person's tap.
struct CaseCalibrator {
    enum Step: Int, CaseIterable { case setDown, pickUp, turnRight, tapFront, done }

    private(set) var step = Step.setDown
    private(set) var progress = 0.0
    private(set) var frame: CaseFrame?
    private(set) var tapsHeard = 0
    private(set) var tapTooSoft = false
    /// The gyroscope's reading while the case lay on the table.
    private(set) var restingGyro: Vec?
    private var still = Stillness(), settled = Stillness(), stillSince: Double?
    private var lying = Vec.zero, upright = Vec.zero
    private var steadySince: Double?, steadySum = Vec.zero, steadyCount = 0.0
    private var turned = 0.0
    private var learner = ClosedCaseTapLearner()

    static let liftedDegrees = 58.0...122.0
    static let turnDegrees = 25.0

    /// `filter` must still have `upSign` 1 here, so its up is the raw accelerometer direction.
    mutating func feed(motion: OrientationFilter.Step, gyro: Vec, accel: Vec) {
        switch step {
        case .setDown:
            // The first still second still holds the end of being put down, so wait for a quieter one. A table that
            // hums never gives one, so after 1.5 s more any still second will do.
            let quiet = settled.feed(t: motion.t, gyro: gyro, accel: accel, limits: Stillness.settled)
            let rest = still.feed(t: motion.t, gyro: gyro, accel: accel, limits: Stillness.table)
            if rest != nil, stillSince == nil { stillSince = motion.t }
            if simd_length(motion.rate) * 180 / .pi > 6 { stillSince = nil }
            progress = max(settled.progress, stillSince == nil ? min(0.9, still.progress) : 0.9)
            if let best = quiet ?? (motion.t - (stillSince ?? .infinity) > 1.5 ? rest : nil) { lying = best.accel; restingGyro = best.gyro; advance(to: .pickUp) }
        case .pickUp:
            let tilt = degreesBetween(motion.up, lying)
            let calm = simd_length(motion.rate) * 180 / .pi < 14 && abs(simd_length(accel) - 1) < 0.08
            guard Self.liftedDegrees.contains(tilt), calm else {
                steadySince = nil; progress = min(0.6, tilt / 90 * 0.6); return
            }
            if steadySince == nil { steadySince = motion.t; steadySum = .zero; steadyCount = 0 }
            steadySum += motion.up; steadyCount += 1
            let held = motion.t - steadySince!
            progress = 0.6 + min(0.4, held / 0.6 * 0.4)
            if held >= 0.6 { upright = steadySum / steadyCount; advance(to: .turnRight) }
        case .turnRight:
            // Turning right is a turn against up. The gyroscope's sign is certain and the accelerometer's
            // isn't, so this one movement settles which way the accelerometer reads.
            turned += simd_dot(motion.rate, motion.up) * motion.dt * 180 / .pi
            progress = min(1, abs(turned) / Self.turnDegrees)
            guard abs(turned) >= Self.turnDegrees else { return }
            frame = CaseFrame(lying: lying, upright: upright, upSign: turned < 0 ? 1 : -1)
            advance(to: frame == nil ? .setDown : .tapFront)
        case .tapFront, .done: break
        }
    }

    /// Raw rows as the helper sends them, for learning taps.
    mutating func feedTap(service: Int, stamp: Double, x: Double, y: Double, z: Double) {
        guard step == .tapFront else { return }
        for event in learner.feed(service: service, stamp: stamp, x: x, y: y, z: z) {
            switch event {
            case .tap(let agreeing, _): tapsHeard = agreeing; tapTooSoft = false; progress = min(1, Double(agreeing) / 3)
            case .tooSoft: tapTooSoft = true
            case .finished(let direction): frame?.tap = direction; advance(to: .done)
            case .failed: learner = ClosedCaseTapLearner(); tapsHeard = 0; progress = 0
            }
        }
    }

    /// Keeps the direction worked out from the poses.
    mutating func skipTaps() { if step == .tapFront { advance(to: .done) } }

    private mutating func advance(to next: Step) {
        step = next; progress = 0; turned = 0; steadySince = nil; still.reset(); settled.reset(); stillSince = nil
    }
}

/// Learns how an earbud is held out of the case, from one tilt upwards.
struct GripLearner {
    private(set) var progress = 0.0
    private(set) var lateral: Vec?
    private var sum = Vec.zero

    mutating func feed(rate: Vec, up: Vec, dt: Double) {
        guard lateral == nil else { return }
        let level = rate - up * simd_dot(rate, up)
        guard simd_length(level) * 180 / .pi > 6 else { return }
        sum += level * dt
        let degrees = simd_length(sum) * 180 / .pi
        progress = min(1, degrees / 20)
        if degrees >= 20 { lateral = simd_normalize(sum) }
    }
}
