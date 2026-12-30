import CoreGraphics
import Foundation
import simd

// A pretend case in a pretend hand. It produces the same raw rows the real case sends, and everything after
// that is the app's own code. Sample rate, dropouts, hand tremor and the shape of a tap were measured from the
// real recordings in Tests/TapFixtures.csv.

/// Random numbers that come out the same on every run.
struct Dice: RandomNumberGenerator {
    var state: UInt64
    init(_ seed: Int) { state = UInt64(truncatingIfNeeded: seed) &* 0x9E3779B97F4A7C15 &+ 0x1234567 }
    mutating func next() -> UInt64 {
        state &+= 0x9E3779B97F4A7C15
        var z = state
        z = (z ^ (z >> 30)) &* 0xBF58476D1CE4E5B9
        z = (z ^ (z >> 27)) &* 0x94D049BB133111EB
        return z ^ (z >> 31)
    }
    mutating func range(_ low: Double, _ high: Double) -> Double { Double.random(in: low..<high, using: &self) }
    mutating func bell() -> Double { (-2 * log(1 - range(0, 1))).squareRoot() * cos(2 * .pi * range(0, 1)) }
    mutating func bells() -> Vec { Vec(bell(), bell(), bell()) }
    mutating func turn() -> Quat { Quat(ix: bell(), iy: bell(), iz: bell(), r: bell()).normalized }
}

/// What the sensor inside a case would report for a given movement.
final class VirtualCase {
    /// How the sensor happens to sit in this case, which the app has to find out for itself.
    struct Build {
        var mount: Quat          // case axes to sensor axes
        var upSign: Double
        var bias: Vec            // degrees per second at rest
        // No sensor is perfect: gains a little off, a small push that isn't there, an offset that creeps as it warms.
        var gyroGain = Vec(1.006, 0.995, 1.004), accelGain = Vec(0.995, 0.997, 0.993), accelOffset = Vec(0.003, -0.002, 0.003), creep = Vec(0.002, -0.0015, 0.0015)

        /// Mounted so that a front tap pushes the way it does on a real AirPods Pro 3.
        static var likePro3: Build {
            Build(mount: Quat.turning(Vec(0, 0, 1), onto: -ClosedCaseTapDetector.tapDirection) * Quat.about(Vec(0, 0, 1), degrees: 35),
                  upSign: 1, bias: Vec(0.6, -0.4, 0.3))
        }
        static func random(_ dice: inout Dice) -> Build {
            Build(mount: dice.turn(), upSign: dice.range(0, 1) < 0.5 ? -1 : 1, bias: dice.bells() * 0.5, gyroGain: Vec(1, 1, 1) + dice.bells() * 0.006,
                  accelGain: Vec(0.995, 0.995, 0.995) + dice.bells() * 0.003, accelOffset: dice.bells() * 0.003, creep: dice.bells() * 0.002)
        }
    }

    static let period = 0.005
    /// A recorded tap, one value every 5 ms, scaled to a peak of 1.
    private static let pulse = [0.40, 1.0, 0.62, 0.26, 0.08, -0.05, -0.12, -0.14, -0.14, -0.10, -0.06, -0.03]

    let build: Build
    private(set) var truth = Quat.identity
    private(set) var dropouts: [ClosedRange<Double>] = []
    /// How the case was held at the newest sample that has arrived.
    private(set) var arrivedTruth = Quat.identity
    private(set) var offsetNow = Vec.zero                       // the gyroscope's offset by now
    private(set) var strays: [(speed: Double, off: Double)] = []  // how far from 1 g, for comparing with the recordings
    private var dice: Dice
    private var last: Quat?, sequence = 0.0
    private var taps: [(t: Double, back: Bool, size: Double, axis: Vec, kick: Double)] = []
    private var packet: [[Double]] = [], sent: [(due: Double, rows: [[Double]], truth: Quat)] = []
    private var lostUntil = -1.0
    // A hand turns a case about the wrist and carries it along, so it also gets pushed about. The sizes were set
    // so that the accelerometer strays from 1 g as much as in the recordings, at every turning speed.
    static let arm = Vec(0.01, 0.03, -0.09)      // metres from the wrist
    private var places: [Vec] = [], jostle = Vec.zero, jostleGoal = Vec.zero, busy = 0.0, began: Double?
    private static let sensorClock = 4321.0      // the sensor counts from its own start

