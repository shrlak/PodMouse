import CoreGraphics
import Foundation
import simd

/// `PodMouse --self-test Tests/TapFixtures.csv`. Nothing here touches the pointer, the sound or Bluetooth.
enum SelfTest {
    private static var failed = 0, ran = 0
    private static func check(_ name: String, _ good: Bool, _ detail: String = "") {
        ran += 1; if !good { failed += 1 }
        print("\(good ? "ok  " : "FAIL") \(name)\(detail.isEmpty ? "" : "  (\(detail))")")
    }
    private static func f(_ v: Double, _ places: Int = 1) -> String { String(format: "%.\(places)f", v) }

    static func run(fixtures path: String?) -> Int32 {
        rules()
        setup()
        hummingTable()
        realism()
        steering()
        precision()
        picture()
        earbuds()
        extras()
        if let path { recordings(URL(fileURLWithPath: path)) } else { print("skip recordings (no file given)") }
        runPoseChecks(); runAudioOutputPolicyChecks()
        print(failed == 0 ? "All \(ran) checks passed." : "\(failed) of \(ran) checks failed.")
        return failed == 0 ? 0 : 1
    }

    // MARK: Small rules

    private static func rules() {
        let b = Battery(rows: [[2, 84, 1], [4, 86, 2], [8, 62, 2]])
        check("battery levels", b?.right == 84 && b?.left == 86 && b?.podCase == 62 && b?.charging == ["R"])
        check("a missing earbud has no level", Battery(rows: [[2, 0, 4], [4, 50, 2]])?.right == nil)
        check("no battery report", Battery(rows: nil) == nil && Battery(rows: [[8, 0, 4]]) == nil)
        let json = #"{"SPBluetoothDataType":[{"device_connected":[{"My AirPods":{"device_address":"AA:BB:CC:DD:EE:FF","device_batteryLevelLeft":"91%","device_batteryLevelRight":"90%","device_batteryLevelCase":"40%"}}]}]}"#
        let s = Battery(system: Data(json.utf8), address: "aa:bb:cc:dd:ee:ff")
        check("battery levels from macOS", s?.left == 91 && s?.right == 90 && s?.podCase == 40)
        check("lid closing", CaseSource.lidClosed([(0, 2, 2), (0.2, 2, 2)]) && !CaseSource.lidClosed([(0, 2, 2)]) && CaseSource.lidClosed([(0, 2, 2), (4, 3, 3)])
              && !CaseSource.lidClosed([(0, 2, 2), (0.2, 2, 2), (3, 2, 2), (3.2, 2, 2)]))
        // Turning right and tipping back, in five different grips.
        var mapper = PointerMapper(), good = true
        for grip in [Quat.identity, .about(Vec(1, 0, 0), degrees: -80), .about(Vec(1, 0, 0), degrees: 50), .about(Vec(0, 0, 1), degrees: 35), .about(Vec(0, 1, 0), degrees: 160)] {
            mapper.reset()
            let up = grip.inverse.act(Vec(0, 1, 0))
            var across = SIMD2<Double>.zero, along = across
            for _ in 0..<100 { across += mapper.feed(rate: up * -0.6, up: up, lateral: Vec(1, 0, 0), dt: 0.005) }
            mapper.reset()
            let right = mapper.levelRight(lateral: Vec(1, 0, 0), up: up)
            for _ in 0..<100 { along += mapper.feed(rate: right * 0.6, up: up, lateral: Vec(1, 0, 0), dt: 0.005) }
            good = good && across.x > 100 && abs(across.y) < 1 && along.y < -100 && abs(along.x) < 1
        }
        check("right goes right and up goes up, in any grip", good)
    }

    // MARK: Setting up any case

