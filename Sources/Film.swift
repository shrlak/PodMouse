import AVFoundation
import AppKit
import SceneKit
import SwiftUI

/// `PodMouse --simulate film.mp4`: a pretend hand uses the real tracking code, filmed.
/// Left is what the app shows, with the pretend hand's case in the corner. Right is a pretend screen.
final class Film {
    private static let size = CGSize(width: 1920, height: 1080), rate = 60
    private static let view = CGRect(x: 40, y: 112, width: 780, height: 780), inset = CGRect(x: 60, y: 672, width: 200, height: 200)
    private static let screen = CGRect(x: 860, y: 166, width: 1020, height: 1020 * 1117 / 1728.0)
    private static let targets = [CGPoint(x: 1320, y: 300), CGPoint(x: 360, y: 800), CGPoint(x: 1440, y: 850), CGPoint(x: 420, y: 300), CGPoint(x: 900, y: 560)]
    private static let budTargets = [CGPoint(x: 420, y: 300), CGPoint(x: 1440, y: 850), CGPoint(x: 900, y: 560)]

    private let act = Rehearsal(seed: 42)
    private let app: StageScene, real: StageScene, realFeed = SceneFeed()
    private var goals: [CGPoint] = [], trail: [(t: Double, p: CGPoint)] = []
    private var status = "Getting ready", finished = false

    init() {
        app = StageScene(feed: act.feed); real = StageScene(feed: realFeed)
        app.engrave("shrla"); real.engrave("shrla")
    }

    private func script() {
        let act = act, hand = act.hand
        func both(_ change: @escaping (inout SceneFeed.State) -> Void) { act.feed.update(change); realFeed.update(change) }
        both { $0.demo = .openLid; $0.lidOpen = true; $0.light = .white; $0.lightUntil = act.time + 3.2 }
        act.pipeline.beginCase()
        hand.add([.say("Open the lid. PodMouse connects to the case"), .wait(2.6), .say("Close the lid"),
                  .run { both { $0.demo = .none; $0.lidOpen = false; $0.light = .amber; $0.lightUntil = act.time + 3 } }, .wait(1.5),
                  .run { [self] in
                      act.setUp(talk: true)
                      hand.add([.say("Ready. Turn it to point, tap the front to click"), .run { [self] in status = "In the case"; goals = Self.targets }, .wait(1.0)])
                      for p in Self.targets { hand.add([.aim(p, radius: 26), .wait(0.18), .tap(0.8), .wait(0.45)]) }
                      hand.add([.say("Tap the back to right-click"), .wait(0.5), .backTap(1.1), .wait(1.7),
                                .say("The 3D model follows every turn"), .run { [self] in goals = [] }, .tumble(8), .wait(0.6),
                                .say("AirPods out of the case: turn your head, press the stem to click"),
                                .run { [self] in act.takeBudsOut(); status = "Out of the case"; goals = Self.budTargets; realFeed.update { $0.subject = .buds } }, .turn(.identity, over: 0.8), .wait(1.0)])
                      for p in Self.budTargets { hand.add([.aim(p, radius: 32), .wait(0.15), .tap(1), .wait(0.45)]) }
                      hand.add([.say("Done"), .wait(1.6)])
                  }])
    }

    /// The model acts out the next step until the case can be followed, as in the app.
    private func showSteps() {
        guard case .calibrating(let step) = act.stage else { return }
        let demo: SceneFeed.Demo
        switch step { case .setDown: demo = .setDown; case .pickUp: demo = .pickUp; case .turnRight: demo = .turnRight; default: demo = .tapFront }
        act.feed.update { $0.demo = demo }
        realFeed.update { $0.live = true }
    }

