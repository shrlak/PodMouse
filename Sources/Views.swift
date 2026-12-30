import SceneKit
import SwiftUI

/// The live 3D picture. Drag to look around the case, click its front for the status light.
final class CaseView: SCNView {
    var feed: SceneFeed?
    var onPress: (() -> Void)?
    private var from: CGPoint?, moved = false
    override var acceptsFirstResponder: Bool { true }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
    override func mouseDown(with event: NSEvent) { from = event.locationInWindow; moved = false }
    override func mouseDragged(with event: NSEvent) {
        guard let from else { return }
        let dx = event.locationInWindow.x - from.x, dy = event.locationInWindow.y - from.y
        if hypot(dx, dy) > 4 { moved = true }
        guard moved else { return }
        feed?.update { $0.orbit = SIMD2(Double(-dx) * 0.45, min(60, max(-14, Double(dy) * 0.35))) }
    }
    override func mouseUp(with event: NSEvent) {
        if !moved, !hitTest(convert(event.locationInWindow, from: nil), options: [.searchMode: SCNHitTestSearchMode.closest.rawValue]).isEmpty { onPress?() }
        feed?.update { $0.orbit = .zero }
        from = nil
    }
}

struct LiveCase: NSViewRepresentable {
    let engine: Engine
    func makeNSView(context: Context) -> CaseView {
        let view = CaseView()
        view.scene = engine.stage.scene
        view.pointOfView = engine.stage.camera
        view.delegate = engine.stage
        view.feed = engine.feed
        view.onPress = { [weak engine] in engine?.showLight() }
        view.antialiasingMode = .multisampling4X
        view.preferredFramesPerSecond = NSScreen.main?.maximumFramesPerSecond ?? 60
        view.rendersContinuously = true
        view.isPlaying = true
        view.setAccessibilityLabel("Live 3D model of your AirPods")
        return view
    }
    func updateNSView(_ view: CaseView, context: Context) {}
}

struct MainView: View {
    @ObservedObject var engine: Engine
    /// Stands in for the live view when a picture of the window is made without a screen.
    var still: NSImage?

    var body: some View {
        HStack(spacing: 0) {
            ZStack {
                if let still { Image(nsImage: still).resizable().scaledToFill().frame(minWidth: 0, minHeight: 0).clipped() } else { LiveCase(engine: engine) }
                VStack(spacing: 0) {
                    HStack(alignment: .top) { StatusPill(engine: engine); Spacer(); BatteryPanel(battery: engine.shownBattery) }
                    Spacer()
                    if let guide = engine.guide { GuideCard(guide: guide) { engine.perform($0) } }
                    else if !engine.on { StartCard(engine: engine) }
                }
                .padding(18)
            }
            .frame(minWidth: 520, maxWidth: .infinity, minHeight: 560, maxHeight: .infinity)
            .environment(\.colorScheme, .dark)
            Divider()
            Controls(engine: engine).frame(width: 318)
        }
        .sheet(isPresented: $engine.askingConsent) { ConsentSheet(engine: engine) }
    }
}

struct StatusPill: View {
    @ObservedObject var engine: Engine
    var body: some View {
        HStack(spacing: 7) {
            Circle().fill(engine.simulating ? .blue : engine.on && engine.live && engine.active != .none ? .green : engine.on ? .orange : .gray).frame(width: 8, height: 8)
            Text(engine.status).monospacedDigit()
            if engine.scrolling { Text("Scrolling").foregroundStyle(.secondary) }
            if engine.dragging { Text("Dragging").foregroundStyle(.secondary) }
        }
        .font(.callout.weight(.medium))
        .padding(.horizontal, 12).padding(.vertical, 7)
        .background(.ultraThinMaterial, in: Capsule())
        .accessibilityElement(children: .combine)
    }
}