    private static func setup() {
        var dice = Dice(11), worst = 0.0, worstBias = 0.0, worstTap = 0.0, signs = 0, finished = 0, taps = 0
        let count = 30
        for seed in 0..<count {
            let build = seed == 0 ? .likePro3 : VirtualCase.Build.random(&dice)
            let r = Rehearsal(build: build, seed: seed)
            r.setUp(sloppy: 0); r.play(limit: 40)
            guard r.stage == .live, let frame = r.frame else { print("     sensor \(seed): \(r.hand.failures.joined(separator: "; "))"); continue }
            finished += 1; taps += r.tapsMade
            if frame.upSign == build.upSign { signs += 1 }
            for (found, axis) in [(frame.x, Vec(1, 0, 0)), (frame.y, Vec(0, 1, 0)), (frame.z, Vec(0, 0, 1))] { worst = max(worst, degreesBetween(found, build.mount.act(axis))) }
            worstTap = max(worstTap, degreesBetween(frame.tap, build.mount.act(Vec(0, 0, -build.upSign))))
            if let o = r.pipeline.queue.sync(execute: { r.pipeline.report.offset }) { worstBias = max(worstBias, simd_length(Vec(o[0], o[1], o[2]) - r.pod.offsetNow)) } else { worstBias = 99 }
        }
        check("setup finishes for \(count) random sensor mountings", finished == count, "\(finished), with \(f(Double(taps) / Double(max(1, finished)))) taps each")
        check("which way is up is always settled", signs == count, "\(signs) of \(count)")
        check("the case’s axes are found", worst < 3, "at most \(f(worst))° off")
        check("the tap’s direction is found", worstTap < 20, "at most \(f(worstTap))° off")
        check("the gyroscope’s resting offset is found", worstBias < 0.4, "at most \(f(worstBias, 2))°/s off")
    }

    /// A table that never quite rests must not hold up the setup.
    private static func hummingTable() {
        let r = Rehearsal(seed: 55); r.setUp(humming: true); r.play(limit: 40)
        check("setup finishes on a table that hums", r.stage == .live && r.hand.failures.isEmpty, r.hand.failures.joined(separator: "; "))
    }

    /// The pretend hand must be as rough as the real one, or good results mean nothing.
    private static func realism() {
        // How far the accelerometer strays from 1 g in the recording of someone pointing, by turning speed.
        let real = [(2.0, 10.0, 0.0235), (10, 30, 0.064), (30, 60, 0.112), (60, 120, 0.108), (120, 1000, 0.159)]
        let r = Rehearsal(seed: 77); r.setUp(sloppy: 3); r.play(limit: 40)
        r.hand.add(targets.flatMap { [.aim($0, radius: 26), .wait(0.3)] } + [.tumble(10), .wait(0.5)]); r.play()
        var words: [String] = [], good = true
        for (low, high, sd) in real {
            let here = r.pod.strays.filter { $0.speed >= low && $0.speed < high }.map(\.off)
            guard here.count > 40 else { continue }
            let mean = here.reduce(0, +) / Double(here.count), spread = (here.reduce(0) { $0 + ($1 - mean) * ($1 - mean) } / Double(here.count)).squareRoot()
            words.append("\(f(spread, 3)) for \(f(sd, 3))"); good = good && spread > sd * 0.6 && spread < sd * 2
        }
        check("the pretend hand jolts the case like the recorded one", good, words.joined(separator: ", ") + " g, slow to fast")
    }

    // MARK: Pointing and clicking with a closed case

    static let targets = [CGPoint(x: 1300, y: 300), CGPoint(x: 320, y: 820), CGPoint(x: 900, y: 560), CGPoint(x: 1500, y: 900), CGPoint(x: 240, y: 200),
                          CGPoint(x: 1100, y: 760), CGPoint(x: 700, y: 260), CGPoint(x: 1450, y: 520)]