    /// Films everything, or with `stills` only saves a frame every so many seconds.
    func make(to url: URL, stills: Double? = nil) throws {
        guard let device = MTLCreateSystemDefaultDevice() else { throw LessonError.message("This Mac has no Metal device.") }
        let cameras = [app, real].map { stage -> SCNRenderer in
            let r = SCNRenderer(device: device, options: nil); r.scene = stage.scene; r.pointOfView = stage.camera; return r
        }
        var writer: AVAssetWriter?, input: AVAssetWriterInput?, adaptor: AVAssetWriterInputPixelBufferAdaptor?
        if stills == nil {
            try? FileManager.default.removeItem(at: url)
            let w = try AVAssetWriter(outputURL: url, fileType: .mp4)
            let i = AVAssetWriterInput(mediaType: .video, outputSettings: [AVVideoCodecKey: AVVideoCodecType.h264, AVVideoWidthKey: Self.size.width, AVVideoHeightKey: Self.size.height,
                                                                          AVVideoCompressionPropertiesKey: [AVVideoAverageBitRateKey: 9_000_000]])
            i.expectsMediaDataInRealTime = false
            adaptor = AVAssetWriterInputPixelBufferAdaptor(assetWriterInput: i, sourcePixelBufferAttributes: [
                kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA, kCVPixelBufferWidthKey as String: Self.size.width, kCVPixelBufferHeightKey as String: Self.size.height])
            w.add(i); w.startWriting(); w.startSession(atSourceTime: .zero)
            writer = w; input = i
        } else { try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true) }

