import AppKit
import SceneKit
import simd

/// What the 3D view should show right now. Written by the motion queue, read by the renderer.
final class SceneFeed {
    enum Demo: Equatable { case none, sway, openLid, closeLid, setDown, pickUp, turnRight, tapFront, tiltUp }
    enum Subject { case podCase, buds }
    /// The status light: off most of the time, as on the real case.
    enum Light { case off, green, amber, white }
    struct State {
        var subject = Subject.podCase
        var orientation = Quat.identity
        var live = false
        var lidOpen = false
        var demo = Demo.sway
        var frontPulse = -10.0, backPulse = -10.0
        var light = Light.off, lightUntil = -10.0
        /// Dragging the picture looks around the case without changing which way it points.
        var orbit = SIMD2<Double>.zero
    }
    private let lock = NSLock()
    private var state = State()
    func read() -> State { lock.withLock { state } }
    func update(_ change: (inout State) -> Void) { lock.withLock { change(&state) } }

    // The radio delivers motion late and in uneven bursts. Between bursts the picture carries the turn on, so it shows how
    // the case is held now. On the recordings that is off by a third as much as waiting. When the next burst says
    // otherwise, the difference is worked off over a few frames, so nothing jumps.
    private var newest: (t: Double, q: Quat, turning: Vec)?, told: (t: Double, q: Quat, turning: Vec)?
    private var arrived = 0.0, quickest: Double?          // the least time from sensor to here
    private var slip = Vec.zero       // what is still to be worked off

    func forget() { lock.withLock { newest = nil; told = nil; quickest = nil; slip = .zero } }

    /// `turning` is in the model's own axes, in radians per second.
    func follow(_ q: Quat, turning: Vec, at t: Double) {
        let now = clock()
        lock.withLock {
            if let last = newest, t <= last.t || t - last.t > 0.5 { quickest = nil; told = nil; slip = .zero }
            quickest = min(now - t, (quickest ?? .infinity) + 0.000002)
            newest = (t, q, turning); arrived = now
        }
    }
    /// Nobody turns the same way for long, so a turn fades out during a dropout. The recordings chose how fast.
    private static let fade = 0.25
    private static func carry(_ s: (t: Double, q: Quat, turning: Vec), to t: Double) -> Quat {
        (s.q * Quat(turn: s.turning * fade * (1 - exp(-max(0, t - s.t) / fade)))).normalized
    }
    /// The pose for a frame drawn at `now`, or nil when nothing is being followed.
    func pose(at now: Double, dt: Double) -> Quat? {
        lock.withLock {
            guard let newest, let quickest, now - arrived < 0.6 else { told = nil; slip = .zero; return nil }
            let t = now - quickest, fresh = Self.carry(newest, to: t)
            if let told, told.t != newest.t {
                slip = (fresh.inverse * Self.carry(told, to: t) * Quat(turn: slip)).normalized.turn
            }
            told = newest
            slip *= exp(-dt / 0.045)
            return (fresh * Quat(turn: slip)).normalized
        }
    }
}

/// The AirPods Pro 3 case, in centimetres. The size is Apple's (62.2 × 47.2 × 21.8 mm). The outline, lid line,
/// light and loop were measured from Apple's support photo; the outline fits it within 0.3 mm. No Apple 3D file is used.
enum Shell {
    static let a = 3.11, b = 2.36, c = 1.09
    static let p = 4.95, q = 3.6          // how square the sides and the top and bottom are
    static let seamY = 0.873              // the lid line, 32.3 mm above the bottom
    static let lightY = seamY - 0.603     // the light, 6 mm under the lid line
    static let lip = 0.03
    static let columns = 200

    typealias Point = (p: Vec, n: Vec)

    static func normal(_ v: Vec) -> Vec {
        let g = Vec(p * pow(abs(v.x) / a, p - 1) / a * (v.x < 0 ? -1 : 1),
                    q * pow(abs(v.y) / b, q - 1) / b * (v.y < 0 ? -1 : 1), 2 * v.z / (c * c))
        return simd_length(g) > 1e-9 ? simd_normalize(g) : Vec(0, v.y < 0 ? -1 : 1, 0)
    }
    /// A point on the outside at a height and an angle around it.
    static func at(_ y: Double, _ theta: Double) -> Point {
        let left = max(0, 1 - pow(abs(y) / b, q)), k = cos(theta)
        let v = Vec(a * pow(left, 1 / p) * k, y, c * (left * max(0, 1 - pow(abs(k), p))).squareRoot() * (sin(theta) < 0 ? -1 : 1))
        return (v, normal(v))
    }
    /// How far the front stands out at a spot on the outline.
    static func depth(_ x: Double, _ y: Double) -> Double {
        c * max(0, 1 - pow(abs(x) / a, p) - pow(abs(y) / b, q)).squareRoot()
    }

    static func steps(_ from: Double, _ to: Double, _ count: Int) -> [Double] {
        (0...count).map { from + (to - from) * Double($0) / Double(count) }
    }