    private static func steering() {
        for (name, change) in [("mouse", { _ in }), ("laser", { $0.style = .laser }), ("fast", { $0.speed = 1.6 })] as [(String, (inout PointerSettings) -> Void)] {
            var settings = PointerSettings(); change(&settings)
            var dice = Dice(23), hits = 0, extra = 0, wanted = 0, times: [Double] = [], worst = 0.0, problems: [String] = [], taps = 0, backs = 0
            for seed in 0..<5 {
                let r = Rehearsal(build: seed == 0 ? .likePro3 : .random(&dice), seed: 100 + seed, settings: settings)
                r.setUp(sloppy: 6); r.play(limit: 40)
                let before = r.clicks.count
                var moves: [Performer.Move] = []
                let started = r.tapsMade
                for (i, p) in targets.enumerated() {
                    // A tap that falls into a radio dropout never arrives. A person sees nothing happen, aims and taps again.
                    let heard = { r.clicks.count > before + i }
                    moves += [.aim(p, radius: 26), .wait(0.16), .tap(dice.range(0.55, 1.2)), .waitUnless(heard, 0.6)]
                    for _ in 0..<3 { moves += [.aimUnless(heard, p, radius: 26), .tapUnless(heard, dice.range(0.7, 1.2)), .waitUnless(heard, 0.6)] }
                    moves.append(.wait(0.35))
                }
                moves += [.backTap(1.1), .wait(0.6)]
                r.hand.add(moves); r.play(limit: 120)
                taps += r.tapsMade - started - 1
                let made = Array(r.clicks.dropFirst(before)), left = made.filter { $0.button == .left }, right = made.filter { $0.button == .right }
                wanted += targets.count
                for (i, p) in targets.enumerated() where left.indices.contains(i) {
                    let miss = hypot(left[i].at.x - p.x, left[i].at.y - p.y); worst = max(worst, miss)
                    if miss <= 26 { hits += 1 }
                }
                if right.count >= 1 { backs += 1 }
                extra += max(0, left.count - targets.count) + max(0, right.count - 1)
                times += r.hand.aimTimes; problems += r.hand.failures
            }
            check("\(name): every target is reached and clicked", hits == wanted && problems.isEmpty, "\(hits) of \(wanted), \(f(times.reduce(0, +) / Double(max(1, times.count)), 2)) s to reach one, at most \(f(worst)) points off\(problems.isEmpty ? "" : ", " + problems.joined(separator: "; "))")
            check("\(name): taps are heard the first time", Double(wanted) / Double(taps) > 0.88, "\(wanted) clicks from \(taps) taps, \(backs) of 5 back taps")
            check("\(name): no clicks nobody made", extra == 0, "\(extra)")
        }
        // Held as still as a hand can, the pointer should stay put.
        let r = Rehearsal(seed: 301)
        r.setUp(); r.play(limit: 40)
        r.hand.add([.aim(CGPoint(x: 860, y: 560), radius: 26), .wait(0.4)]); r.play()
        let start = r.pointer; var far = 0.0, quick = 0.0, previous = start
        r.hand.add([.wait(10)])
        r.play { let p = r.pointer; far = max(far, hypot(p.x - start.x, p.y - start.y)); quick = max(quick, hypot(p.x - previous.x, p.y - previous.y)); previous = p }
        check("a hand held still barely moves the pointer", far < 22 && quick < 2, "wanders \(f(far)) points in 10 s, never more than \(f(quick, 2)) at once")
        let clicks = r.clicks.count
        r.hand.add([.tumble(12), .turn(Performer.onBack, over: 0.35), .wait(0.4), .turn(.identity, over: 0.35), .wait(1)]); r.play()
        check("waving the case about doesn’t click", r.clicks.count == clicks, "\(r.clicks.count - clicks) clicks")
    }

    // MARK: How exact the pointer is

