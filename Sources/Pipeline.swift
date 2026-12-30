import Foundation
import simd

/// One reading from earbuds out of the case. Axes are the headphone's own: +X right, +Z up when worn.
struct BudSample {
    var t: Double
    var rate: Vec        // radians per second
    var up: Vec          // unit vector
    var attitude: Quat   // earbud to world, world +Y up
}

/// Everything between a sensor reading and the pointer. All of it runs on `queue`.
final class Pipeline {
    enum CaseStage: Equatable { case waiting, calibrating(CaseCalibrator.Step), holdUp, live }
    struct Report {
        var stage = CaseStage.waiting
        var progress = 0.0, tapsHeard = 0, tapTooSoft = false
        var gripLearning = false
        var rate = 0.0, delay = 0.0
        var lastSample = 0.0
        var offset: [Double]?
    }

    let queue = DispatchQueue(label: "podmouse.motion", qos: .userInteractive)
    let cursor = CursorDriver()
    let feed: SceneFeed
    var onReport: ((Report) -> Void)?
    var onFrame: ((CaseFrame) -> Void)?
    var onOffset: ((Vec) -> Void)?
    /// Jolts that didn't count as a tap, and why.
    var onIgnored: (([String]) -> Void)?

    private var settings = PointerSettings()
    private var pointing = false             // the person has the pointer switched on
    private(set) var report = Report()       // read it on `queue`
    private var reportedAt = 0.0
    private var counted = 0, countedSince = 0.0
    private var timer: DispatchSourceTimer?

    // In the case
    private var filter = OrientationFilter()
    private var frame: CaseFrame?
    private var calibrator: CaseCalibrator?
    private var accel: (t: Double, v: Vec)?
    private var mapper = PointerMapper()
    private var tap = ClosedCaseTapDetector(), backTap = BackTapDetector()
    private var upSince: Double?, lidClosed = false
    private var savedMeasures = 0
    private var skipTapLesson = false

    // Out of the case
    private var budLateral = Vec(1, 0, 0)
    private var budYaw: Double?
    private var grip: GripLearner?
    private var lastBud: BudSample?
    private var budLive = false

    init(feed: SceneFeed) { self.feed = feed }

    // MARK: Controls, callable from anywhere

    func apply(_ new: PointerSettings) {
        queue.async { [self] in settings = new; mapper.settings = new; cursor.settings = new }
    }
    func setPointing(_ on: Bool) {
        queue.async { [self] in pointing = on; refreshPointing() }
    }
    func recentre() {
        queue.async { [self] in
            cursor.centre(); mapper.reset(); budYaw = nil
            feed.forget()
            if report.stage == .live { faceForward() }
        }
    }
    func toggleScroll() { queue.async { [self] in cursor.toggleScroll() } }
    func toggleDrag() { queue.async { [self] in cursor.toggleDrag() } }
    func click(_ button: CursorDriver.Button) { queue.async { [self] in cursor.click(button) } }
    func skipTaps() { queue.async { [self] in calibrator?.skipTaps(); finishCalibration() } }

    // MARK: The case

    /// A new connection to the closed case. With a saved frame it only needs holding up.
    func beginCase() {
        queue.async { [self] in
            frame = nil
            filter = OrientationFilter()
            calibrator = nil; accel = nil; upSince = nil; lidClosed = false; budLive = false
            savedMeasures = 0; mapper.reset(); resetTaps()
            set(.waiting); refreshPointing()
        }
    }
    /// `frame` and `offset` are what was saved for the earbud that is sending, if anything was.
    func lidDidClose(frame saved: CaseFrame?, offset: Vec?) {
        queue.async { [self] in
            guard !lidClosed else { return }
            lidClosed = true
            if let offset { filter.adopt(bias: offset) }
            guard let saved else { startCalibration(); return }
            frame = saved; filter.upSign = saved.upSign; resetTaps(); set(.holdUp)
        }
    }
    func recalibrate() {
        queue.async { [self] in
            guard lidClosed else { frame = nil; return }
            startCalibration()
        }
    }
    func swapSides() {
        queue.async { [self] in
            guard let old = frame else { return }
            frame = old.mirrored; filter.upSign = old.mirrored.upSign
            if let frame { onFrame?(frame) }
        }
    }
    func endCase() {
        queue.async { [self] in
            frame = nil; calibrator = nil; lidClosed = false
            set(.waiting); refreshPointing()
            feed.update { $0.live = false }
        }
    }

    private func startCalibration() {
        frame = nil; filter.upSign = 1; filter.restart()
        calibrator = CaseCalibrator(); resetTaps()
        feed.update { $0.live = false; $0.subject = .podCase }
        set(.calibrating(.setDown)); refreshPointing()
    }