    /// Joins a grid of points into a surface. `across` runs left to right as seen from outside, `up` upwards.
    static func grid(_ up: Int, _ across: Int, flipped: Bool = false, _ point: (Double, Double) -> Point) -> SCNGeometry {
        var points: [SCNVector3] = [], normals: [SCNVector3] = [], uv: [CGPoint] = [], indices: [Int32] = []
        for r in 0...up {
            for k in 0...across {
                let s = Double(k) / Double(across), t = Double(r) / Double(up), v = point(t, s)
                points.append(SCNVector3(v.p.x, v.p.y, v.p.z)); normals.append(SCNVector3(v.n.x, v.n.y, v.n.z))
                uv.append(CGPoint(x: s, y: 1 - t))
            }
        }
        let stride = Int32(across + 1)
        for r in 0..<Int32(up) { for k in 0..<Int32(across) {
            let i = r * stride + k, j = i + stride
            indices += flipped ? [i, j, i + 1, i + 1, j, j + 1] : [i, i + 1, j, i + 1, j + 1, j]
        } }
        return SCNGeometry(sources: [SCNGeometrySource(vertices: points), SCNGeometrySource(normals: normals), SCNGeometrySource(textureCoordinates: uv)],
                           elements: [SCNGeometryElement(indices: indices, primitiveType: .triangles)])
    }
    /// The same from a list of rings, bottom to top, each running once around.
    static func rings(_ list: [(Double) -> Point]) -> SCNGeometry {
        // Seen from outside, left to right is against the angle.
        grid(list.count - 1, columns) { t, s in list[Int((t * Double(list.count - 1)).rounded())](-s * 2 * .pi) }
    }

    /// The outside of the body or lid, with a small rounded edge where they meet.
    static func outside(lid: Bool) -> SCNGeometry {
        let away = lid ? 1.0 : -1.0
        let ring: (Double) -> (Double) -> Point = { y in { at(y, $0) } }
        let edge: (Double) -> (Double) -> Point = { turn in { theta in
            let base = at(seamY + away * lip, theta), level = simd_normalize(Vec(base.n.x, 0, base.n.z) + Vec(1e-12, 0, 0))
            return (base.p - level * (lip * (1 - cos(turn))) - Vec(0, away * lip * sin(turn), 0),
                    simd_normalize(level * cos(turn) - Vec(0, away * sin(turn), 0)))
        } }
        let low = asin((seamY - lip) / b), high = asin((seamY + lip) / b)
        if lid { return rings(steps(.pi / 2, 0.15, 7).map(edge) + steps(high, .pi / 2, 70).map { ring(b * sin($0)) }) }
        return rings(steps(-.pi / 2, low, 130).map { ring(b * sin($0)) } + steps(0.15, .pi / 2, 7).map(edge))
    }

    /// A surface from positions alone; the normals come from its slope.
    static func surface(_ up: Int, _ across: Int, _ f: @escaping (Double, Double) -> Vec) -> SCNGeometry {
        grid(up, across) { t, s in
            let e = 1e-4, d = simd_cross(f(t, min(1, s + e)) - f(t, max(0, s - e)), f(min(1, t + e), s) - f(max(0, t - e), s))
            return (f(t, s), simd_length(d) > 1e-14 ? simd_normalize(d) : Vec(0, 1, 0))
        }
    }

    /// Half of the inside at the lid line: the deep well for one earbud, its rounded lip and the flat deck out to the edge.
    static func well(side: Double, y: Double, deep: Double, up: Bool) -> SCNGeometry {
        let cx = 1.44, hx = 1.33, hz = 0.84, r = 0.05, left = 1 - pow(seamY / b, q)
        func hole(_ f: Double) -> SIMD2<Double> {
            func soft(_ v: Double) -> Double { v < 0 ? -pow(-v, 0.74) : pow(v, 0.74) }
            let u = soft(cos(f))
            return SIMD2(u * hx, soft(sin(f)) * hz * (1 - 0.13 * u))       // rounder in the middle, narrower at the outer end
        }
        func edge(_ d: SIMD2<Double>) -> Double {
            var low = 0.0, high = 5.0
            for _ in 0..<40 {
                let k = (low + high) / 2, x = cx + d.x * k, z = d.y * k
                if x > -0.004, pow(abs(x) / (a - 0.012), p) + z * z / ((c - 0.012) * (c - 0.012)) < left { low = k } else { high = k }
            }
            return low
        }
        // Distance out from the well's middle (1 is the lip) and height, from the floor to the outer edge.
        func row(_ t: Double) -> (Double, Double) {
            if t < 0.7 { let k = 0.002 + 0.998 * sin(t / 0.7 * .pi / 2); return (k, -r - (deep - r) * pow(max(0, 1 - pow(k, 3.4)), 0.55)) }
            if t < 0.85 { let turn = (t - 0.7) / 0.15 * .pi / 2; return (1 + r / 0.9 * (1 - cos(turn)), -r + r * sin(turn)) }
            return (1 + r / 0.9 + (t - 0.85) / 0.15, 0)
        }
        let turning: Double = up == (side > 0) ? 1 : -1, rim: Double = 1 + r / 0.9
        return surface(80, 220) { (t: Double, s: Double) -> Vec in
            let f: Double = turning * s * 2 * Double.pi
            let h: SIMD2<Double> = hole(f)
            let (k, high): (Double, Double) = row(t)
            var reach: Double = min(k, rim)
            if t > 0.85 { reach = rim + (edge(h) - rim) * (t - 0.85) / 0.15 }
            let d: SIMD2<Double> = h * reach
            return Vec(side * (cx + d.x), y + (up ? high : -high), d.y)
        }
    }

    /// A piece of the front or back surface, lifted a hair off it: for the engraving, the light and the hinge.
    static func patch(x: ClosedRange<Double>, y: ClosedRange<Double>, lift: Double, back: Bool = false) -> SCNGeometry {
        grid(24, 60) { t, s in
            let side = back ? -1.0 : 1.0
            let px = back ? x.upperBound - s * (x.upperBound - x.lowerBound) : x.lowerBound + s * (x.upperBound - x.lowerBound)
            let py = y.lowerBound + t * (y.upperBound - y.lowerBound)
            let v = Vec(px, py, side * depth(px, py)), n = normal(v)
            return (v + n * lift, n)
        }
    }