    init(build: Build, dice: Dice) { self.build = build; self.dice = dice }

    func tap(at t: Double, back: Bool, size: Double) {
        let axis = simd_normalize(Vec(1, dice.range(-0.6, 0.6), 0))
        taps.append((t, back, size, axis, (back ? -1 : 1) * size * dice.range(1.0, 1.9)))
        taps.removeAll { t - $0.t > 1 }
    }

    /// One sample. `pose` is case to world, with +Y up and +Z towards the person.
    func sample(t: Double, pose: Quat) {
        var turn = pose, push = 0.0
        for tap in taps where t >= tap.t {
            let age = t - tap.t, k = age / 0.04
            turn = turn * Quat.about(tap.axis, degrees: tap.kick * k * exp(1 - k))
            let i = Int((age / Self.period).rounded())
            if i < Self.pulse.count { push += Self.pulse[i] * tap.size * (tap.back ? 1 : -1) }
        }
        turn = turn.normalized
        var step = ((last ?? turn).inverse * turn).normalized
        last = turn; truth = turn
        if step.real < 0 { step = Quat(vector: -step.vector) }
        let half = simd_length(step.imag)
        let rate = half > 1e-12 ? step.imag / half * (2 * atan2(half, step.real) / Self.period * 180 / .pi) : .zero
        places.append(pose.act(Self.arm)); if places.count > 3 { places.removeFirst() }
        var carried = places.count == 3 ? (places[0] - 2 * places[1] + places[2]) / (Self.period * Self.period * 9.81) : .zero
        if simd_length(carried) > 1.5 { carried = simd_normalize(carried) * 1.5 }
        busy += (min(110, simd_length(rate)) - busy) * Self.period / 0.08
        jostleGoal += (dice.bells() * 5 - jostleGoal) * Self.period / 0.03
        jostle += (jostleGoal - jostle) * Self.period / 0.03
        let b = min(busy, 40)
        carried += jostle * (0.0036 * b * b / (b + 10))
        let force = turn.inverse.act(Vec(0, 1, 0) + carried) + Vec(0, 0, push)
        if began == nil { began = t }
        // White noise as measured in the recordings: 0.085°/s and 0.001 g on each axis.
        let gyro = build.mount.act(rate) * build.gyroGain + build.bias + build.creep * min(60, t - began!) + dice.bells() * 0.085
        let accel = (build.mount.act(force) * build.accelGain + build.accelOffset) * build.upSign + dice.bells() * 0.001
        offsetNow = build.bias + build.creep * min(60, t - began!)
        strays.append((simd_length(rate), simd_length(accel) - 1)); if strays.count > 20000 { strays.removeFirst(10000) }

        if t > lostUntil, dice.range(0, 1) < 0.5 * Self.period { lostUntil = t + (dice.range(0, 1) < 0.08 ? dice.range(0.15, 0.27) : dice.range(0.06, 0.075)); dropouts.append(t...lostUntil) }
        let stamp = ((t + Self.sensorClock) * 1e6).rounded()
        if t > lostUntil {
            sequence += 1
            packet.append([sequence, 12, stamp - 1250, t] + [gyro.x, gyro.y, gyro.z].map { ($0 * 1e5).rounded() })
            packet.append([sequence, 11, stamp, t] + [accel.x, accel.y, accel.z].map { ($0 * 1e5).rounded() })
        }
        // The radio sends a few samples at a time, a little late and not evenly.
        if packet.count >= 8 { sent.append((max(sent.last?.due ?? 0, t + dice.range(0.012, 0.030)), packet, turn)); packet = [] }
    }

