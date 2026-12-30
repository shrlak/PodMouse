import AppKit
import ApplicationServices
import Carbon.HIToolbox
import Combine
import simd

enum Place: String, CaseIterable, Identifiable {
    case auto, inCase, outOfCase
    var id: String { rawValue }
    var title: String {
        switch self { case .auto: return "Automatic"; case .inCase: return "In case"; case .outOfCase: return "Out" }
    }
}

/// Keyboard shortcuts that work in any app. They need no permission.
final class HotKeys {
    private var handlers: [UInt32: () -> Void] = [:], refs: [EventHotKeyRef?] = []
    init() {
        var kind = EventTypeSpec(eventClass: OSType(kEventClassKeyboard), eventKind: UInt32(kEventHotKeyPressed))
        InstallEventHandler(GetApplicationEventTarget(), { _, event, context in
            var id = EventHotKeyID()
            GetEventParameter(event, EventParamName(kEventParamDirectObject), EventParamType(typeEventHotKeyID), nil, MemoryLayout<EventHotKeyID>.size, nil, &id)
            Unmanaged<HotKeys>.fromOpaque(context!).takeUnretainedValue().handlers[id.id]?()
            return noErr
        }, 1, &kind, Unmanaged.passUnretained(self).toOpaque(), nil)
    }
    func add(_ key: Int, _ action: @escaping () -> Void) {
        let number = UInt32(handlers.count + 1); handlers[number] = action
        var ref: EventHotKeyRef?
        RegisterEventHotKey(UInt32(key), UInt32(controlKey | optionKey), EventHotKeyID(signature: 0x504F444D, id: number), GetApplicationEventTarget(), 0, &ref)
        refs.append(ref)
    }
}

@MainActor final class Engine: ObservableObject {
    enum Active { case none, podCase, buds }
    struct Guide: Equatable {
        enum Action: Equatable { case connect, retry, lidClosed, skipTaps, useAirPodsSound, openMotion, openAccessibility, worn }
        var title: String, detail: String
        var progress: Double?
        var action: Action?, actionTitle = ""
        var step: (Int, Int)?
        static func == (a: Guide, b: Guide) -> Bool {
            a.title == b.title && a.detail == b.detail && a.progress == b.progress && a.action == b.action && a.step?.0 == b.step?.0
        }
    }

    @Published private(set) var on = false
    @Published var place: Place { didSet { guard place != oldValue else { return }; defaults.set(place.rawValue, forKey: "place"); placeChanged() } }
    @Published var settings: PointerSettings { didSet { guard settings != oldValue else { return }; pipeline.apply(settings); saveSettings() } }
    @Published var engraving: String { didSet { defaults.set(engraving, forKey: "engraving"); stage.engrave(engraving) } }
    @Published private(set) var report = Pipeline.Report()
    @Published private(set) var caseState = CaseSource.State.off
    @Published private(set) var active = Active.none
    @Published private(set) var battery: Battery?
    @Published private(set) var problem: String?
    @Published private(set) var trusted = AXIsProcessTrusted()
    @Published private(set) var scrolling = false
    @Published private(set) var dragging = false
    @Published private(set) var simulating = false
    /// What the panel over the model shows. A simulation has its own made-up levels, never the real ones.
    var shownBattery: Battery? {
        simulating ? Battery(rows: [[4, 86, 2], [2, 84, 2], [8, 62, 2]]) : battery
    }
    @Published var askingConsent = false

    let feed = SceneFeed()
    let stage: StageScene
    let pipeline: Pipeline
    private let caseSource: CaseSource
    private let budSource: BudSource
    private let stem = StemButtons()
    private let hotKeys = HotKeys()
    private let defaults = UserDefaults.standard
    private var calibrations = Calibrations.load()
    private var timer: Timer?, budsAt = -100.0, budsLostAt = 0.0, batteryAt = -1000.0
    private var simulation: LiveSimulation?
    private let click = NSSound(named: "Tink")