    /// Rows as the helper sends them: sequence, service (11 accelerometer, 12 gyroscope), sensor
    /// microseconds, host uptime, then x, y, z in 1e-5 g or degrees per second.
    func caseRows(_ rows: [[Double]]) {
        for row in rows where row.count == 7 {
            let service = Int(row[1]), t = row[2] * 1e-6, v = Vec(row[4], row[5], row[6]) * 1e-5
            if service == 11 {
                accel = (t, v)
                if report.stage == .live { taps(row, t: t, accel: v) }
                else { calibrator?.feedTap(service: 11, stamp: row[2], x: row[4], y: row[5], z: row[6]) }
                if calibrator?.step == .done { finishCalibration() }
                continue
            }
            guard service == 12 else { continue }
            backTap.turned(t: t, rate: v)
            if report.stage == .live { taps(row, t: t, accel: nil) }
            else { calibrator?.feedTap(service: 12, stamp: row[2], x: row[4], y: row[5], z: row[6]) }
            guard let accel, abs(t - accel.t) < 0.1 else { continue }
            count(host: row[3])
            guard let step = filter.feed(t: t, gyro: v, accel: accel.v) else { continue }
            follow(step, gyro: v, accel: accel.v)
        }
        if filter.measured > savedMeasures, let offset = filter.bias { savedMeasures = filter.measured; onOffset?(offset) }
        publish()
    }

    private func follow(_ step: OrientationFilter.Step, gyro: Vec, accel: Vec) {
        switch report.stage {
        case .waiting: break
        case .calibrating(let before):
            calibrator?.feed(motion: step, gyro: gyro, accel: accel)
            guard let calibrator else { return }
            report.progress = calibrator.progress; report.tapsHeard = calibrator.tapsHeard; report.tapTooSoft = calibrator.tapTooSoft
            if before == .setDown, calibrator.step == .pickUp, let offset = calibrator.restingGyro { filter.rested(bias: offset) }
            if calibrator.step != before, calibrator.step != .done { set(.calibrating(calibrator.step)) }
            if calibrator.step == .done { finishCalibration() }
        case .holdUp:
            guard let frame else { return }
            let up = frame.toCase(step.up)
            let ready = up.y > 0.64 && simd_length(step.rate) * 180 / .pi < 25
            if !ready { upSince = nil } else if upSince == nil { upSince = step.t }
            report.progress = upSince.map { min(1, (step.t - $0) / 0.35) } ?? 0
            showCase(frame, step)
            if report.progress >= 1 { goLive() }
        case .live:
            guard let frame else { return }
            let move = mapper.feed(rate: frame.toCase(step.rate), up: frame.toCase(step.up), lateral: Vec(1, 0, 0), dt: step.dt)
            if pointing { cursor.move(by: move, at: step.t) }
            showCase(frame, step)
        }
    }

    private func finishCalibration() {
        guard case .calibrating = report.stage, let done = calibrator, done.step == .done, let found = done.frame else { return }
        frame = found; calibrator = nil
        filter.upSign = found.upSign
        onFrame?(found)
        goLive()
    }

    private func goLive() {
        mapper.reset(); resetTaps(); upSince = nil
        set(.live); faceForward(); feed.forget(); refreshPointing()
    }

    private func resetTaps() {
        _ = tap.reset()
        tap.direction = frame?.tap ?? ClosedCaseTapDetector.tapDirection
        backTap = BackTapDetector(); backTap.front = tap.direction
    }

    /// Turns the picture so the case's left-to-right axis runs along the screen.
    private func faceForward() {
        guard let frame, filter.started else { return }
        let right = filter.attitude.act(frame.x)
        filter.turnWorld(degrees: atan2(right.z, right.x) * 180 / .pi)
    }

    private func showCase(_ frame: CaseFrame, _ step: OrientationFilter.Step) {
        let turn = (filter.attitude * frame.sensorToCase.inverse).normalized
        feed.update { $0.subject = .podCase; $0.live = true; $0.orientation = turn }
        feed.follow(turn, turning: frame.toCase(step.rate), at: step.t)
    }

    private func taps(_ row: [Double], t: Double, accel: Vec?) {
        if let accel, settings.backTapRightClicks, backTap.feed(t: t, accel: accel) {
            cursor.hold(from: t - 0.05)
            press(.right); cursor.release()
        }
        for event in tap.feed(service: Int(row[1]), stamp: row[2], x: row[4], y: row[5], z: row[6]) {
            switch event {
            case .release: cursor.release()
            case .tap(let since, _, _):
                guard !backTap.blocksFront(at: t) else { continue }
                backTap.frontTapped(at: t)
                cursor.hold(from: since)
                press(.left)
            }
        }
        if !tap.ignored.isEmpty { onIgnored?(tap.ignored); tap.ignored = [] }
    }