        script()
        let start = act.time
        var frame = 0, nextStill = 0.0, tail = 0
        while tail < 30, frame < Self.rate * 120 {
            let t = start + Double(frame) / Double(Self.rate)
            while act.time < t, !act.hand.done { act.step(); showSteps() }
            if act.hand.done { tail += 1 }
            realFeed.update { [act] in
                $0.orientation = act.budsOut ? act.feed.read().orientation : act.pod.truth
                let s = act.feed.read(); $0.frontPulse = s.frontPulse; $0.backPulse = s.backPulse
            }
            app.advance(to: t); real.advance(to: t)
            trail.append((t, arrowAt)); trail.removeAll { t - $0.t > 0.45 }
            if let stills {
                if t - start >= nextStill {
                    nextStill += stills
                    let bitmap = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: Int(Self.size.width), pixelsHigh: Int(Self.size.height), bitsPerSample: 8, samplesPerPixel: 4,
                                                  hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)!
                    draw(in: NSGraphicsContext(bitmapImageRep: bitmap)!.cgContext, t: t, cameras)
                    try bitmap.representation(using: .png, properties: [:])!.write(to: url.appendingPathComponent(String(format: "at-%05.1f.png", t - start)))
                }
            } else if let adaptor, let pool = adaptor.pixelBufferPool, let input {
                try autoreleasepool {
                    var made: CVPixelBuffer?
                    CVPixelBufferPoolCreatePixelBuffer(nil, pool, &made)
                    guard let buffer = made else { throw LessonError.message("No memory for a video frame.") }
                    CVPixelBufferLockBaseAddress(buffer, [])
                    if let c = CGContext(data: CVPixelBufferGetBaseAddress(buffer), width: Int(Self.size.width), height: Int(Self.size.height), bitsPerComponent: 8,
                                         bytesPerRow: CVPixelBufferGetBytesPerRow(buffer), space: CGColorSpace(name: CGColorSpace.sRGB)!,
                                         bitmapInfo: CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue) { draw(in: c, t: t, cameras) }
                    CVPixelBufferUnlockBaseAddress(buffer, [])
                    while !input.isReadyForMoreMediaData { usleep(1000) }
                    if !adaptor.append(buffer, withPresentationTime: CMTime(value: CMTimeValue(frame), timescale: CMTimeScale(Self.rate))) {
                        throw writer?.error ?? LessonError.message("The video couldn’t be written.")
                    }
                }
            }
            frame += 1
        }
        if let writer, let input {
            input.markAsFinished()
            let done = DispatchSemaphore(value: 0)
            writer.finishWriting { done.signal() }
            done.wait()
            if writer.status != .completed { throw writer.error ?? LessonError.message("The video couldn’t be finished.") }
        }
        let left = act.clicks.filter { $0.button == .left }.count, right = act.clicks.filter { $0.button == .right }.count
        print(String(format: "%.1f s, %d clicks, %d right clicks%@", Double(frame) / Double(Self.rate), left, right, act.hand.failures.isEmpty ? "" : ", problems: " + act.hand.failures.joined(separator: "; ")))
    }

    // MARK: Drawing a frame

    private func draw(in c: CGContext, t: Double, _ cameras: [SCNRenderer]) {
        c.translateBy(x: 0, y: Self.size.height); c.scaleBy(x: 1, y: -1)
        NSGraphicsContext.saveGraphicsState(); defer { NSGraphicsContext.restoreGraphicsState() }
        NSGraphicsContext.current = NSGraphicsContext(cgContext: c, flipped: true)
        NSColor(srgbRed: 0.055, green: 0.065, blue: 0.08, alpha: 1).setFill(); CGRect(origin: .zero, size: Self.size).fill()
        text("PodMouse simulation", CGPoint(x: 40, y: 38), 34, .semibold)
        text("Made-up motion and battery levels, the app’s real tracking code", CGPoint(x: 1880, y: 47), 22, .regular, grey: 0.62, align: 1)

        func picture(_ camera: SCNRenderer, _ box: CGRect, _ round: CGFloat, scale: CGFloat) {
            let image = camera.snapshot(atTime: t, with: CGSize(width: box.width * scale, height: box.height * scale), antialiasingMode: .multisampling4X)
            NSGraphicsContext.saveGraphicsState()
            NSBezierPath(roundedRect: box, xRadius: round, yRadius: round).addClip()
            image.draw(in: box, from: .zero, operation: .copy, fraction: 1, respectFlipped: true, hints: nil)
            NSGraphicsContext.restoreGraphicsState()
        }
        picture(cameras[0], Self.view, 26, scale: 1)
        pill(status, CGPoint(x: 60, y: 132), dot: status == "Getting ready" ? .systemOrange : .systemGreen)
        battery(right: 800, top: 132)
        if !act.budsOut {
            picture(cameras[1], Self.inset, 18, scale: 1)
            NSColor(white: 1, alpha: 0.35).setStroke()
            let edge = NSBezierPath(roundedRect: Self.inset, xRadius: 18, yRadius: 18); edge.lineWidth = 1.5; edge.stroke()
            text("The pretend hand", CGPoint(x: Self.inset.midX, y: Self.inset.maxY - 32), 16, .medium, align: 0.5)
        }
        desk(t)
        text(act.hand.caption, CGPoint(x: Self.size.width / 2, y: 952), 40, .semibold, align: 0.5)
    }

    private var arrowAt: CGPoint { let p = act.pointer; return p == .zero ? CGPoint(x: 500, y: 400) : p }
    private func place(_ p: CGPoint) -> CGPoint { CGPoint(x: Self.screen.minX + p.x * Self.screen.width / 1728, y: Self.screen.minY + p.y * Self.screen.height / 1117) }

    private func desk(_ t: Double) {
        let s = Self.screen
        NSColor.black.setFill(); NSBezierPath(roundedRect: s.insetBy(dx: -14, dy: -14), xRadius: 24, yRadius: 24).fill()
        NSGraphicsContext.saveGraphicsState()
        NSBezierPath(roundedRect: s, xRadius: 12, yRadius: 12).addClip()
        NSGradient(colors: [NSColor(srgbRed: 0.20, green: 0.30, blue: 0.48, alpha: 1), NSColor(srgbRed: 0.10, green: 0.14, blue: 0.25, alpha: 1)])!.draw(in: s, angle: 90)
        NSColor(white: 0, alpha: 0.28).setFill(); CGRect(x: s.minX, y: s.minY, width: s.width, height: 22).fill()
        let clicks = act.clicks, since = goalsSince()
        for (i, goal) in goals.enumerated() {
            let p = place(goal), hit = clicks.contains { $0.button == .left && hypot($0.at.x - goal.x, $0.at.y - goal.y) < 34 && $0.t > since }
            let circle = NSBezierPath(ovalIn: CGRect(x: p.x - 25, y: p.y - 25, width: 50, height: 50))
            (hit ? NSColor.systemGreen : NSColor(white: 1, alpha: 0.16)).setFill(); circle.fill()
            NSColor(white: 1, alpha: hit ? 0.9 : 0.6).setStroke(); circle.lineWidth = 2; circle.stroke()
            text(hit ? "✓" : "\(i + 1)", CGPoint(x: p.x, y: p.y - 14), 22, .semibold, align: 0.5)
        }
        for (a, b) in zip(trail, trail.dropFirst()) {
            NSColor(white: 1, alpha: 0.55 * max(0, 1 - (t - b.t) / 0.45)).setStroke()
            let line = NSBezierPath(); line.move(to: place(a.p)); line.line(to: place(b.p)); line.lineWidth = 4; line.lineCapStyle = .round; line.stroke()
        }
        for click in clicks {
            let age = t - click.t, p = place(click.at)
            if age >= 0, age < 0.6 {
                let r = 10 + 46 * age / 0.6, ring = NSBezierPath(ovalIn: CGRect(x: p.x - r, y: p.y - r, width: 2 * r, height: 2 * r))
                (click.button == .left ? NSColor.systemBlue : NSColor.systemOrange).withAlphaComponent(1 - age / 0.6).setStroke(); ring.lineWidth = 5; ring.stroke()
            }
            if click.button == .right, age >= 0, age < 1.5 {
                let menu = CGRect(x: p.x + 6, y: p.y + 6, width: 170, height: 104)
                NSColor(white: 0.16, alpha: 0.96).setFill(); NSBezierPath(roundedRect: menu, xRadius: 9, yRadius: 9).fill()
                for (k, item) in ["Open", "Copy", "Rename"].enumerated() { text(item, CGPoint(x: menu.minX + 16, y: menu.minY + 10 + CGFloat(k) * 30), 18, .regular) }
            }
        }
        let tip = place(arrowAt), arrow = NSBezierPath()
        for (i, v) in [(0, 0), (0, 17), (4, 13.4), (6.7, 19.4), (9.3, 18.3), (6.6, 12.4), (12, 12.4)].enumerated() {
            let q = CGPoint(x: tip.x + v.0 * 1.7, y: tip.y + v.1 * 1.7); i == 0 ? arrow.move(to: q) : arrow.line(to: q)
        }
        arrow.close(); arrow.lineJoinStyle = .round; arrow.lineWidth = 3.4
        NSColor.white.setStroke(); arrow.stroke(); NSColor.black.setFill(); arrow.fill()
        NSGraphicsContext.restoreGraphicsState()
    }
    /// Two sets of targets share places, so only clicks made since a set appeared count for it.
    private var shownFrom: [CGPoint] = [], shownAt = 0.0
    private func goalsSince() -> Double {
        if goals != shownFrom { shownFrom = goals; shownAt = act.time }
        return shownAt
    }

    private func pill(_ label: String, _ at: CGPoint, dot: NSColor) {
        let w = measure(label, 20, .medium).width + 56
        NSColor(white: 0, alpha: 0.38).setFill(); NSBezierPath(roundedRect: CGRect(x: at.x, y: at.y, width: w, height: 40), xRadius: 20, yRadius: 20).fill()
        dot.setFill(); NSBezierPath(ovalIn: CGRect(x: at.x + 16, y: at.y + 14, width: 12, height: 12)).fill()
        text(label, CGPoint(x: at.x + 38, y: at.y + 7), 20, .medium)
    }
    private func battery(right: CGFloat, top: CGFloat) {
        let box = CGRect(x: right - 264, y: top, width: 264, height: 88)
        NSColor(white: 0, alpha: 0.38).setFill(); NSBezierPath(roundedRect: box, xRadius: 18, yRadius: 18).fill()
        for (k, (name, level)) in [("L", 86), ("R", 84), ("Case", 62)].enumerated() {
            let x = box.minX + 48 + CGFloat(k) * 84
            text(name, CGPoint(x: x, y: top + 9), 17, .medium, grey: 0.75, align: 0.5)
            text("\(level)%", CGPoint(x: x, y: top + 31), 21, .semibold, align: 0.5)
            NSColor(white: 1, alpha: 0.2).setFill(); NSBezierPath(roundedRect: CGRect(x: x - 26, y: top + 67, width: 52, height: 6), xRadius: 3, yRadius: 3).fill()
            NSColor.systemGreen.setFill(); NSBezierPath(roundedRect: CGRect(x: x - 26, y: top + 67, width: 52 * CGFloat(level) / 100, height: 6), xRadius: 3, yRadius: 3).fill()
        }
    }

    private func styled(_ s: String, _ size: CGFloat, _ weight: NSFont.Weight, _ grey: CGFloat = 1) -> NSAttributedString {
        NSAttributedString(string: s, attributes: [.font: NSFont.systemFont(ofSize: size, weight: weight), .foregroundColor: NSColor(white: grey, alpha: 1)])
    }
    private func measure(_ s: String, _ size: CGFloat, _ weight: NSFont.Weight) -> CGSize { styled(s, size, weight).size() }
    private func text(_ s: String, _ at: CGPoint, _ size: CGFloat, _ weight: NSFont.Weight, grey: CGFloat = 1, align: CGFloat = 0) {
        let line = styled(s, size, weight, grey)
        line.draw(at: CGPoint(x: at.x - line.size().width * align, y: at.y))
    }
}