    /// The same for the right side and the bottom, for the lanyard loop and the port.
    static func sidePatch(y: ClosedRange<Double>, half: Double, lift: Double) -> SCNGeometry {
        grid(24, 24) { t, s in
            let z = half * (1 - 2 * s), py = y.lowerBound + t * (y.upperBound - y.lowerBound)
            let v = Vec(a * pow(max(0, 1 - pow(abs(py) / b, q) - z * z / (c * c)), 1 / p), py, z), n = normal(v)
            return (v + n * lift, n)
        }
    }
    static func bottomPatch(x half: Double, z deep: Double, lift: Double) -> SCNGeometry {
        grid(16, 60) { t, s in
            let x = half * (2 * s - 1), z = deep * (2 * t - 1)
            let v = Vec(x, -b * pow(max(0, 1 - pow(abs(x) / a, p) - z * z / (c * c)), 1 / q), z), n = normal(v)
            return (v + n * lift, n)
        }
    }
    /// The bottom of the groove between body and lid.
    static func groove(lid: Bool) -> SCNGeometry {
        let ring: (Double) -> (Double) -> Point = { y in { theta in
            let base = at(seamY, theta), level = simd_normalize(Vec(base.n.x, 0, base.n.z) + Vec(1e-12, 0, 0))
            return (Vec(base.p.x, y, base.p.z) - level * lip * 0.9, level)
        } }
        return rings(lid ? [ring(seamY), ring(seamY + lip * 1.2)] : [ring(seamY - lip * 1.2), ring(seamY)])
    }

    /// A shape turned on a lathe around +Y, from (radius, height) pairs, bottom to top.
    static func lathe(_ profile: [SIMD2<Double>]) -> SCNGeometry {
        // Round the corners by running a smooth curve through the points.
        var line: [SIMD2<Double>] = []
        for i in 0..<(profile.count - 1) {
            let p0 = profile[max(0, i - 1)], p1 = profile[i], p2 = profile[i + 1], p3 = profile[min(profile.count - 1, i + 2)]
            for k in 0..<10 {
                let t = Double(k) / 10, t2 = t * t, t3 = t2 * t
                let e0 = -0.5 * t3 + t2 - 0.5 * t, e1 = 1.5 * t3 - 2.5 * t2 + 1, e2 = -1.5 * t3 + 2 * t2 + 0.5 * t, e3 = 0.5 * t3 - 0.5 * t2
                line.append(p0 * e0 + p1 * e1 + p2 * e2 + p3 * e3)
            }
        }
        line.append(profile.last!)
        return grid(line.count - 1, 72) { t, s in
            let i = Int((t * Double(line.count - 1)).rounded()), here = line[i]
            let d = line[min(line.count - 1, i + 1)] - line[max(0, i - 1)], angle = s * 2 * .pi
            let out = Vec(sin(angle), 0, cos(angle)), n = simd_length(d) > 1e-9 ? simd_normalize(SIMD2(d.y, -d.x)) : SIMD2(0, 1)
            return (out * max(0, here.x) + Vec(0, here.y, 0), simd_normalize(out * n.x + Vec(0, n.y, 0)))
        }
    }
}

/// The scene behind the live view: the case with its lid and earbuds, or the earbuds alone.
final class StageScene: NSObject, SCNSceneRendererDelegate {
    let scene = SCNScene()
    let camera = SCNNode()
    private let feed: SceneFeed
    private let rig = SCNNode(), turner = SCNNode()
    private let podCase = SCNNode(), lid = SCNNode(), buds = SCNNode()
    private let glow = SCNMaterial(), core = SCNMaterial(), engraving = SCNMaterial()
    private let ringFront = SCNNode(), ringBack = SCNNode()
    private var stepNode = SCNNode(), glowNode = SCNNode(), coreNode = SCNNode()
    var shown: Quat { shownTurn }
    private var shownTurn = Quat.identity, lidShown = 0.0, subjectBlend = 0.0, lightShown = 0.0, orbitShown = SIMD2<Double>.zero
    private var liveFor = 0.0, last = 0.0, demo = SceneFeed.Demo.none, demoFrom = 0.0
    private var engraved: String?

    init(feed: SceneFeed) {
        self.feed = feed
        super.init()
        buildStage(); buildCase(); buildBuds()
        scene.rootNode.addChildNode(turner)
        turner.addChildNode(podCase); turner.addChildNode(buds)
    }

    // MARK: Every frame

    func renderer(_ renderer: SCNSceneRenderer, updateAtTime time: TimeInterval) {
        advance(to: clock())
    }

