import AppKit
import CoreGraphics
import simd

enum PointerStyle: String, CaseIterable, Identifiable {
    case mouse, laser
    var id: String { rawValue }
    var title: String { self == .mouse ? "Mouse" : "Laser" }
}

struct PointerSettings: Equatable {
    var speed = 1.0            // 0.4 ... 2.5
    var smoothing = 0.4        // 0 ... 1
    var style = PointerStyle.mouse
    var backTapRightClicks = true
    var holdStillClicks = false
    var holdStillTime = 1.0
    var clickSound = true
}

/// Turns how fast something rotates into how far the pointer moves. It only needs to know which way
/// is up and which body axis runs left to right, so it works in any grip.
struct PointerMapper {
    var settings = PointerSettings()
    private var owed = SIMD2<Double>.zero      // degrees turned but not yet passed on
    private var right = Vec(1, 0, 0)

    mutating func reset() { owed = .zero }

    /// The left-to-right axis, levelled. Held from before if the body is on its side.
    mutating func levelRight(lateral: Vec, up: Vec) -> Vec {
        let level = lateral - up * simd_dot(lateral, up)
        let n = simd_length(level)
        if n > 0.25 { right = level / n }
        return right
    }

    /// Points to move on screen: +x right, +y down.
    mutating func feed(rate: Vec, up: Vec, lateral: Vec, dt: Double) -> SIMD2<Double> {
        guard dt > 0 else { return .zero }
        let across = levelRight(lateral: lateral, up: up)
        let raw = SIMD2(-simd_dot(rate, up), simd_dot(rate, across)) * (180 / .pi)
        // Slow aiming is filtered hard against hand tremor, fast sweeps hardly at all.
        let slowest = 7.5 - 6 * settings.smoothing
        let cutoff = min(30, slowest + 0.16 * simd_length(raw))
        // Turning is saved up and paid out, so none of it is lost when the filtering changes with speed.
        owed += raw * dt
        let paid = owed * (dt / (dt + 1 / (2 * .pi * cutoff))), smooth = paid / dt
        owed -= paid
        let speed = simd_length(smooth)
        guard speed > 1e-6 else { return .zero }
        let base = 36 * settings.speed
        let gain: Double
        switch settings.style {
        case .laser: gain = base * 1.1
        case .mouse:
            let quiet = 0.6 + 1.0 * settings.smoothing      // degrees per second lost to stillness
            let settle = speed * speed / (speed * speed + quiet * quiet)
            gain = base * settle * (0.55 + 1.2 * speed / (speed + 70))
        }
        return SIMD2(smooth.x, -smooth.y) * gain * dt
    }
}

/// Taps on the back of the case. A push on the back is a sharp drop along the front-tap direction
/// that springs straight back. The rule and its thresholds come from the MousePods findings
/// (Matteo Gaudioso, CC BY 4.0), measured at 200 Hz. The case must also be steady and the push straight
/// along that direction, or fast handling in the recordings would count.
struct BackTapDetector {
    var front = Vec(0, 0, -1)
    static let drop = 0.5, calm = 0.2, rebound = 0.4, spring = 0.018, quiet = 0.6
    static let steady = 60.0, straight = 0.9
    private var recent: [(t: Double, along: Double, v: Vec)] = [], turns: [(t: Double, speed: Double)] = []
    private var pending: (t: Double, bottom: Double, size: Double)?
    private(set) var lastBack = -Double.infinity
    private var lastFront = -Double.infinity

    mutating func frontTapped(at t: Double) { lastFront = t }
    func blocksFront(at t: Double) -> Bool { t - lastBack < Self.quiet }

    /// How fast the case turns, in degrees per second.
    mutating func turned(t: Double, rate: Vec) {
        turns.append((t, simd_length(rate)))
        while let first = turns.first, t - first.t > 0.2 || t < first.t { turns.removeFirst() }
    }