    private static func precision() {
        // A laser pointer should be where the case points, however long you've been pointing. The pretend hand knows the truth.
        var settings = PointerSettings(); settings.style = .laser
        var dice = Dice(61), off: [Double] = [], late: [Double] = []
        for seed in 0..<5 {
            let r = Rehearsal(build: seed == 0 ? .likePro3 : .random(&dice), seed: 700 + seed, settings: settings)
            r.setUp(sloppy: 4); r.play(limit: 40)
            r.hand.add([.aim(CGPoint(x: 860, y: 560), radius: 40), .wait(0.5)]); r.play()
            func aim() -> SIMD2<Double> { let front = r.pod.arrivedTruth.act(Vec(0, 0, -1)); return SIMD2(atan2(front.x, -front.z), asin(front.y)) * (180 / .pi) }
            let at = r.pointer, from = aim(), began = r.time
            var round: [Performer.Move] = []
            for i in 0..<14 { round += [.nudge(yaw: dice.range(-11, 11), pitch: dice.range(-7, 7), over: dice.range(0.35, 0.8)), .wait(i % 2 == 0 ? 0.3 : 0.9), .run {
                let turned = aim() - from, right = CGPoint(x: at.x + turned.x * 39.6, y: at.y - turned.y * 39.6)
                let miss = hypot(r.pointer.x - right.x, r.pointer.y - right.y); off.append(miss); if r.time - began > 12 { late.append(miss) }
            }] }
            r.hand.add(round); r.play()
        }
        off.sort(); let mean = off.reduce(0, +) / Double(off.count)
        check("the laser stays where the case points", mean < 60, "\(f(mean)) points off on average, \(f(off.last!)) at worst, \(f(late.reduce(0, +) / Double(max(1, late.count)))) after 12 s")

        // Small things: a window's close button is about 12 points across.
        var hits = 0, wanted = 0, misses: [Double] = [], times: [Double] = [], problems = 0
        for seed in 0..<4 {
            let r = Rehearsal(build: seed == 0 ? .likePro3 : .random(&dice), seed: 730 + seed)
            r.setUp(sloppy: 6); r.play(limit: 40)
            for p in targets {
                let before = r.clicks.count, heard = { r.clicks.count > before }
                r.hand.add([.aim(p, radius: 7), .tap(dice.range(0.6, 1.1)), .waitUnless(heard, 0.6)])
                for _ in 0..<3 { r.hand.add([.aimUnless(heard, p, radius: 7), .tapUnless(heard, dice.range(0.7, 1.1)), .waitUnless(heard, 0.6)]) }
                r.play(limit: 60); wanted += 1
                if r.clicks.count > before { let c = r.clicks[before].at, miss = hypot(c.x - p.x, c.y - p.y); misses.append(miss); if miss <= 7 { hits += 1 } }
                r.hand.add([.wait(0.35)]); r.play()
            }
            times += r.hand.aimTimes; problems += r.hand.failures.count
        }
        misses.sort()
        check("small targets, 14 points across", hits * 10 >= wanted * 6, "\(hits) of \(wanted) hit first time, \(f(misses[misses.count / 2])) points off typically, \(f(times.reduce(0, +) / Double(max(1, times.count)), 2)) s to reach one, \(problems) never reached")
    }

    // MARK: The 3D model follows the case