    func arrivals(by t: Double) -> [[Double]] {
        var rows: [[Double]] = []
        while let first = sent.first, first.due <= t { rows += first.rows; arrivedTruth = first.truth; sent.removeFirst() }
        return rows
    }
}

/// A pretend person: follows a list of moves, watches the pointer, and corrects the way a hand does.
final class Performer {
    enum Move {
        case say(String)
        case run(() -> Void)
        case wait(Double)
        case turn(Quat, over: Double)
        case onTable(Bool, Bool)     // and whether the table hums, like one with a fan on it
        case until(Double, String, () -> Bool)
        case tap(Double), backTap(Double)
        case tapUnless(() -> Bool, Double), waitUnless(() -> Bool, Double)
        case aim(CGPoint, radius: Double), aimUnless(() -> Bool, CGPoint, radius: Double)
        case tumble(Double)
        case nudge(yaw: Double, pitch: Double, over: Double)
    }

    static let onBack = Quat.about(Vec(1, 0, 0), degrees: -90)

    var pointer: () -> CGPoint = { .zero }
    var onTap: ((_ t: Double, _ back: Bool, _ size: Double) -> Void)?
    var laser = false, speed = 1.0        // what the person is used to
    private(set) var caption = ""
    private(set) var failures: [String] = []
    private(set) var aimTimes: [Double] = []
    var done: Bool { index >= moves.count }

    private var moves: [Move], index = 0, began: Double?
    private var pose: Quat, from = Quat.identity
    private var dice: Dice
    private var tremor = 1.0, tremorGoal = 1.0, phases: [Vec] = []
    // While aiming: one quick movement at a time, each with a glance at the pointer before it.
    private var reach: (start: Double, time: Double, yaw: Double, pitch: Double, base: Quat)?, look = 0.0

    init(moves: [Move], start: Quat = .identity, dice: Dice) {
        self.moves = moves; pose = start; self.dice = dice
        phases = (0..<3).map { _ in Vec(self.dice.range(0, 6.28), self.dice.range(0, 6.28), self.dice.range(0, 6.28)) }
    }

    func add(_ more: [Move]) { moves += more }

    private static func ease(_ x: Double) -> Double { let c = min(1, max(0, x)); return c * c * c * (10 - 15 * c + 6 * c * c) }

    /// Moves on to time `t` and says how the case, or the head, is held now.
    func step(_ t: Double, dt: Double) -> Quat {
        while index < moves.count, act(moves[index], t) { index += 1; began = nil; reach = nil }
        tremor += (tremorGoal - tremor) * min(1, dt / 0.15)
        // Slow sway, a pulse and a fine shake: about 0.6°/s on each axis, as in the recordings.
        var shake = Vec.zero
        for (phase, (hertz, size)) in zip(phases, [(0.35, 0.25), (1.7, 0.04), (8.5, 0.008)]) {
            shake += Vec(sin(2 * .pi * hertz * t + phase.x), sin(2 * .pi * hertz * t + phase.y), sin(2 * .pi * hertz * t + phase.z)) * size
        }
        shake *= tremor
        let n = simd_length(shake)
        return n > 1e-9 ? (pose * Quat.about(shake, degrees: n)).normalized : pose
    }