    mutating func feed(t: Double, accel: Vec) -> Bool {
        let along = simd_dot(accel, front)
        defer { recent.append((t, along, accel)); if recent.count > 4 { recent.removeFirst() } }
        guard let last = recent.last, t > last.t, t - last.t < 0.03 else { recent = []; pending = nil; return false }
        if let hit = pending {
            // The recorded taps last 15 to 20 ms, so the spring back may take a few samples.
            if along < hit.bottom { pending = (t, along, hit.size + hit.bottom - along); return false }
            if along - hit.bottom < hit.size * Self.rebound { if t - hit.t > Self.spring { pending = nil }; return false }
            pending = nil
            guard t - lastBack > 0.12 else { return false }
            lastBack = t
            return true
        }
        guard recent.count >= 3, t - lastFront > 0.3 else { return false }
        let n = recent.count
        // The drop may land on one sample or be spread over two. What came before it must be calm.
        for back in 1...2 {
            let before = recent[n - back].along
            guard n - back - 1 >= 0 else { continue }
            let calm = abs(before - recent[n - back - 1].along) < Self.calm
            let push = accel - recent[n - back].v
            guard calm, before - along >= Self.drop, before - along >= simd_length(push) * Self.straight,
                  turns.allSatisfy({ t - $0.t > 0.12 || t - $0.t < 0.02 || $0.speed < Self.steady }) else { continue }
            do { pending = (t, along, before - along); break }
        }
        return false
    }
}

/// Moves the real pointer and clicks. Lives on the motion queue.
final class CursorDriver {
    enum Button { case left, right }

    var settings = PointerSettings()
    private(set) var active = false
    private(set) var scrolling = false
    private(set) var dragging = false
    /// Tests watch what would have been posted instead of moving the real pointer.
    var record: ((CGEventType, CGPoint) -> Void)?

    private var target = CGPoint.zero, shown = CGPoint.zero
    private var history: [(t: Double, point: CGPoint)] = []
    private var posted: [CGPoint] = []
    private var displays: [CGRect] = [], displaysReadAt = 0.0
    private var held = false, heldAt = CGPoint.zero
    private var lastClick: (time: Double, point: CGPoint, count: Int64)?
    private var lastTick = 0.0
    private var restingAt = CGPoint.zero, restingSince = 0.0, restArmed = false
    private var scrollRemainder = SIMD2<Double>.zero
    var onClick: ((Button) -> Void)?

    var position: CGPoint { shown }

    func begin() {
        readDisplays(force: true)
        target = realLocation(); shown = target
        history = []; posted = [shown]; held = false; active = true; restArmed = false
        restingAt = target; restingSince = now
        lastTick = now
    }

    func end() {
        if dragging { toggleDrag() }
        active = false; scrolling = false; held = false
    }

    func toggleScroll() { scrolling.toggle(); scrollRemainder = .zero }

    func toggleDrag() {
        guard active || dragging else { return }
        dragging.toggle()
        post(dragging ? .leftMouseDown : .leftMouseUp, at: shown, button: .left)
    }

    func centre() {
        guard active, let main = displays.first(where: { $0.contains(shown) }) ?? displays.first else { return }
        target = CGPoint(x: main.midX, y: main.midY)
    }

    /// `t` is the sensor's clock, so a click can go back to where the pointer was before the tap.
    func move(by d: SIMD2<Double>, at t: Double) {
        // A laser keeps count during a tap, so afterwards it is still where the case points.
        guard active, !held || settings.style == .laser else { return }
        if scrolling { if !held { scroll(d) }; return }
        let next = CGPoint(x: target.x + d.x, y: target.y + d.y)
        target = settings.style == .laser ? overshoot(next) : clamp(next)
        history.append((t, target))
        while let first = history.first, t - first.t > 0.6 { history.removeFirst() }
    }

    func hold(from t: Double) {
        guard active else { return }
        if let before = history.last(where: { $0.t <= t }) {
            if settings.style != .laser { target = before.point }
            shown = clamp(before.point); heldAt = shown
        } else { heldAt = shown }
        held = true
    }

    func release() { held = false }

    func click(_ button: Button) {
        guard active else { return }
        if dragging { toggleDrag(); onClick?(button); return }
        let at = held ? heldAt : clamp(shown)
        shown = at
        var count: Int64 = 1
        if button == .left, let last = lastClick, now - last.time < NSEvent.doubleClickInterval,
           hypot(last.point.x - at.x, last.point.y - at.y) < 10 { count = last.count + 1 }
        post(button == .left ? .leftMouseDown : .rightMouseDown, at: at, button: button == .left ? .left : .right, count: count)
        post(button == .left ? .leftMouseUp : .rightMouseUp, at: at, button: button == .left ? .left : .right, count: count)
        lastClick = button == .left ? (now, at, count) : nil
        restArmed = false; restingAt = at; restingSince = now
        onClick?(button)
    }