    init() {
        place = Place(rawValue: defaults.string(forKey: "place") ?? "") ?? .auto
        engraving = defaults.string(forKey: "engraving") ?? "shrla"
        var s = PointerSettings()
        if let v = defaults.object(forKey: "speed") as? Double { s.speed = v }
        if let v = defaults.object(forKey: "smoothing") as? Double { s.smoothing = v }
        if let v = defaults.string(forKey: "style").flatMap(PointerStyle.init) { s.style = v }
        if let v = defaults.object(forKey: "backTap") as? Bool { s.backTapRightClicks = v }
        if let v = defaults.object(forKey: "holdStill") as? Bool { s.holdStillClicks = v }
        if let v = defaults.object(forKey: "holdStillTime") as? Double { s.holdStillTime = v }
        if let v = defaults.object(forKey: "clickSound") as? Bool { s.clickSound = v }
        settings = s
        stage = StageScene(feed: feed)
        let line = Pipeline(feed: feed)
        pipeline = line
        caseSource = CaseSource(queue: line.queue)
        budSource = BudSource(queue: line.queue) { line.budSample($0) }
        stage.engrave(engraving)
        line.apply(s)
        click?.volume = 0.35
        connectParts()
        AudioOutputGuard.shared.restoreAfterCrash()
        readBattery()
        timer = Timer.scheduledTimer(withTimeInterval: 0.25, repeats: true) { [weak self] _ in MainActor.assumeIsolated { self?.tick() } }
    }

    private func connectParts() {
        pipeline.onReport = { [weak self] r in DispatchQueue.main.async { self?.received(r) } }
        pipeline.onFrame = { [weak self] f in DispatchQueue.main.async { self?.keep(f) } }
        pipeline.onOffset = { [weak self] o in DispatchQueue.main.async { self?.keep(offset: o) } }
        pipeline.onGrip = { [weak self] g in DispatchQueue.main.async { self?.calibrations.budLateral = g; self?.calibrations.save() } }
        pipeline.cursor.onClick = { [weak self] _ in DispatchQueue.main.async { self?.clicked() } }
        caseSource.onRows = { [pipeline] rows in pipeline.caseRows(rows) }
        caseSource.onState = { [weak self] s in self?.caseChanged(s) }
        caseSource.onBattery = { [weak self] b in if self?.battery != b { self?.battery = b } }
        caseSource.onBudsOut = { [weak self] in
            guard let self, caseState != .stopping else { return }
            if place == .inCase { problem = "An AirPod is out of the case. Put it back, or choose Automatic." }
            caseSource.stop()
        }
        caseSource.onEnded = { [weak self] message, reopen in self?.caseEnded(message, reopen: reopen) }
        budSource.onConnection = { [weak self] there in if !there { self?.budsAt = -100 } }
        stem.onPress = { [weak self] press in
            guard let self, active == .buds else { return }
            switch press {
            case .once: pipeline.click(.left)
            case .twice: pipeline.click(.right)
            case .thrice: toggleScroll()
            }
        }
        hotKeys.add(kVK_ANSI_P) { [weak self] in self?.toggle() }
        hotKeys.add(kVK_ANSI_C) { [weak self] in self?.recentre() }
        hotKeys.add(kVK_ANSI_S) { [weak self] in self?.toggleScroll() }
        hotKeys.add(kVK_ANSI_D) { [weak self] in self?.toggleDrag() }
    }

    // MARK: What people do

    func toggle() { on ? turnOff() : turnOn() }

    func turnOn() {
        stopSimulation()
        problem = nil; on = true; budsLostAt = clock()
        if !AXIsProcessTrusted() { askForAccessibility() }
        pipeline.setPointing(true)
        if place == .inCase { connectCase() }
        tick(); showDemo()
    }
    func turnOff() {
        on = false; problem = nil; scrolling = false; dragging = false
        pipeline.setPointing(false)
        stopBuds(); caseSource.stop()
        active = .none; showDemo()
    }

    /// Asks once, because connecting to a closed case has effects the person should know about.
    func connectCase() {
        guard defaults.bool(forKey: "caseConsent") else { askingConsent = true; return }
        problem = nil
        if !on { on = true; pipeline.setPointing(true) }
        if caseSource.state == .openLid { caseSource.stop() }
        stopBuds()
        caseSource.start(waitForLid: false)
    }
    func consent() { defaults.set(true, forKey: "caseConsent"); askingConsent = false; connectCase() }
    func declineConsent() { askingConsent = false; if place == .inCase { on = false; pipeline.setPointing(false); showDemo() } }