    private static func picture() {
        var dice = Dice(31), worst = 0.0, sum = 0.0, count = 0.0, jump = 0.0, seen: [Double] = [], tilts: [Double] = [], drift: [Double] = []
        for seed in 0..<4 {
            let r = Rehearsal(build: seed == 0 ? .likePro3 : .random(&dice), seed: 400 + seed)
            r.setUp(sloppy: 0); r.play(limit: 40)
            r.hand.add([.wait(0.5), .tumble(8), .wait(0.5), .tumble(14), .wait(1)])
            var reference: Quat?, shown = r.feed.read().orientation, level = Quat.identity, nextFrame = r.time, last = 0.0
            let stage = StageScene(feed: r.feed)
            r.play {
                // What is on the screen now, against how the case is held now. Any lag counts.
                while nextFrame <= r.time { stage.advance(to: nextFrame); nextFrame += 1.0 / 120 }
                if reference != nil { seen.append((level * r.pod.truth).normalized.degrees(to: stage.shown)) }
                let state = r.feed.read()
                guard state.live, state.orientation.vector != shown.vector else { return }
                jump = max(jump, shown.degrees(to: state.orientation)); shown = state.orientation
                // Which way is north can't be known, so compare from where the two first agreed.
                let gap = (state.orientation * r.pod.arrivedTruth.inverse).normalized
                guard let start = reference else {
                    reference = gap
                    let right = gap.act(Vec(1, 0, 0)); level = Quat(angle: atan2(-right.z, right.x), axis: Vec(0, 1, 0))
                    return
                }
                let off = start.degrees(to: gap)
                worst = max(worst, off); sum += off; count += 1
                tilts.append(degreesBetween(state.orientation.inverse.act(Vec(0, 1, 0)), r.pod.arrivedTruth.inverse.act(Vec(0, 1, 0)))); last = off
            }
            drift.append(last)
        }
        check("the 3D model matches the case", worst < 8 && sum / max(1, count) < 3, "\(f(sum / max(1, count)))° off on average, \(f(worst))° at worst, over 95 s of tumbling")
        seen.sort(); tilts.sort()
        print("     tilt \(f(tilts[tilts.count / 2], 2))° off typically, \(f(tilts[tilts.count * 95 / 100], 2))° for 95%; after each run \(drift.map { f($0, 1) }.joined(separator: ", "))° off")
        check("what is on screen matches the case at that moment", seen[seen.count / 2] < 12, "\(f(seen.reduce(0, +) / Double(seen.count)))° off on average, under \(f(seen[seen.count * 95 / 100]))° for 95% of the time, lag included")
        check("the 3D model moves without jumping", jump < 30, "at most \(f(jump))° between updates")

        // What reaches the screen, at 120 frames a second: how evenly it turns through bursts and dropouts.
        let r = Rehearsal(seed: 450)
        let stage = StageScene(feed: r.feed)
        r.setUp(sloppy: 0); r.play(limit: 40)
        r.hand.add([.wait(0.3), .tumble(10)])
        var next = r.time, turns: [Double] = [], last = stage.shown
        r.play { while next <= r.time { stage.advance(to: next); turns.append(last.degrees(to: stage.shown) * 120); last = stage.shown; next += 1.0 / 120 } }
        turns.removeFirst(min(60, turns.count))
        let shakes = zip(turns, turns.dropFirst()).map { abs($0 - $1) }.sorted()
        check("the 3D model glides", !shakes.isEmpty && shakes[Int(Double(shakes.count) * 0.95)] < 40, "turning speed changes by \(f(shakes.isEmpty ? 0 : shakes[shakes.count / 2]))°/s between frames typically, under \(f(shakes.isEmpty ? 0 : shakes[shakes.count * 95 / 100]))°/s for 95%")
    }

    // MARK: Earbuds out of the case

    private static func earbuds() {
        var hits = 0, wanted = 0, problems: [String] = []
        for seed in 0..<3 {
            let r = Rehearsal(seed: 500 + seed)
            r.takeBudsOut()
            var moves: [Performer.Move] = [.turn(.identity, over: 0.8), .wait(0.3)]
            for p in targets { moves += [.aim(p, radius: 32), .wait(0.12), .tap(1), .wait(0.3)] }
            r.hand.add(moves); r.play(limit: 120)
            wanted += targets.count
            for (p, c) in zip(targets, r.clicks) where hypot(c.at.x - p.x, c.at.y - p.y) <= 32 { hits += 1 }
            problems += r.hand.failures
        }
        check("head pointing with stem clicks", hits == wanted && problems.isEmpty, "\(hits) of \(wanted)\(problems.isEmpty ? "" : ", " + problems.joined(separator: "; "))")

        // In a hand, sideways: learned from one tilt.
        let r = Rehearsal(seed: 520)
        r.takeBudsOut(); r.pipeline.learnGrip()
        r.hand.add([.turn(.identity, over: 0.8), .wait(0.2), .turn(.about(Vec(1, 0, 0), degrees: 32), over: 0.8), .wait(0.2)]); r.play()
        check("a grip is learned from one tilt", r.grip.map { degreesBetween($0, Vec(1, 0, 0)) < 12 } ?? false, r.grip.map { "\(f(degreesBetween($0, Vec(1, 0, 0))))° off" } ?? "nothing learned")
    }

    // MARK: The rest