    func advance(to time: Double, settle: Bool = false) {
        let state = feed.read()
        let dt = settle ? 10 : min(0.1, max(0, time - last))
        last = time
        if state.demo != demo { demo = state.demo; demoFrom = time }
        var goal = state.orientation, lidGoal = state.lidOpen ? 1.0 : 0.0, demoTap = -10.0
        if !state.live { (goal, lidGoal, demoTap) = Self.pose(demo, at: settle ? 1.15 : time - demoFrom, now: time, lid: lidGoal) }
        else if !settle, let played = feed.pose(at: time, dt: dt) { goal = played }
        // Coming from a demonstration, glide across.
        liveFor = state.live ? liveFor + dt : 0
        shownTurn = simd_slerp(shownTurn, goal, 1 - exp(-dt / (state.live ? max(1e-5, 0.1 * exp(-liveFor / 0.1)) : 0.12))).normalized
        lidShown += (lidGoal - lidShown) * (1 - exp(-dt / 0.16))
        subjectBlend += ((state.subject == .buds ? 1 : 0) - subjectBlend) * (1 - exp(-dt / 0.14))
        orbitShown += (state.orbit - orbitShown) * (1 - exp(-dt / 0.08))
        let lit = state.light != .off && time < state.lightUntil
        lightShown += ((lit ? 1 : 0) - lightShown) * (1 - exp(-dt / (lit ? 0.05 : 0.25)))

        SCNTransaction.begin(); SCNTransaction.disableActions = true
        turner.simdOrientation = simd_quatf(shownTurn)
        turner.simdPosition.y = Float(-0.75 * lidShown)       // makes room for the open lid
        rig.simdOrientation = simd_quatf(Quat.about(Vec(0, 1, 0), degrees: orbitShown.x) * Quat.about(Vec(1, 0, 0), degrees: orbitShown.y))
        lid.simdOrientation = simd_quatf(Quat.about(Vec(1, 0, 0), degrees: -108 * lidShown))
        podCase.opacity = 1 - subjectBlend; buds.opacity = subjectBlend
        podCase.isHidden = subjectBlend > 0.99; buds.isHidden = subjectBlend < 0.01
        pulse(ringFront, since: time - max(state.frontPulse, demoTap))
        pulse(ringBack, since: time - state.backPulse)
        let color: NSColor
        switch state.light {
        case .amber: color = NSColor(srgbRed: 1, green: 0.58, blue: 0.12, alpha: 1)
        case .white: color = NSColor(srgbRed: 0.92, green: 0.96, blue: 1, alpha: 1)
        default: color = NSColor(srgbRed: 0.22, green: 1, blue: 0.42, alpha: 1)
        }
        let breath = state.light == .white ? 0.55 + 0.45 * sin(time * 3.4) : 1
        glow.multiply.contents = color; core.multiply.contents = color.blended(withFraction: 0.45, of: .white)
        stepNode.opacity = min(1, lidShown * 3); stepNode.isHidden = lidShown < 0.02
        glowNode.opacity = 0.9 * lightShown * breath; coreNode.opacity = min(1, 1.2 * lightShown * breath)
        glowNode.isHidden = lightShown < 0.01; coreNode.isHidden = lightShown < 0.01
        SCNTransaction.commit()
    }

    private func pulse(_ ring: SCNNode, since age: Double) {
        guard age >= 0, age < 0.5 else { ring.isHidden = true; return }
        ring.isHidden = false
        let k = age / 0.5, size = 0.45 + 0.9 * (1 - pow(1 - k, 3))
        ring.simdScale = SIMD3(Float(size), Float(size), 1)
        ring.opacity = CGFloat(0.9 * (1 - k))
    }

    /// What each step looks like when done right.
    private static func pose(_ demo: SceneFeed.Demo, at t: Double, now: Double, lid: Double) -> (Quat, Double, Double) {
        let lean = Quat.about(Vec(1, 0, 0), degrees: 8), onBack = Quat.about(Vec(1, 0, 0), degrees: -76)
        let showLid = Quat.about(Vec(0, 1, 0), degrees: -13) * Quat.about(Vec(1, 0, 0), degrees: 17)
        func ease(_ x: Double) -> Double { let c = min(1, max(0, x)); return c * c * (3 - 2 * c) }
        switch demo {
        case .none: return (.identity, lid, -10)
        case .sway:
            return (Quat.about(Vec(0, 1, 0), degrees: 24 * sin(t * 0.7)) * Quat.about(Vec(1, 0, 0), degrees: 6 + 5 * sin(t * 0.9)), lid, -10)
        case .openLid: return (showLid, 1, -10)
        case .closeLid: return (showLid, t.truncatingRemainder(dividingBy: 2.6) < 0.9 ? 1 : 0, -10)
        case .setDown: return (simd_slerp(lean, onBack, ease(t / 1.0)), 0, -10)
        case .pickUp: return (simd_slerp(onBack, .identity, ease((t.truncatingRemainder(dividingBy: 3.2) - 0.5) / 1.0)), 0, -10)
        case .turnRight:
            let cycle = t.truncatingRemainder(dividingBy: 2.8), k = ease((cycle - 0.4) / 0.9) * (1 - ease((cycle - 2.2) / 0.4))
            return (Quat.about(Vec(0, 1, 0), degrees: -42 * k), 0, -10)
        case .tapFront: return (Quat.about(Vec(0, 1, 0), degrees: -14), 0, now - t.truncatingRemainder(dividingBy: 1.1))
        case .tiltUp:
            let cycle = t.truncatingRemainder(dividingBy: 2.6), k = ease((cycle - 0.4) / 0.8) * (1 - ease((cycle - 2.0) / 0.4))
            return (Quat.about(Vec(1, 0, 0), degrees: 34 * k), 0, -10)
        }
    }

    // MARK: Light and floor

    private func material(_ grey: Double, rough: Double, metal: Double = 0, coat: Double = 0) -> SCNMaterial {
        let m = SCNMaterial()
        m.lightingModel = .physicallyBased
        m.diffuse.contents = NSColor(white: grey, alpha: 1); m.roughness.contents = rough; m.metalness.contents = metal
        if coat > 0 { m.clearCoat.contents = coat; m.clearCoatRoughness.contents = 0.05 }
        return m
    }