    func perform(_ action: Guide.Action) {
        switch action {
        case .connect: connectCase()
        case .retry: problem = nil; if place == .outOfCase { tick() } else { connectCase() }
        case .lidClosed: caseSource.lidIsClosed()
        case .skipTaps: pipeline.skipTaps()
        case .useAirPodsSound: SoundOutput.useAirPods()
        case .openMotion: open("Privacy_Motion")
        case .openAccessibility: askForAccessibility(); open("Privacy_Accessibility")
        case .worn: pipeline.useWornGrip()
        }
    }
    func recentre() { pipeline.recentre() }
    func recalibrate() { pipeline.recalibrate() }
    func swapSides() { pipeline.swapSides() }
    func learnGrip() { pipeline.learnGrip() }
    func toggleScroll() { guard active != .none, on else { return }; scrolling.toggle(); pipeline.toggleScroll() }
    func toggleDrag() { guard active != .none, on, trusted else { return }; dragging.toggle(); pipeline.toggleDrag() }

    /// The status light. On the real case it answers a tap on the front; here, a click.
    func showLight(for seconds: Double = 5) {
        readBattery()
        let level = (caseState == .connecting || caseState == .closeLid ? battery?.buds : battery?.podCase) ?? battery?.buds
        feed.update { $0.light = level == nil ? .white : level! >= 95 ? .green : .amber; $0.lightUntil = clock() + seconds }
    }

    func startSimulation() {
        if on { turnOff() }
        guard simulation == nil else { return }
        simulating = true
        simulation = LiveSimulation(pipeline: pipeline)
        pipeline.setPointing(false)
        simulation?.start()
    }
    func stopSimulation() {
        guard simulation != nil else { return }
        simulation?.stop(); simulation = nil; simulating = false
        pipeline.endCase(); showDemo()
    }

    func quit() { if on { turnOff() }; caseSource.shutdown() }

    // MARK: Switching between the case and the earbuds

    private func tick() {
        let nowTrusted = AXIsProcessTrusted()
        if nowTrusted != trusted { trusted = nowTrusted }
        if clock() - batteryAt > 60 { readBattery() }
        guard on, !askingConsent else { return }
        let budsFresh = clock() - budsAt < 1.2
        switch place {
        case .outOfCase: startBuds()
        case .inCase: break
        case .auto:
            guard caseSource.state == .off || caseSource.state == .openLid else { return }
            startBuds()
            if budsFresh {
                budsLostAt = clock()
                // Listening for the lid shares the radio with the motion, so only do it when it's needed.
                if caseSource.state == .openLid { caseSource.stop() }
            } else if caseSource.state == .off, problem == nil, clock() - budsLostAt > 2, defaults.bool(forKey: "caseConsent") {
                caseSource.start(waitForLid: true)
            }
        }
        let next: Active = budsFresh && budSource.running ? .buds : (caseState == .streaming ? .podCase : .none)
        if next != active { active = next; showDemo() }
    }

    private func placeChanged() {
        problem = nil
        guard on else { return }
        switch place {
        case .outOfCase: caseSource.stop()
        case .inCase: stopBuds(); if caseSource.state == .off || caseSource.state == .openLid { connectCase() }
        case .auto: budsLostAt = clock()
        }
        tick(); showDemo()
    }

    private func startBuds() {
        guard !budSource.running else { return }
        pipeline.beginBuds(lateral: calibrations.budLateral ?? Vec(1, 0, 0))
        budSource.start(); stem.start()
    }
    private func stopBuds() {
        guard budSource.running else { return }
        budSource.stop(); stem.stop(); pipeline.endBuds(); budsAt = -100
    }

    private func caseChanged(_ state: CaseSource.State) {
        caseState = state
        switch state {
        case .connecting:
            stopBuds(); pipeline.beginCase()
            feed.update { $0.light = .white; $0.lightUntil = clock() + 60 }
        case .closeLid: showLight(for: 30)
        case .streaming:
            let key = calibrationKey
            pipeline.lidDidClose(frame: calibrations.frames[key], offset: calibrations.offset(key))
            showLight(for: 4)
        case .off, .stopping: feed.update { $0.lightUntil = -10 }; pipeline.endCase()
        case .openLid: break
        }
        tick(); showDemo()
    }