    private func press(_ button: CursorDriver.Button) {
        let now = clock()
        feed.update { if button == .left { $0.frontPulse = now } else { $0.backPulse = now } }
        if pointing { cursor.click(button) }
    }

    // MARK: Out of the case

    func beginBuds(lateral: Vec) {
        queue.async { [self] in
            budLateral = lateral; budYaw = nil; grip = nil; budLive = true; lastBud = nil
            mapper.reset(); refreshPointing()
        }
    }
    func endBuds() {
        queue.async { [self] in
            budLive = false; grip = nil; report.gripLearning = false; refreshPointing()
            feed.update { if $0.subject == .buds { $0.live = false } }
        }
    }
    func learnGrip() {
        queue.async { [self] in grip = GripLearner(); report.gripLearning = true; report.progress = 0; refreshPointing(); publish(force: true) }
    }
    func useWornGrip() {
        queue.async { [self] in grip = nil; budLateral = Vec(1, 0, 0); budYaw = nil; report.gripLearning = false; refreshPointing(); onGrip?(budLateral); publish(force: true) }
    }
    var onGrip: ((Vec) -> Void)?

    func budSample(_ s: BudSample) {
        guard budLive else { return }
        count(host: clock())
        let dt = lastBud.map { s.t - $0.t } ?? 0
        lastBud = s
        if dt > 0, dt < 0.25 {
            if grip != nil {
                grip!.feed(rate: s.rate, up: s.up, dt: dt)
                report.progress = grip!.progress
                if let found = grip!.lateral {
                    budLateral = found; budYaw = nil; grip = nil; report.gripLearning = false
                    onGrip?(found); mapper.reset(); refreshPointing(); publish(force: true)
                }
            } else {
                let move = mapper.feed(rate: s.rate, up: s.up, lateral: budLateral, dt: dt)
                if pointing { cursor.move(by: move, at: s.t) }
            }
        }
        // Seen from behind: the body's right stays on the right until it turns.
        let right = s.attitude.act(budLateral)
        if budYaw == nil { budYaw = atan2(right.z, right.x) * 180 / .pi }
        let level = Quat.about(Vec(0, 1, 0), degrees: budYaw ?? 0)
        let modelToBody = Self.wornModel(lateral: budLateral, up: s.up)
        let turn = (level * s.attitude * modelToBody).normalized
        feed.update { $0.subject = .buds; $0.live = grip == nil; $0.orientation = turn }
        feed.follow(turn, turning: modelToBody.inverse.act(s.rate), at: s.t)
        publish()
    }

    /// The model's axes in the headphone's: worn, that is +X right, +Z up, +Y forward. In a hand the
    /// lateral axis was learned instead, so build the rest around it.
    private static func wornModel(lateral: Vec, up: Vec) -> Quat {
        let worn = Vec(0, 0, 1)
        let base = abs(simd_dot(lateral, worn)) < 0.95 ? worn : Vec(0, 1, 0)
        let x = simd_normalize(lateral), y = simd_normalize(base - x * simd_dot(base, x)), z = simd_cross(x, y)
        return Quat(simd_double3x3(columns: (x, y, z))).normalized
    }

    // MARK: Bookkeeping

    private func refreshPointing() {
        let live = pointing && (report.stage == .live || (budLive && grip == nil))
        if live, !cursor.active { cursor.begin(); startTimer() }
        if !live, cursor.active { cursor.end() }
        if !live { timer?.cancel(); timer = nil }
    }
    private func startTimer() {
        guard timer == nil, cursor.record == nil else { return }
        let t = DispatchSource.makeTimerSource(flags: .strict, queue: queue)
        t.schedule(deadline: .now(), repeating: .microseconds(8333), leeway: .microseconds(500))
        t.setEventHandler { [weak self] in
            guard let self else { return }
            // Without fresh motion the pointer stays put rather than drifting to an old target.
            if clock() - report.lastSample < 0.6 { cursor.tick() }
        }
        t.resume(); timer = t
    }
    private func set(_ stage: CaseStage) {
        report.stage = stage; report.progress = 0
        if stage != .live { report.tapsHeard = 0; report.tapTooSoft = false }
        publish(force: true)
    }
    private func count(host: Double) {
        let now = clock()
        counted += 1; report.lastSample = now
        if host > 0 { report.delay += ((now - host) - report.delay) * 0.02 }
        if now - countedSince >= 1 { report.rate = Double(counted) / (now - countedSince); counted = 0; countedSince = now }
    }
    private func publish(force: Bool = false) {
        let now = clock()
        guard force || now - reportedAt > 0.05 else { return }
        reportedAt = now
        report.offset = filter.bias.map { [$0.x, $0.y, $0.z] }
        onReport?(report)
    }
}