struct BatteryPanel: View {
    let battery: Battery?
    var body: some View {
        if let battery, !battery.isEmpty {
            HStack(spacing: 14) {
                cell("L", "airpodpro.left", battery.left, battery.charging.contains("L"))
                cell("R", "airpodpro.right", battery.right, battery.charging.contains("R"))
                cell("Case", "airpodspro.chargingcase.wireless.fill", battery.podCase, battery.charging.contains("C"))
            }
            .padding(.horizontal, 14).padding(.vertical, 9)
            .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 14))
        }
    }
    @ViewBuilder private func cell(_ name: String, _ icon: String, _ level: Int?, _ charging: Bool) -> some View {
        if let level {
            VStack(spacing: 5) {
                Image(systemName: icon).font(.system(size: 17)).frame(height: 20)
                HStack(spacing: 2) {
                    Text("\(level)%").font(.callout.weight(.semibold)).monospacedDigit()
                    if charging { Image(systemName: "bolt.fill").font(.system(size: 9)).foregroundStyle(.green) }
                }
                Capsule().fill(.white.opacity(0.18)).frame(width: 38, height: 4)
                    .overlay(alignment: .leading) { Capsule().fill(level <= 20 ? .red : .green).frame(width: max(4, 38 * Double(level) / 100), height: 4) }
            }
            .accessibilityElement(children: .ignore)
            .accessibilityLabel("\(name == "L" ? "Left AirPod" : name == "R" ? "Right AirPod" : "Case") \(level) percent\(charging ? ", charging" : "")")
        }
    }
}

struct GuideCard: View {
    let guide: Engine.Guide
    let perform: (Engine.Guide.Action) -> Void
    var body: some View {
        VStack(spacing: 10) {
            if let step = guide.step {
                HStack(spacing: 6) { ForEach(1...step.1, id: \.self) { n in Capsule().fill(n <= step.0 ? Color.accentColor : .white.opacity(0.22)).frame(width: 24, height: 4) } }
                    .accessibilityLabel("Step \(step.0) of \(step.1)")
            }
            Text(guide.title).font(.title2.weight(.semibold))
            Text(guide.detail).foregroundStyle(.secondary).multilineTextAlignment(.center).fixedSize(horizontal: false, vertical: true)
            if let progress = guide.progress { ProgressView(value: min(1, max(0, progress))).frame(width: 220) }
            if let action = guide.action { Button(guide.actionTitle) { perform(action) }.controlSize(.large).padding(.top, 2) }
        }
        .padding(20).frame(maxWidth: 420)
        .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 20))
    }
}

struct StartCard: View {
    @ObservedObject var engine: Engine
    var body: some View {
        VStack(spacing: 12) {
            Text("Point with your AirPods").font(.title2.weight(.semibold))
            Text("In your ears, in your hand, or shut in the case.").foregroundStyle(.secondary)
            HStack {
                Button("Turn on") { engine.turnOn() }.keyboardShortcut(.defaultAction)
                Button("Play a simulation") { engine.startSimulation() }
            }
            .controlSize(.large)
        }
        .padding(20)
        .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 20))
    }
}

struct Controls: View {
    @ObservedObject var engine: Engine
    var body: some View {
        Form {
            Section {
                Toggle("Pointer", isOn: Binding(get: { engine.on }, set: { $0 ? engine.turnOn() : engine.turnOff() })).font(.headline)
                Picker("AirPods", selection: $engine.place) { ForEach(Place.allCases) { Text($0.title).tag($0) } }.pickerStyle(.segmented)
                if engine.simulating { Button("Stop the simulation") { engine.stopSimulation() } }
            }
            Section("Movement") {
                Picker("Style", selection: $engine.settings.style) { ForEach(PointerStyle.allCases) { Text($0.title).tag($0) } }
                    .help("Mouse is steadier when slow and faster when quick. Laser keeps a fixed match between angle and distance.")
                slider("Speed", $engine.settings.speed, 0.4...2.5, "tortoise", "hare")
                slider("Steadiness", $engine.settings.smoothing, 0...1, "hand.raised.slash", "hand.raised")
            }
            Section("Clicking") {
                row("Click", "Tap the front", "Press the stem")
                row("Right click", "Tap the back", "Press twice")
                Toggle("Tap the back to right-click", isOn: $engine.settings.backTapRightClicks)
                Toggle("Click by holding still", isOn: $engine.settings.holdStillClicks)
                if engine.settings.holdStillClicks {
                    LabeledContent("After") { Stepper(String(format: "%.1f s", engine.settings.holdStillTime), value: $engine.settings.holdStillTime, in: 0.5...3, step: 0.1) }
                }
                Toggle("Click sound", isOn: $engine.settings.clickSound)
            }
            Section("Your case") {
                TextField("Engraving", text: $engine.engraving, prompt: Text("None"))
                Button("Show the status light") { engine.showLight() }
            }
            Section("If it feels wrong") {
                Button("Calibrate the case again") { engine.recalibrate() }.disabled(engine.caseState != .streaming)
                Button("Swap left and right") { engine.swapSides() }.disabled(engine.active != .podCase)
                Button("Hold an AirPod in your hand…") { engine.learnGrip() }.disabled(engine.active != .buds)
            }
            Section("Shortcuts") {
                shortcut("Pointer on or off", "P"); shortcut("Centre the pointer", "C"); shortcut("Scroll instead of move", "S"); shortcut("Hold the button to drag", "D")
            }
        }
        .formStyle(.grouped)
    }
    private func slider(_ name: String, _ value: Binding<Double>, _ range: ClosedRange<Double>, _ low: String, _ high: String) -> some View {
        Slider(value: value, in: range) { Text(name) } minimumValueLabel: { Image(systemName: low).foregroundStyle(.secondary) } maximumValueLabel: { Image(systemName: high).foregroundStyle(.secondary) }
    }
    private func row(_ name: String, _ inCase: String, _ out: String) -> some View {
        LabeledContent(name) { VStack(alignment: .trailing, spacing: 1) { Text("Case: \(inCase)"); Text("AirPod: \(out)") }.font(.callout) }
    }
    private func shortcut(_ name: String, _ key: String) -> some View {
        LabeledContent(name) { Text("⌃⌥\(key)").monospaced() }
    }
}