    /// Returns true when the move is finished.
    private func act(_ move: Move, _ t: Double) -> Bool {
        if case .aimUnless(let ready, let goal, let radius) = move { return ready() || act(.aim(goal, radius: radius), t) }
        let first = began == nil
        if first { began = t; from = pose }
        let age = t - began!
        switch move {
        case .say(let text): caption = text; return true
        case .run(let action): action(); return true
        case .wait(let time): return age >= time
        case .onTable(let there, let hums): tremorGoal = there ? hums ? 0.3 : 0 : 1; return true
        case .turn(let goal, let time):
            pose = simd_slerp(from, goal, Self.ease(age / time)).normalized
            return age >= time
        case .aimUnless: return true
        case .nudge(let yaw, let pitch, let time):
            // To a direction, measured from facing straight ahead.
            let front = from.act(Vec(0, 0, -1)), here = atan2(-front.x, -front.z) * 180 / .pi, tip = asin(front.y) * 180 / .pi, k = Self.ease(age / time)
            pose = (Quat.about(Vec(0, 1, 0), degrees: (yaw - here) * k) * from * Quat.about(Vec(1, 0, 0), degrees: (pitch - tip) * k)).normalized
            return age >= time
        case .until(let limit, let what, let ready):
            if ready() { return true }
            if age > limit { failures.append("waited \(limit) s for \(what)"); return true }
            return false
        case .tap(let size): if first { onTap?(t, false, size) }; return age >= 0.05
        case .tapUnless(let ready, let size): if first, !ready() { onTap?(t, false, size) }; return ready() || age >= 0.05
        case .waitUnless(let ready, let time): return ready() || age >= time
        case .backTap(let size): if first { onTap?(t, true, size) }; return age >= 0.05
        case .tumble(let time):
            let x = min(1, age / time), swell = pow(sin(.pi * x), 2)
            pose = (from * Quat.about(Vec(0, 1, 0), degrees: 70 * swell * sin(age * 1.9)) * Quat.about(Vec(1, 0, 0), degrees: 48 * swell * sin(age * 2.6 + 0.6))
                * Quat.about(Vec(0, 0, 1), degrees: 38 * swell * sin(age * 2.2 + 1.3))).normalized
            if x >= 1 { pose = from }
            return x >= 1
        case .aim(let goal, let radius):
            if let r = reach {
                let k = Self.ease((t - r.start) / r.time)
                pose = (Quat.about(Vec(0, 1, 0), degrees: r.yaw * k) * r.base * Quat.about(Vec(1, 0, 0), degrees: r.pitch * k)).normalized
                if t - r.start >= r.time { reach = nil; look = t + dice.range(0.13, 0.19) }
                return false
            }
            if first { look = t + 0.15 }
            guard t >= look else { return false }
            let at = pointer(), miss = SIMD2(Double(goal.x - at.x), Double(goal.y - at.y)), far = simd_length(miss)
            if far < radius * 0.55 { aimTimes.append(age); return true }
            if age > 9 { failures.append(String(format: "couldn’t reach (%.0f, %.0f), still %.0f points away", goal.x, goal.y, far)); return true }
            // A person knows roughly how far a turn carries the pointer, but not exactly.
            let time = 0.20 + 0.00042 * far
            var degrees = far / 34 / speed
            for _ in 0..<4 { let quick = degrees / time * 1.4; degrees = far / speed / (laser ? 39.6 : 36 * (0.55 + 1.2 * quick / (quick + 70))) }
            let turn = miss / far * degrees * (1 + 0.08 * dice.bell())
            reach = (t, time, -turn.x, -turn.y, pose)
            return false
        }
    }