/// Pictures for checking the look without a screen, and the app's icon.
enum Pictures {
    /// The app's window in a few states, drawn without showing it. The last ones play the in-app simulation for real.
    @MainActor static func window(to folder: URL) throws {
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        NSApplication.shared.setActivationPolicy(.prohibited)
        let engine = Engine(), size = CGSize(width: 1120, height: 700)
        func shoot(_ name: String) throws {
            engine.stage.advance(to: clock())
            let still = engine.stage.picture(size: CGSize(width: 1482, height: 1400))
            let host = NSHostingView(rootView: MainView(engine: engine, still: still).frame(width: size.width, height: size.height))
            let window = NSWindow(contentRect: CGRect(origin: .zero, size: size), styleMask: [.titled], backing: .buffered, defer: false)
            window.contentView = host; host.layoutSubtreeIfNeeded()
            RunLoop.current.run(until: Date().addingTimeInterval(0.3))
            guard let bitmap = host.bitmapImageRepForCachingDisplay(in: host.bounds) else { throw LessonError.message("No picture was made.") }
            host.cacheDisplay(in: host.bounds, to: bitmap)
            try bitmap.representation(using: .png, properties: [:])!.write(to: folder.appendingPathComponent(name + ".png"))
        }
        func play(_ seconds: Double) {
            let end = clock() + seconds
            while clock() < end { RunLoop.current.run(until: Date().addingTimeInterval(1.0 / 60)); engine.stage.advance(to: clock()) }
        }
        play(4); try shoot("window-off")
        engine.startSimulation()
        play(2); try shoot("window-setup")
        let limit = clock() + 25
        while engine.report.stage != .live, clock() < limit { play(0.2) }
        play(2.5); try shoot("window-live")
        print("In real time: \(engine.report.stage == .live ? "set up" : "NOT set up"), \(Int(engine.report.rate.rounded())) samples a second")
        engine.stopSimulation()
    }