    private func buildStage() {
        let lens = SCNCamera()
        lens.fieldOfView = 26; lens.zNear = 4; lens.zFar = 60
        lens.wantsHDR = true; lens.wantsExposureAdaptation = false
        lens.bloomIntensity = 0.5; lens.bloomThreshold = 1.0; lens.bloomBlurRadius = 10
        camera.camera = lens
        camera.simdPosition = SIMD3(0, 3.4, 18.4)
        camera.simdLook(at: SIMD3(0, -0.45, 0))
        rig.addChildNode(camera); scene.rootNode.addChildNode(rig)

        scene.background.contents = Self.backdrop()
        scene.lightingEnvironment.contents = Self.studio()
        scene.lightingEnvironment.intensity = 0.90

        let key = SCNNode(), sun = SCNLight()
        sun.type = .directional; sun.intensity = 520; sun.castsShadow = true; sun.shadowMode = .forward
        sun.shadowRadius = 16; sun.shadowSampleCount = 48; sun.shadowMapSize = CGSize(width: 2048, height: 2048)
        sun.shadowColor = NSColor(white: 0, alpha: 0.50); sun.orthographicScale = 9; sun.zNear = 1; sun.zFar = 40
        sun.shadowBias = 4
        key.light = sun; key.simdPosition = SIMD3(-3.2, 13, 7.5); key.simdLook(at: .zero)
        scene.rootNode.addChildNode(key)

        // An invisible floor that only catches the shadow.
        let floor = SCNNode(geometry: SCNPlane(width: 60, height: 60))
        let catcher = SCNMaterial(); catcher.lightingModel = .shadowOnly; catcher.isDoubleSided = true
        floor.geometry!.materials = [catcher]; floor.simdEulerAngles.x = -.pi / 2; floor.simdPosition.y = -3.55
        floor.castsShadow = false
        scene.rootNode.addChildNode(floor)
    }

    private static func canvas(_ w: Int, _ h: Int, _ draw: (CGContext) -> Void) -> CGImage? {
        guard let c = CGContext(data: nil, width: w, height: h, bitsPerComponent: 8, bytesPerRow: 0, space: CGColorSpace(name: CGColorSpace.sRGB)!,
                                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return nil }
        draw(c); return c.makeImage()
    }
    private static func gradient(_ stops: [(CGFloat, CGColor)]) -> CGGradient {
        CGGradient(colorsSpace: CGColorSpace(name: CGColorSpace.sRGB)!, colors: stops.map(\.1) as CFArray, locations: stops.map(\.0))!
    }
    private static func rgb(_ r: CGFloat, _ g: CGFloat, _ b: CGFloat, _ a: CGFloat = 1) -> CGColor { CGColor(srgbRed: r, green: g, blue: b, alpha: a) }

    private static func backdrop() -> CGImage? {
        canvas(1024, 1024) { c in
            c.drawLinearGradient(gradient([(0, rgb(0.30, 0.36, 0.43)), (0.38, rgb(0.36, 0.43, 0.51)), (1, rgb(0.15, 0.19, 0.24))]),
                                 start: .zero, end: CGPoint(x: 0, y: 1024), options: [])
            c.drawRadialGradient(gradient([(0, rgb(0.72, 0.82, 0.92, 0.30)), (1, rgb(0.72, 0.82, 0.92, 0))]), startCenter: CGPoint(x: 512, y: 560),
                                 startRadius: 0, endCenter: CGPoint(x: 512, y: 560), endRadius: 560, options: [])
        }
    }
    /// A photo studio in one small picture: soft boxes above and to the sides of a dim room.
    private static func studio() -> CGImage? {
        canvas(1024, 512) { c in
            c.drawLinearGradient(gradient([(0, rgb(0.36, 0.38, 0.41)), (0.45, rgb(0.68, 0.70, 0.73)), (1, rgb(0.86, 0.88, 0.90))]),
                                 start: .zero, end: CGPoint(x: 0, y: 512), options: [])
            func box(_ r: CGRect, _ level: CGFloat) {
                c.saveGState(); c.setShadow(offset: .zero, blur: 34, color: rgb(level, level, level, 0.9))
                c.setFillColor(rgb(level, level, level)); c.addPath(CGPath(roundedRect: r, cornerWidth: 16, cornerHeight: 16, transform: nil)); c.fillPath()
                c.restoreGState()
            }
            box(CGRect(x: 70, y: 250, width: 120, height: 190), 1)
            box(CGRect(x: 420, y: 390, width: 230, height: 80), 1)
            box(CGRect(x: 835, y: 240, width: 80, height: 210), 1)
            c.setFillColor(rgb(0.30, 0.32, 0.35)); c.fill(CGRect(x: 288, y: 110, width: 46, height: 250)); c.fill(CGRect(x: 712, y: 110, width: 42, height: 250))
        }
    }

    // MARK: The case

    @discardableResult
    private func add(_ g: SCNGeometry, _ m: SCNMaterial, to parent: SCNNode, at p: Vec = .zero, turn: Quat = .identity, scale: Vec = Vec(1, 1, 1)) -> SCNNode {
        g.materials = [m]
        let node = SCNNode(geometry: g)
        node.simdPosition = SIMD3<Float>(p); node.simdOrientation = simd_quatf(turn); node.simdScale = SIMD3<Float>(scale)
        parent.addChildNode(node); return node
    }
    /// Drawn on top of the surface it sits on, without a shadow of its own.
    @discardableResult
    private func decal(_ g: SCNGeometry, _ m: SCNMaterial, to parent: SCNNode, order: Int) -> SCNNode {
        m.writesToDepthBuffer = false
        let node = add(g, m, to: parent); node.renderingOrder = order; node.castsShadow = false; return node
    }