    /// Everything a person does to set up the case. `sloppy` is how many degrees off their poses are.
    static func setup(sloppy: Double, dice: inout Dice, stage: @escaping () -> Pipeline.CaseStage, talk: Bool = false, humming: Bool = false) -> [Move] {
        func off() -> Quat { Quat.about(dice.bells(), degrees: dice.range(0, 1) * sloppy) }
        let facing = off(), table = Quat.about(Vec(0, 1, 0), degrees: dice.range(-25, 25)) * onBack * off()
        func past(_ step: CaseCalibrator.Step) -> () -> Bool { { stage() != .calibrating(step) } }
        func say(_ s: String) -> [Move] { talk ? [.say(s)] : [] }
        var list = say("1 of 4   Lay it on its back") + [.wait(0.5), .turn(table, over: 1.1), .onTable(true, humming), .until(5, "the case lying down", past(.setDown)), .wait(0.35), .onTable(false, false)]
        list += say("2 of 4   Hold it upright") + [.wait(0.2), .turn(facing, over: 1.0), .until(5, "the case held up", past(.pickUp)), .wait(0.35)]
        list += say("3 of 4   Turn it to the right") + [.turn(Quat.about(Vec(0, 1, 0), degrees: -42) * facing, over: 0.8), .until(4, "the turn", past(.turnRight)), .wait(0.3)]
        list += say("4 of 4   Tap the front three times") + [.turn(facing, over: 0.8), .wait(0.6)]
        // A person sees the count, and taps again if one wasn't heard.
        let ready = { stage() == .live }
        for _ in 0..<8 { list += [.tapUnless(ready, dice.range(0.6, 1.1)), .waitUnless(ready, dice.range(0.9, 1.1))] }
        return list + [.until(4, "the taps to be learned") { stage() == .live }]
    }
}

/// The pretend hand and case wired to the real pipeline, on a clock of its own. Used by the tests and the video.
final class Rehearsal {
    struct Click { let t: Double, button: CursorDriver.Button, at: CGPoint }

    let feed = SceneFeed(), pipeline: Pipeline, pod: VirtualCase
    var hand: Performer
    private(set) var time = 1000.0
    private(set) var clicks: [Click] = [], events: [(type: CGEventType, at: CGPoint)] = []
    private(set) var frame: CaseFrame?, grip: Vec?, tapsMade = 0
    private(set) var budsOut = false
    private var dice: Dice, nextTick = 1000.0, nextBud = 1000.0
    private var lastHead: Quat?, late: [(due: Double, sample: BudSample)] = []

    var pointer: CGPoint { pipeline.queue.sync { pipeline.cursor.position } }
    var stage: Pipeline.CaseStage { pipeline.queue.sync { pipeline.report.stage } }

    init(build: VirtualCase.Build = .likePro3, seed: Int, settings: PointerSettings = PointerSettings()) {
        dice = Dice(seed)
        pipeline = Pipeline(feed: feed)
        pod = VirtualCase(build: build, dice: Dice(seed + 7001))
        hand = Performer(moves: [], start: Quat.about(Vec(1, 0, 0), degrees: -20), dice: Dice(seed + 9001))
        clock = { [unowned self] in time }
        hand.laser = settings.style == .laser; hand.speed = settings.speed
        pipeline.cursor.record = { [unowned self] type, at in
            events.append((type, at))
            if type == .leftMouseDown { clicks.append(Click(t: time, button: .left, at: at)) }
            if type == .rightMouseDown { clicks.append(Click(t: time, button: .right, at: at)) }
        }
        pipeline.onFrame = { [unowned self] in frame = $0 }
        pipeline.onGrip = { [unowned self] in grip = $0 }
        hand.pointer = { [unowned self] in pipeline.cursor.position }
        hand.onTap = { [unowned self] t, back, size in
            tapsMade += 1
            if budsOut { pipeline.click(back ? .right : .left) } else { pod.tap(at: t, back: back, size: size) }
        }
        pipeline.apply(settings)
        pipeline.setPointing(true)
    }
    deinit { clock = { ProcessInfo.processInfo.systemUptime } }

    /// Connects the case with the lid shut and works through the setup.
    func setUp(sloppy: Double = 2, talk: Bool = false, humming: Bool = false) {
        connect()
        hand.add(Performer.setup(sloppy: sloppy, dice: &dice, stage: { [unowned self] in stage }, talk: talk, humming: humming))
    }
    func connect(saved: CaseFrame? = nil, offset: Vec? = nil) {
        budsOut = false
        pipeline.beginCase(); pipeline.lidDidClose(frame: saved, offset: offset)
    }
    func takeBudsOut(lateral: Vec = Vec(1, 0, 0)) {
        pipeline.endCase(); pipeline.beginBuds(lateral: lateral); budsOut = true; lastHead = nil; nextBud = time
    }