    /// About 120 times a second: ease towards the newest target and post it.
    func tick() {
        let time = now, dt = min(0.05, max(0.001, time - lastTick))
        lastTick = time
        guard active else { return }
        readDisplays(force: false)
        // If the trackpad moved the pointer, carry on from there.
        if record == nil {
            let real = realLocation()
            if !posted.contains(where: { hypot($0.x - real.x, $0.y - real.y) < 3 }) {
                target = real; shown = real; posted = [real]; history = []; restArmed = false; restingAt = real; restingSince = time
            }
        }
        let goal = held ? heldAt : clamp(target)
        let k = 1 - exp(-dt / (0.008 + 0.022 * settings.smoothing))
        let next = CGPoint(x: shown.x + (goal.x - shown.x) * k, y: shown.y + (goal.y - shown.y) * k)
        if hypot(goal.x - shown.x, goal.y - shown.y) > 0.08 {
            shown = next
            post(dragging ? .leftMouseDragged : .mouseMoved, at: shown, button: .left)
        }
        holdStill(time)
    }

    private func holdStill(_ time: Double) {
        guard settings.holdStillClicks, !scrolling, !dragging else { restingAt = shown; restingSince = time; return }
        if hypot(shown.x - restingAt.x, shown.y - restingAt.y) > 9 {
            restingAt = shown; restingSince = time; restArmed = true
        } else if restArmed, time - restingSince >= settings.holdStillTime { click(.left) }
    }

    private func scroll(_ d: SIMD2<Double>) {
        scrollRemainder += SIMD2(-d.x, -d.y) * 0.6
        let whole = SIMD2(scrollRemainder.x.rounded(.towardZero), scrollRemainder.y.rounded(.towardZero))
        guard whole != .zero else { return }
        scrollRemainder -= whole
        if let record { record(.scrollWheel, CGPoint(x: whole.x, y: whole.y)); return }
        CGEvent(scrollWheelEvent2Source: nil, units: .pixel, wheelCount: 2,
                wheel1: Int32(whole.y), wheel2: Int32(whole.x), wheel3: 0)?.post(tap: .cghidEventTap)
    }

    private func post(_ type: CGEventType, at point: CGPoint, button: CGMouseButton, count: Int64 = 1) {
        if let record { record(type, point); return }
        guard let event = CGEvent(mouseEventSource: nil, mouseType: type, mouseCursorPosition: point, mouseButton: button) else { return }
        if type != .mouseMoved { event.setIntegerValueField(.mouseEventClickState, value: count) }
        event.post(tap: .cghidEventTap)
        posted.append(point); if posted.count > 10 { posted.removeFirst() }
    }

    private var now: Double { clock() }
    private func realLocation() -> CGPoint {
        record == nil ? (CGEvent(source: nil)?.location ?? .zero) : shown == .zero ? CGPoint(x: 500, y: 400) : shown
    }

    private func readDisplays(force: Bool) {
        guard force || now - displaysReadAt > 2 else { return }
        displaysReadAt = now
        if record != nil { displays = [CGRect(x: 0, y: 0, width: 1728, height: 1117)]; return }
        var ids = [CGDirectDisplayID](repeating: 0, count: 16), count: UInt32 = 0
        guard CGGetActiveDisplayList(16, &ids, &count) == .success else { return }
        displays = ids.prefix(Int(count)).map(CGDisplayBounds)
    }

    private func clamp(_ p: CGPoint) -> CGPoint { nearest(p, in: displays) }
    /// A laser may point past the edge and come back to the same place, but not wander off without end.
    private func overshoot(_ p: CGPoint) -> CGPoint { nearest(p, in: displays.map { $0.insetBy(dx: -900, dy: -900) }) }
    private func nearest(_ p: CGPoint, in areas: [CGRect]) -> CGPoint {
        guard !areas.isEmpty, !areas.contains(where: { $0.contains(p) }) else { return p }
        return areas.map { r in CGPoint(x: min(max(p.x, r.minX), r.maxX - 1), y: min(max(p.y, r.minY), r.maxY - 1)) }
            .min { hypot($0.x - p.x, $0.y - p.y) < hypot($1.x - p.x, $1.y - p.y) } ?? p
    }
}