    private func buildCase() {
        let white = material(0.94, rough: 0.20, coat: 0.8), hollow = material(1, rough: 0.24, coat: 0.6)
        let dark = material(0.16, rough: 0.7)
        // Less light reaches the walls and floor of a well than its rim.
        hollow.diffuse.contents = Self.canvas(8, 256) { c in
            c.drawLinearGradient(Self.gradient([(0, Self.rgb(0.90, 0.90, 0.905)), (0.42, Self.rgb(0.86, 0.86, 0.87)), (0.62, Self.rgb(0.89, 0.89, 0.90)), (0.74, Self.rgb(0.93, 0.93, 0.935)), (1, Self.rgb(0.94, 0.94, 0.94))]),
                                 start: .zero, end: CGPoint(x: 0, y: 256), options: [])
        }
        let y = Shell.seamY, backZ = -Shell.depth(0, y)

        add(Shell.outside(lid: false), white, to: podCase)
        lid.simdPosition = SIMD3<Float>(Vec(0, y, backZ)); podCase.addChildNode(lid)
        let hang = SCNNode(); hang.simdPosition = SIMD3<Float>(Vec(0, -y, -backZ)); lid.addChildNode(hang)
        add(Shell.outside(lid: true), white, to: hang)
        add(Shell.groove(lid: false), dark, to: podCase); add(Shell.groove(lid: true), dark, to: hang)
        for side in [-1.0, 1.0] {
            add(Shell.well(side: side, y: y - 0.006, deep: 0.95, up: true), hollow, to: podCase)
            add(Shell.well(side: side, y: y + 0.006, deep: 1.16, up: false), hollow, to: hang)
            // Seated: stem down in the case, tip lying inwards, head standing a centimetre proud.
            let bud = earbud(side: side, letter: false)
            bud.simdPosition = SIMD3<Float>(Vec(side * 1.90, y + 0.20, -0.08)); podCase.addChildNode(bud)
            bud.simdOrientation = simd_quatf(Quat.about(Vec(1, 0, 0), degrees: -16) * Quat.about(Vec(0, 0, 1), degrees: side * -17) * Quat.about(Vec(0, 1, 0), degrees: side * -24))
        }

        // The hinge: steel along the back, and the bar seen inside when the lid is open.
        let satin = material(0.80, rough: 0.42, metal: 0.25), pale = material(0.86, rough: 0.34, metal: 0.35)
        add(SCNBox(width: 2.74, height: 0.05, length: 0.36, chamferRadius: 0.025), satin, to: hang, at: Vec(0, y + 0.002, backZ + 0.20))
        let knuckle = SCNCylinder(radius: 0.085, height: 1.60); knuckle.radialSegmentCount = 48
        add(knuckle, pale, to: podCase, at: Vec(0, y + 0.004, backZ + 0.085), turn: Quat.about(Vec(0, 0, 1), degrees: 90))
        // A shallow step at the front where the lid's edge rests. It only shows with the lid open.
        let step = SCNMaterial(); step.lightingModel = .constant; step.blendMode = .alpha; step.transparencyMode = .aOne
        step.diffuse.contents = Self.canvas(1100, 80) { c in
            c.setLineWidth(5); c.setStrokeColor(Self.rgb(0.45, 0.46, 0.49, 0.55))
            c.addPath(CGPath(roundedRect: CGRect(x: 8, y: 8, width: 1084, height: 200), cornerWidth: 40, cornerHeight: 40, transform: nil)); c.strokePath()
        }
        stepNode = decal(Shell.patch(x: -1.38...1.38, y: (y - 0.21)...(y - 0.012), lift: 0.004), step, to: podCase, order: 1)

        // The status light shines through the plastic, so when it's off there is nothing to see.
        for (m, half, stops, order) in [
            (glow, 0.42, [(0.0, 0.55), (0.18, 0.30), (0.45, 0.09), (1.0, 0.0)], 2),
            (core, 0.085, [(0.0, 1.0), (0.45, 0.95), (0.8, 0.35), (1.0, 0.0)], 3)] as [(SCNMaterial, Double, [(CGFloat, CGFloat)], Int)] {
            let spot = Self.canvas(128, 128) { c in
                c.drawRadialGradient(Self.gradient(stops.map { ($0.0, Self.rgb(1, 1, 1, $0.1)) }), startCenter: CGPoint(x: 64, y: 64), startRadius: 0,
                                     endCenter: CGPoint(x: 64, y: 64), endRadius: 64, options: [])
            }
            m.lightingModel = .constant; m.diffuse.contents = spot; m.blendMode = .alpha; m.transparencyMode = .aOne
            let node = decal(Shell.patch(x: -half...half, y: (Shell.lightY - half)...(Shell.lightY + half), lift: 0.006), m, to: podCase, order: order)
            if order == 2 { glowNode = node } else { coreNode = node }
        }

        // The engraving is a grey, matt cut in the glossy front.
        engraving.lightingModel = .physicallyBased; engraving.roughness.contents = 0.75; engraving.metalness.contents = 0.0
        engraving.blendMode = .alpha; engraving.transparencyMode = .aOne; engraving.diffuse.mipFilter = .linear; engraving.diffuse.maxAnisotropy = 16
        decal(Shell.patch(x: -1.8...1.8, y: -1.15 ... -0.25, lift: 0.004), engraving, to: podCase, order: 1).name = "engraving"
        engrave("")

        // Bottom: USB-C between two rows of speaker holes. Side: the lanyard loop. Drawn onto the surface, so they sit flush.
        func printed(_ w: Int, _ h: Int, _ draw: (CGContext) -> Void) -> SCNMaterial {
            let m = SCNMaterial()
            m.lightingModel = .physicallyBased; m.roughness.contents = 0.4; m.blendMode = .alpha; m.transparencyMode = .aOne
            m.diffuse.contents = Self.canvas(w, h, draw); m.diffuse.mipFilter = .linear; m.diffuse.maxAnisotropy = 16
            return m
        }
        func slab(_ c: CGContext, _ r: CGRect, _ corner: CGFloat, _ grey: CGFloat) {
            c.setFillColor(Self.rgb(grey, grey, grey * 1.01)); c.addPath(CGPath(roundedRect: r, cornerWidth: corner, cornerHeight: corner, transform: nil)); c.fillPath()
        }
        // 400 pixels to the centimetre.
        decal(Shell.bottomPatch(x: 1.35, z: 0.25, lift: 0.004), printed(1080, 200) { c in
            slab(c, CGRect(x: 356, y: 34, width: 368, height: 132), 66, 0.62); slab(c, CGRect(x: 372, y: 50, width: 336, height: 100), 50, 0.05); slab(c, CGRect(x: 420, y: 88, width: 240, height: 24), 6, 0.20)
            for side in [-1.0, 1.0] { for k in 0..<4 { let x = 540 + side * (296 + 60 * Double(k)); slab(c, CGRect(x: x - 14, y: 86, width: 28, height: 28), 14, 0.07) } }
        }, to: podCase, order: 1)
        decal(Shell.sidePatch(y: -0.45...0.51, half: 0.22, lift: 0.004), printed(176, 384) { c in
            slab(c, CGRect(x: 24, y: 18, width: 128, height: 348), 64, 0.66); slab(c, CGRect(x: 36, y: 30, width: 104, height: 324), 52, 0.06)
            slab(c, CGRect(x: 36, y: 118, width: 104, height: 148), 4, 0.72)
        }, to: podCase, order: 1)
        // The hinge is brushed steel: a wide plate under the lid line and a narrow lip above it.
        func brushed(_ h: Int, square: CGRect) -> SCNMaterial {
            let m = printed(1100, h) { c in
                c.addPath(CGPath(roundedRect: CGRect(x: 4, y: 4, width: 1092, height: h - 8), cornerWidth: min(26, CGFloat(h) / 2 - 5), cornerHeight: min(26, CGFloat(h) / 2 - 5), transform: nil))
                c.addRect(square); c.clip()
                c.drawLinearGradient(Self.gradient([(0, Self.rgb(0.50, 0.51, 0.53)), (0.5, Self.rgb(0.70, 0.71, 0.73)), (1, Self.rgb(0.60, 0.61, 0.63))]), start: .zero, end: CGPoint(x: 0, y: h), options: [])
                for k in stride(from: 0, to: h, by: 2) { c.setFillColor(Self.rgb(1, 1, 1, CGFloat((k * 7919) % 13) / 13 * 0.10)); c.fill(CGRect(x: 0, y: k, width: 1100, height: 1)) }
            }
            m.roughness.contents = 0.3; m.metalness.contents = 0.35; return m
        }
        decal(Shell.patch(x: -1.365...1.365, y: (y - 0.44)...(y - 0.03), lift: 0.004, back: true), brushed(166, square: CGRect(x: 4, y: 83, width: 1092, height: 83)), to: podCase, order: 1)
        decal(Shell.patch(x: -1.365...1.365, y: (y + 0.03)...(y + 0.10), lift: 0.004, back: true), brushed(28, square: CGRect(x: 4, y: 0, width: 1092, height: 14)), to: hang, order: 1)

        for (ring, back) in [(ringFront, false), (ringBack, true)] {
            let light = SCNMaterial(); light.lightingModel = .constant; light.diffuse.contents = NSColor.black
            light.emission.contents = NSColor(srgbRed: 0.20, green: 0.56, blue: 1, alpha: 1); light.emission.intensity = 1.25
            let torus = SCNTorus(ringRadius: 0.8, pipeRadius: 0.032); torus.ringSegmentCount = 96; torus.materials = [light]
            let shape = SCNNode(geometry: torus); shape.simdEulerAngles.x = .pi / 2; shape.castsShadow = false
            ring.addChildNode(shape); ring.simdPosition = SIMD3<Float>(Vec(0, -0.35, back ? -Shell.c - 0.05 : Shell.c + 0.05)); ring.isHidden = true
            podCase.addChildNode(ring)
        }
    }