    private static func extras() {
        var still = PointerSettings(); still.holdStillClicks = true; still.holdStillTime = 0.8
        let a = Rehearsal(seed: 601, settings: still)
        a.setUp(); a.play(limit: 40)
        let before = a.clicks.count
        a.hand.add([.aim(CGPoint(x: 1200, y: 700), radius: 26), .wait(2.2)]); a.play()
        check("holding still clicks once", a.clicks.count - before == 1, "\(a.clicks.count - before)")

        let b = Rehearsal(seed: 602)
        b.setUp(); b.play(limit: 40)
        b.hand.add([.aim(CGPoint(x: 400, y: 400), radius: 26), .run { b.pipeline.toggleDrag() }, .aim(CGPoint(x: 900, y: 700), radius: 26), .tap(0.8), .wait(0.5)])
        let mark = b.events.count; b.play()
        let kinds = b.events.dropFirst(mark).map(\.type)
        check("dragging presses, moves and lets go", kinds.filter { $0 == .leftMouseDown }.count == 1 && kinds.filter { $0 == .leftMouseDragged }.count > 20 && kinds.filter { $0 == .leftMouseUp }.count == 1)
        b.pipeline.toggleScroll()
        let from = b.events.count
        b.hand.add([.turn(.about(Vec(1, 0, 0), degrees: 25), over: 0.8), .wait(0.4)]); b.play()
        let scrolled = b.events.dropFirst(from).filter { $0.type == .scrollWheel }
        check("scrolling scrolls and leaves the pointer", scrolled.count > 10 && !b.events.dropFirst(from + 8).contains { $0.type == .mouseMoved })

        // The next day: saved calibration, so holding it up is all it takes.
        let c = Rehearsal(seed: 603)
        c.setUp(); c.play(limit: 40)
        if let frame = c.frame {
            c.connect(saved: frame, offset: Vec(0.6, -0.4, 0.3))
            let start = c.time
            c.hand.add([.turn(Performer.onBack, over: 0.4), .wait(1), .turn(.identity, over: 0.7), .until(3, "pointing to resume") { c.stage == .live }]); c.play()
            check("a saved case is ready once held up", c.stage == .live && c.hand.failures.isEmpty, "\(f(c.time - start - 1.4)) s after picking it up")
            check("the other way up is a mirror image", degreesBetween(frame.mirrored.mirrored.y, frame.y) < 0.001 && frame.mirrored.upSign == -frame.upSign)
        } else { check("a saved case is ready once held up", false, "setup failed") }
    }

    // MARK: Real recordings from a real case

    /// Someone really pointing with a real case, delivered late and in bursts, against what the screen shows meanwhile.
    private static func replay(_ url: URL) throws {
        guard let segment = try loadClosedCaseTapFixtures(url).first(where: { $0.name == "pointing" }) else { return }
        let rows = segment.rows.sorted { $0[2] < $1[2] }
        let calm = rows.filter { $0[1] == 11 }.map { Vec($0[4], $0[5], $0[6]) * 1e-5 }.filter { abs(simd_length($0) - 1) < 0.02 }
        // They held it their own way, so call whatever was up the lid. It makes no difference to how well the picture keeps up.
        let held = simd_normalize(calm.reduce(.zero, +)), side = simd_cross(held, abs(held.x) < 0.7 ? Vec(1, 0, 0) : Vec(0, 1, 0))
        guard let frame = CaseFrame(lying: side, upright: held, upSign: 1) else { check("the recording can be replayed", false); return }
        let pipeline = Pipeline(feed: SceneFeed()), stage = StageScene(feed: pipeline.feed), start = rows[0][2] * 1e-6
        var now = start, dice = Dice(91), packet: [[Double]] = [], sent: [(due: Double, rows: [[Double]])] = []
        clock = { now }; defer { clock = { ProcessInfo.processInfo.systemUptime } }
        pipeline.lidDidClose(frame: frame, offset: Vec(0.5, 0.75, -0.2))
        for row in rows {
            packet.append(row)
            if packet.count >= 8 { let t = row[2] * 1e-6; sent.append((max(sent.last?.due ?? 0, t + dice.range(0.012, 0.030)), packet)); packet = [] }
        }
        var known: [(t: Double, q: Quat)] = [], seen: [(t: Double, q: Quat)] = [], next = start
        for burst in sent {
            while next < burst.due { now = next; stage.advance(to: next); if known.count > 1 { seen.append((next, stage.shown)) }; next += 1.0 / 120 }
            now = burst.due
            pipeline.queue.sync { pipeline.caseRows(burst.rows) }
            let state = pipeline.feed.read()
            if state.live, pipeline.queue.sync(execute: { pipeline.report.stage }) == .live { known.append((burst.rows.last { $0[1] == 12 }![2] * 1e-6, state.orientation)) } else { known = []; seen = [] }
        }
        var off: [Double] = [], i = 0
        for s in seen.dropFirst(60) {
            while i + 1 < known.count, known[i + 1].t < s.t { i += 1 }
            guard i + 1 < known.count, known[i].t <= s.t, known[i + 1].t - known[i].t < 0.045 else { continue }
            let k = (s.t - known[i].t) / (known[i + 1].t - known[i].t)
            // Only while it turns: at rest anything looks right.
            guard known[i].q.degrees(to: known[i + 1].q) / (known[i + 1].t - known[i].t) > 20 else { continue }
            off.append(simd_slerp(known[i].q, known[i + 1].q, k).degrees(to: s.q))
        }
        let turns = zip(seen, seen.dropFirst()).map { $0.q.degrees(to: $1.q) * 120 }, shakes = zip(turns, turns.dropFirst()).map { abs($0 - $1) }.sorted()
        off.sort()
        check("recorded pointing: the screen keeps up", off.count > 500 && off.reduce(0, +) / Double(max(1, off.count)) < 3,
              off.isEmpty ? "never went live" : "\(f(off.reduce(0, +) / Double(off.count)))° off on average while turning, under \(f(off[off.count * 95 / 100]))° for 95%; speed changes by \(f(shakes[shakes.count / 2]))°/s between frames, \(off.count) frames")
    }