    static func save(_ image: NSImage, _ url: URL) throws {
        guard let tiff = image.tiffRepresentation, let png = NSBitmapImageRep(data: tiff)?.representation(using: .png, properties: [:]) else { throw LessonError.message("No picture was made.") }
        try png.write(to: url)
    }

    static func model(to folder: URL) throws {
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let feed = SceneFeed(), stage = StageScene(feed: feed)
        stage.engrave("shrla")
        let size = CGSize(width: 1000, height: 1000)
        func shoot(_ name: String, _ change: @escaping (inout SceneFeed.State) -> Void) throws {
            feed.update { $0 = SceneFeed.State(); $0.live = true; change(&$0) }
            stage.advance(to: 100, settle: true)
            if let image = stage.picture(size: size) { try save(image, folder.appendingPathComponent(name + ".png")) }
        }
        func turn(_ yaw: Double, _ pitch: Double, _ roll: Double = 0) -> Quat {
            Quat.about(Vec(0, 1, 0), degrees: yaw) * Quat.about(Vec(1, 0, 0), degrees: pitch) * Quat.about(Vec(0, 0, 1), degrees: roll)
        }
        try shoot("front") { $0.orientation = .identity }
        try shoot("tilted") { $0.orientation = turn(-32, 14, 6) }
        try shoot("light") { $0.orientation = turn(-14, 6); $0.light = .green; $0.lightUntil = 200 }
        try shoot("open") { $0.orientation = turn(-22, 26); $0.lidOpen = true; $0.light = .white; $0.lightUntil = 200 }
        try shoot("open-front") { $0.orientation = turn(0, 16); $0.lidOpen = true; $0.light = .green; $0.lightUntil = 200 }
        try shoot("open-side") { $0.orientation = turn(-48, 20); $0.lidOpen = true }
        try shoot("back") { $0.orientation = turn(158, 8) }
        try shoot("bottom") { $0.orientation = turn(24, -58) }
        try shoot("tap") { $0.orientation = turn(-18, 6); $0.frontPulse = 99.85 }
        try shoot("buds") { $0.orientation = turn(-20, 8); $0.subject = .buds }
    }