    /// Cuts new text into the front. Long text shrinks to fit.
    func engrave(_ text: String) {
        guard text != engraved else { return }
        engraved = text
        let w = 1800, h = 450
        engraving.diffuse.contents = Self.canvas(w, h) { c in
            guard !text.isEmpty else { return }
            NSGraphicsContext.saveGraphicsState()
            NSGraphicsContext.current = NSGraphicsContext(cgContext: c, flipped: false)
            var size: CGFloat = 215
            func made(_ grey: CGFloat, _ alpha: CGFloat) -> NSAttributedString {
                NSAttributedString(string: text, attributes: [.font: NSFont.systemFont(ofSize: size, weight: .regular), .kern: size * 0.012,
                                                              .foregroundColor: NSColor(white: grey, alpha: alpha)])
            }
            while made(0.5, 1).size().width > CGFloat(w) * 0.94, size > 40 { size -= 5 }
            let box = made(0.5, 1).size(), at = CGPoint(x: (CGFloat(w) - box.width) / 2, y: (CGFloat(h) - box.height) / 2)
            made(1, 0.55).draw(at: CGPoint(x: at.x + 1, y: at.y - 3))      // light catching the lower edge of the cut
            made(0.50, 0.95).draw(at: at)
            NSGraphicsContext.restoreGraphicsState()
        }
    }

    // MARK: The earbuds

    /// The head's outline along the line from its outer end (negative) to the ear, as (radius, distance).
    private static let head = [SIMD2(0.0, -0.85), SIMD2(0.30, -0.80), SIMD2(0.55, -0.63), SIMD2(0.73, -0.35), SIMD2(0.80, -0.03), SIMD2(0.775, 0.27), SIMD2(0.685, 0.55), SIMD2(0.56, 0.78), SIMD2(0.46, 1.0)]