    /// One sample, 5 ms.
    func step() {
        time += VirtualCase.period
        let pose = hand.step(time, dt: VirtualCase.period)
        var rows: [[Double]] = [], samples: [BudSample] = []
        if budsOut {
            if time >= nextBud { nextBud += 0.02; head(pose) }
            while let first = late.first, first.due <= time { samples.append(first.sample); late.removeFirst() }
        } else {
            pod.sample(t: time, pose: pose)
            rows = pod.arrivals(by: time)
        }
        pipeline.queue.sync {
            if !rows.isEmpty { pipeline.caseRows(rows) }
            for s in samples { pipeline.budSample(s) }
            while nextTick <= time { pipeline.cursor.tick(); nextTick += 1.0 / 120 }
        }
    }

    /// Earbuds in the ears of a turning head, as Core Motion reports them. The headphone's axes are +X right, +Y ahead, +Z up.
    private func head(_ pose: Quat) {
        let worn = Quat.about(Vec(1, 0, 0), degrees: -90)
        var turn = ((lastHead ?? pose).inverse * pose).normalized
        lastHead = pose
        if turn.real < 0 { turn = Quat(vector: -turn.vector) }
        let half = simd_length(turn.imag), rate = half > 1e-12 ? turn.imag / half * (2 * atan2(half, turn.real) / 0.02) : .zero
        let attitude = (pose * worn).normalized
        late.append((time + dice.range(0.03, 0.045), BudSample(t: time, rate: worn.inverse.act(rate) + dice.bells() * 0.004, up: attitude.inverse.act(Vec(0, 1, 0)), attitude: attitude)))
    }

    /// Runs the hand's list to the end, calling `every` after each sample.
    @discardableResult
    func play(limit: Double = 240, every: (() -> Void)? = nil) -> Self {
        let end = time + limit
        while !hand.done, time < end { step(); every?() }
        return self
    }
}

/// The simulation inside the app: the same pretend case, in real time, moving the 3D model but not the pointer.
final class LiveSimulation {
    private let pipeline: Pipeline
    private let pod: VirtualCase
    private let hand: Performer
    private var timer: DispatchSourceTimer?, time = 0.0

    init(pipeline: Pipeline) {
        self.pipeline = pipeline
        var dice = Dice(5)
        pod = VirtualCase(build: .likePro3, dice: Dice(6))
        let pod = pod
        hand = Performer(moves: Performer.setup(sloppy: 2, dice: &dice, stage: { pipeline.report.stage }), start: Quat.about(Vec(1, 0, 0), degrees: -20), dice: Dice(7))
        hand.onTap = { t, back, size in pod.tap(at: t, back: back, size: size) }
    }
    func start() {
        pipeline.beginCase(); pipeline.lidDidClose(frame: nil, offset: nil)
        let t = DispatchSource.makeTimerSource(flags: .strict, queue: pipeline.queue)
        t.schedule(deadline: .now(), repeating: .milliseconds(5), leeway: .microseconds(500))
        t.setEventHandler { [weak self] in self?.advance() }
        pipeline.queue.async { [self] in time = clock() }
        t.resume(); timer = t
    }
    func stop() { timer?.cancel(); timer = nil }

    private func advance() {
        let now = clock()
        if now - time > 0.25 { time = now }       // the Mac slept
        while time + VirtualCase.period <= now {
            time += VirtualCase.period
            if hand.done { hand.add([.tumble(7), .wait(0.6), .tap(0.8), .wait(0.9), .tap(0.8), .wait(0.9), .backTap(1.1), .wait(0.9)]) }
            pod.sample(t: time, pose: hand.step(time, dt: VirtualCase.period))
        }
        let rows = pod.arrivals(by: now)
        if !rows.isEmpty { pipeline.caseRows(rows) }
    }
}