    private func caseEnded(_ message: String?, reopen: Bool) {
        guard on else { return }
        budsLostAt = clock()
        if reopen, place != .outOfCase {
            // The case ends every session after about half an hour. Opening the lid starts a new one.
            problem = nil
            DispatchQueue.main.async { self.caseSource.start(waitForLid: true) }
        } else if let message { problem = message }
        showDemo()
    }

    private var calibrationKey: String { Calibrations.key(address: caseSource.pair?.address ?? ClosedCaseAirPods.saved, bud: caseSource.firstBud) }
    private func keep(_ frame: CaseFrame) {
        guard !simulating else { return }
        calibrations.frames[calibrationKey] = frame; calibrations.save()
    }
    private func keep(offset: Vec) {
        guard !simulating, caseState == .streaming else { return }
        let key = calibrationKey
        calibrations.offsets[key] = [offset.x, offset.y, offset.z]; calibrations.offsetTimes[key] = Date().timeIntervalSince1970
        calibrations.save()
    }

    private func received(_ new: Pipeline.Report) {
        let old = report
        report = new
        if budSource.running, caseState == .off || caseState == .openLid, clock() - new.lastSample < 1 { budsAt = new.lastSample }
        if old.stage != new.stage || old.gripLearning != new.gripLearning { showDemo() }
    }
    private func clicked() {
        if settings.clickSound { click?.stop(); click?.play() }
        if dragging { dragging = false }
        if active == .podCase { showLight(for: 1.2) }
    }

    private func readBattery() {
        batteryAt = clock()
        guard caseState != .streaming else { return }
        let address = ClosedCaseAirPods.saved
        DispatchQueue.global(qos: .utility).async {
            guard let data = ClosedCaseAirPods.toolOutput("/usr/sbin/system_profiler", ["SPBluetoothDataType", "-json"], timeout: 20),
                  let found = Battery(system: data, address: address) else { return }
            DispatchQueue.main.async { if self.battery != found { self.battery = found } }
        }
    }
    private func saveSettings() {
        for (key, value) in ["speed": settings.speed, "smoothing": settings.smoothing, "style": settings.style.rawValue, "backTap": settings.backTapRightClicks,
                             "holdStill": settings.holdStillClicks, "holdStillTime": settings.holdStillTime, "clickSound": settings.clickSound] as [String: Any] {
            defaults.set(value, forKey: key)
        }
    }
    private func askForAccessibility() {
        _ = AXIsProcessTrustedWithOptions([kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String: true] as CFDictionary)
    }
    private func open(_ pane: String) {
        NSWorkspace.shared.open(URL(string: "x-apple.systempreferences:com.apple.preference.security?\(pane)")!)
    }

    // MARK: What to show

    /// The 3D model acts out the next step whenever it isn't following the real thing.
    private func showDemo() {
        let demo: SceneFeed.Demo, lidOpen: Bool
        var subject = SceneFeed.Subject.podCase
        switch (caseState, report.stage) {
        case _ where report.gripLearning: (demo, lidOpen, subject) = (.tiltUp, false, .buds)
        case (.openLid, _) where place == .inCase || !budSource.running: (demo, lidOpen) = (.openLid, true)
        case (.connecting, _): (demo, lidOpen) = (.openLid, true)
        case (.closeLid, _): (demo, lidOpen) = (.closeLid, true)
        case (_, .calibrating(.setDown)): (demo, lidOpen) = (.setDown, false)
        case (_, .calibrating(.pickUp)), (.streaming, .holdUp): (demo, lidOpen) = (.pickUp, false)
        case (_, .calibrating(.turnRight)): (demo, lidOpen) = (.turnRight, false)
        case (_, .calibrating(.tapFront)): (demo, lidOpen) = (.tapFront, false)
        default: (demo, lidOpen) = (.sway, false); if on, place == .outOfCase || active == .buds { subject = .buds }
        }
        feed.update {
            $0.demo = demo; $0.lidOpen = lidOpen
            if active == .none, !simulating || report.stage != .live { $0.subject = subject; if caseState != .streaming, !simulating { $0.live = false } }
        }
    }