    /// One earbud, stem down, at the size Apple gives (30.9 × 19.2 × 27.0 mm). The proportions come from product photos.
    /// `side` is -1 for left and +1 for right. The tip points inwards, a little forwards and down.
    private func earbud(side: Double, letter: Bool) -> SCNNode {
        let node = SCNNode()
        let white = material(0.95, rough: 0.18, coat: 0.8), soft = material(0.90, rough: 0.50)
        let mesh = material(0.22, rough: 0.6, metal: 0.3), black = material(0.02, rough: 0.25), steel = material(0.80, rough: 0.25, metal: 0.8)
        let ear = simd_normalize(Vec(-side * 0.78, -0.30, 0.55)), out = simd_normalize(Vec(side * 0.78, 0, -0.55))
        let along = SCNNode(); along.simdOrientation = simd_quatf(Quat.turning(Vec(0, 1, 0), onto: ear)); node.addChildNode(along)
        add(Shell.lathe(Self.head), white, to: along)
        // The silicone tip: a wide skirt narrowing to an oval opening with a fine mesh inside.
        add(Shell.lathe([SIMD2(0.44, 0.90), SIMD2(0.60, 0.875), SIMD2(0.665, 0.96), SIMD2(0.675, 1.13), SIMD2(0.655, 1.33), SIMD2(0.595, 1.52), SIMD2(0.49, 1.65), SIMD2(0.375, 1.70),
                         SIMD2(0.30, 1.66), SIMD2(0.275, 1.54), SIMD2(0.27, 1.40)]), soft, to: along, scale: Vec(1, 1, 0.94))
        add(SCNCylinder(radius: 0.28, height: 0.02), mesh, to: along, at: Vec(0, 1.47, 0), scale: Vec(1, 1, 0.94))

        let stem = SCNCapsule(capRadius: 0.315, height: 2.42); stem.radialSegmentCount = 64; stem.capSegmentCount = 24
        let foot = out * 0.34 + Vec(0, -1.06, 0)
        add(stem, white, to: node, at: foot)
        let contact = SCNSphere(radius: 0.27); contact.segmentCount = 64
        add(contact, steel, to: node, at: foot + Vec(0, -1.02, 0) - out * 0.055, scale: Vec(1, 0.62, 1))

        // Where a line from the middle of the head comes out of it, and which way the surface faces there.
        func onHead(_ direction: Vec) -> (Vec, Vec) {
            func radius(_ s: Double) -> Double {
                guard let i = Self.head.firstIndex(where: { $0.y >= s }), i > 0 else { return 0 }
                let a = Self.head[i - 1], b = Self.head[i]; return a.x + (b.x - a.x) * (s - a.y) / (b.y - a.y)
            }
            func outside(_ v: Vec) -> Double { let s = simd_dot(v, ear); return simd_length(v - ear * s) - radius(s) }
            let d = simd_normalize(direction); var low = 0.2, high = 1.1
            for _ in 0..<30 { let k = (low + high) / 2; if outside(d * k) < 0 { low = k } else { high = k } }
            let v = d * low, e = 0.05
            let slope = Vec(outside(v + Vec(e, 0, 0)) - outside(v - Vec(e, 0, 0)), outside(v + Vec(0, e, 0)) - outside(v - Vec(0, e, 0)), outside(v + Vec(0, 0, e)) - outside(v - Vec(0, 0, e)))
            return (v, simd_normalize(slope))
        }
        // The vent high on the front, and the long microphone opening on the outside above the stem.
        for (direction, tilt, wide, tall) in [(Vec(side * 0.07, 0.36, 0.66), side * -58.0, 0.122, 0.375), (out + Vec(0, 0.20, 0), 0.0, 0.150, 0.68)] {
            let (v, n) = onHead(direction)
            let flat = simd_normalize(simd_cross(Vec(0, 1, 0), n)), rise = simd_cross(n, flat)
            let facing = Quat(simd_double3x3(columns: (flat, rise, n))).normalized
            let vent = SCNCapsule(capRadius: wide, height: tall); vent.radialSegmentCount = 40
            add(vent, black, to: node, at: v - n * 0.006, turn: facing * Quat.about(Vec(0, 0, 1), degrees: tilt), scale: Vec(1, 1, 0.2))
        }
        if letter {
            let ink = SCNMaterial(); ink.lightingModel = .physicallyBased; ink.roughness.contents = 0.7; ink.blendMode = .alpha; ink.transparencyMode = .aOne
            ink.diffuse.contents = Self.canvas(128, 128) { c in
                NSGraphicsContext.saveGraphicsState(); NSGraphicsContext.current = NSGraphicsContext(cgContext: c, flipped: false)
                let text = NSAttributedString(string: side < 0 ? "L" : "R", attributes: [.font: NSFont.systemFont(ofSize: 92, weight: .light), .foregroundColor: NSColor(white: 0.55, alpha: 1)])
                text.draw(at: CGPoint(x: (128 - text.size().width) / 2, y: (128 - text.size().height) / 2)); NSGraphicsContext.restoreGraphicsState()
            }
            let sign = decal(SCNPlane(width: 0.27, height: 0.27), ink, to: node, order: 1); sign.simdPosition = SIMD3<Float>(foot + Vec(0, -0.56, 0.321))
        }
        return node
    }

    private func buildBuds() {
        for side in [-1.0, 1.0] {
            let bud = earbud(side: side, letter: true)
            bud.simdPosition = SIMD3<Float>(Vec(side * 2.35, 0.95, 0)); bud.simdScale = SIMD3(repeating: 1.36)
            buds.addChildNode(bud)
        }
        buds.isHidden = true
    }

    // MARK: Pictures without a window, for checking

    func picture(size: CGSize) -> NSImage? {
        guard let device = MTLCreateSystemDefaultDevice() else { return nil }
        let renderer = SCNRenderer(device: device, options: nil)
        renderer.scene = scene; renderer.pointOfView = camera
        return renderer.snapshot(atTime: 0, with: size, antialiasingMode: .multisampling4X)
    }
}

extension Quat {
    func power(_ n: Int) -> Quat { (0..<n).reduce(.identity) { q, _ in q * self } }
}

extension simd_quatf {
    init(_ q: Quat) { self.init(ix: Float(q.imag.x), iy: Float(q.imag.y), iz: Float(q.imag.z), r: Float(q.real)) }
}