    static func icon(to folder: URL) throws {
        let feed = SceneFeed(), stage = StageScene(feed: feed)
        feed.update { $0.live = true; $0.orientation = Quat.about(Vec(0, 1, 0), degrees: -26) * Quat.about(Vec(1, 0, 0), degrees: 12) * Quat.about(Vec(0, 0, 1), degrees: 7) }
        stage.advance(to: 100, settle: true)
        guard let art = stage.picture(size: CGSize(width: 1024, height: 1024)) else { throw LessonError.message("No picture was made.") }
        for (points, scale) in [(16, 1), (16, 2), (32, 1), (32, 2), (128, 1), (128, 2), (256, 1), (256, 2), (512, 1), (512, 2)] {
            let n = points * scale, side = CGFloat(n)
            let bitmap = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: n, pixelsHigh: n, bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)!
            NSGraphicsContext.saveGraphicsState()
            NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: bitmap); NSGraphicsContext.current?.imageInterpolation = .high
            let box = CGRect(x: 0, y: 0, width: side, height: side).insetBy(dx: side * 0.098, dy: side * 0.098)
            NSBezierPath(roundedRect: box, xRadius: box.width * 0.225, yRadius: box.width * 0.225).addClip()
            art.draw(in: box, from: CGRect(x: 172, y: 172, width: 680, height: 680), operation: .copy, fraction: 1)
            NSGraphicsContext.restoreGraphicsState()
            try bitmap.representation(using: .png, properties: [:])!.write(to: folder.appendingPathComponent("icon_\(points)x\(points)\(scale == 2 ? "@2x" : "").png"))
        }
    }
}