struct ConsentSheet: View {
    @ObservedObject var engine: Engine
    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("Before you connect the case").font(.title2.weight(.semibold))
            Text("Apple has no official way to read motion from a closed case. PodMouse uses a method worked out by other developers, so a macOS or AirPods update may break it.")
            VStack(alignment: .leading, spacing: 10) {
                point("waveform.slash", "Your AirPods disconnect for a moment, so don’t start during a call.")
                point("doc.badge.gearshape", "Ending a session uses up diagnostic records stored in the case.")
                point("clock", "The case ends each session after about 30 minutes. Opening and closing the lid starts another.")
                point("iphone.slash", "If your iPhone is holding the AirPods, turn off its Bluetooth first.")
            }
            HStack { Spacer(); Button("Not now", role: .cancel) { engine.declineConsent() }.keyboardShortcut(.cancelAction); Button("Connect") { engine.consent() }.keyboardShortcut(.defaultAction) }
                .controlSize(.large).padding(.top, 4)
        }
        .padding(24).frame(width: 440)
    }
    private func point(_ icon: String, _ text: String) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 10) { Image(systemName: icon).foregroundStyle(.secondary).frame(width: 20); Text(text).fixedSize(horizontal: false, vertical: true) }
    }
}

final class AppDelegate: NSObject, NSApplicationDelegate {
    static var engine: Engine?
    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { false }
    func applicationWillTerminate(_ notification: Notification) { MainActor.assumeIsolated { AppDelegate.engine?.quit() } }
}

struct PodMouseApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var delegate
    @StateObject private var engine: Engine
    init() { let e = Engine(); AppDelegate.engine = e; _engine = StateObject(wrappedValue: e) }

    var body: some Scene {
        Window("PodMouse", id: "main") { MainView(engine: engine) }
            .defaultSize(width: 1060, height: 700)
            .commands { CommandGroup(after: .appInfo) { Button("Play a simulation") { engine.startSimulation() } } }
        MenuBarExtra { MenuItems(engine: engine) } label: { Image(systemName: engine.on ? "cursorarrow.motionlines" : "cursorarrow") }
    }
}

struct MenuItems: View {
    @ObservedObject var engine: Engine
    @Environment(\.openWindow) private var openWindow
    var body: some View {
        Text(engine.status)
        if let b = engine.battery {
            Text([b.left.map { "L \($0)%" }, b.right.map { "R \($0)%" }, b.podCase.map { "Case \($0)%" }].compactMap { $0 }.joined(separator: "   "))
        }
        Divider()
        Button(engine.on ? "Turn pointer off" : "Turn pointer on") { engine.toggle() }
        Button("Centre the pointer") { engine.recentre() }.disabled(engine.active == .none)
        Divider()
        Button("Open PodMouse") { openWindow(id: "main"); NSApp.activate() }
        Button("Quit PodMouse") { NSApp.terminate(nil) }
    }
}