    private static func recordings(_ url: URL) {
        do {
            try runClosedCaseTapChecks(fixtures: url)
            check("the tap detector on recorded taps", true)
            var backs = 0, seconds = 0.0, off: [Double] = []
            for segment in try loadClosedCaseTapFixtures(url) where ["held", "pointing", "lidclose"].contains(segment.name) {
                var back = BackTapDetector(), front = ClosedCaseTapDetector(), filter = OrientationFilter(), accel = Vec.zero, accelAt = 0.0, restSince = Double.infinity
                back.front = ClosedCaseTapDetector.tapDirection
                let rows = segment.rows.sorted { $0[2] < $1[2] }
                seconds += (rows.last![2] - rows.first![2]) * 1e-6
                for row in rows {
                    let t = row[2] * 1e-6, v = Vec(row[4], row[5], row[6]) * 1e-5
                    for case .tap in front.feed(service: Int(row[1]), stamp: row[2], x: row[4], y: row[5], z: row[6]) { back.frontTapped(at: t) }
                    if row[1] == 11 {
                        accel = v; accelAt = t
                        if segment.name != "lidclose", back.feed(t: t, accel: v) { backs += 1 }
                        continue
                    }
                    back.turned(t: t, rate: v)
                    guard abs(t - accelAt) < 0.1, let step = filter.feed(t: t, gyro: v, accel: accel) else { continue }
                    // Once the case has rested for a quarter of a second, gravity shows how far off the picture's tilt is.
                    // The first two seconds don't count: a recording starts in the middle of a throw.
                    if simd_length(step.rate) > 0.17 || abs(simd_length(accel) - 1) > 0.03 { restSince = .infinity } else { restSince = min(restSince, t) }
                    if t - restSince > 0.25, t - rows[0][2] * 1e-6 > 2 { off.append(degreesBetween(step.up, accel)) }
                }
            }
            check("no back taps heard where there were none", backs == 0, "\(backs) in \(f(seconds)) s of real motion and front taps")
            try replay(url)
            off.sort()
            check("tilt on recorded motion", off.count > 3000 && off[off.count * 95 / 100] < 2.5 && off.last! < 6, "\(f(off[off.count / 2]))° off typically, \(f(off.last!))° at worst, \(off.count) moments compared")
        } catch { check("recordings", false, "\(error.localizedDescription)") }
    }
}