    var live: Bool { active == .buds ? !report.gripLearning : report.stage == .live }

    var guide: Guide? {
        if simulating { return calibrationGuide ?? Guide(title: "Simulation", detail: "Made-up motion and battery levels, the real tracking code. Your pointer isn’t touched.") }
        guard on else { return nil }
        if let problem { return Guide(title: "That didn’t work", detail: problem, action: .retry, actionTitle: "Try again") }
        if report.gripLearning {
            return Guide(title: "Tilt it up", detail: "Hold the AirPod the way you want to use it, then tilt it up about 20°.", progress: report.progress, action: .worn, actionTitle: "I’m wearing them")
        }
        switch caseState {
        case .openLid where active == .none:
            return Guide(title: "Open the lid", detail: "Leave both AirPods in the case. To use them out of the case, put them in and play sound from this Mac.")
        case .connecting: return Guide(title: "Connecting", detail: "Keep the lid open. This takes a few seconds.")
        case .closeLid: return Guide(title: "Close the lid", detail: "Motion is arriving.", action: .lidClosed, actionTitle: "The lid is closed")
        case .streaming:
            if let guide = calibrationGuide { return guide }
            if report.stage == .holdUp { return Guide(title: "Hold it upright", detail: "Lid at the top, front facing you.", progress: report.progress) }
        case .stopping: return Guide(title: "Disconnecting", detail: "Stopping the sensors.")
        default: break
        }
        if !trusted, active != .none {
            return Guide(title: "Allow PodMouse to move the pointer", detail: "Turn on PodMouse in Privacy & Security, under Accessibility.", action: .openAccessibility, actionTitle: "Open Settings")
        }
        if active != .none { return nil }
        if place != .inCase {
            if BudSource.denied { return Guide(title: "Motion access is off", detail: "Turn on PodMouse in Privacy & Security, under Motion & Fitness.", action: .openMotion, actionTitle: "Open Settings") }
            if SoundOutput.airPodsAvailable, !SoundOutput.onAirPods {
                return Guide(title: "Play sound through your AirPods", detail: "AirPods only send motion to the device they play sound for.", action: .useAirPodsSound, actionTitle: "Use AirPods")
            }
            return place == .auto
                ? Guide(title: "Where are your AirPods?", detail: "Put them in your ears, or leave them in the case and connect it.", action: .connect, actionTitle: "Connect the case")
                : Guide(title: "Waiting for your AirPods", detail: "Put them in and connect them to this Mac.")
        }
        return nil
    }

    private var calibrationGuide: Guide? {
        guard case .calibrating(let step) = report.stage else { return nil }
        let place = (step.rawValue + 1, 4)
        switch step {
        case .setDown: return Guide(title: "Lay it on its back", detail: "On a table, front facing up. Let go until the bar is full.", progress: report.progress, step: place)
        case .pickUp: return Guide(title: "Hold it upright", detail: "Lid at the top, front facing you. The straighter, the more exact.", progress: report.progress, step: place)
        case .turnRight: return Guide(title: "Turn it to the right", detail: "As if its back were a laser aimed at the right edge of your screen.", progress: report.progress, step: place)
        case .tapFront:
            return Guide(title: report.tapTooSoft ? "A little firmer" : "Tap the front three times", detail: report.tapsHeard > 0 ? "\(report.tapsHeard) of 3" : "Hold it still and tap with a finger, about a second apart.",
                         progress: Double(report.tapsHeard) / 3, action: .skipTaps, actionTitle: "Skip", step: place)
        case .done: return nil
        }
    }

    var status: String {
        if simulating { return "Simulation" }
        guard on else { return "Off" }
        switch active {
        case .podCase where report.stage == .live: return "In the case · \(Int(report.rate.rounded())) Hz"
        case .buds: return "Out of the case · \(Int(report.rate.rounded())) Hz"
        default: return problem == nil ? "Getting ready" : "Not connected"
        }
    }
}
