import AVFoundation
import CoreAudio
import CoreMotion
import CryptoKit
import Foundation
import MediaPlayer
import simd

struct Battery: Equatable {
    var left: Int?, right: Int?, podCase: Int?
    var charging: Set<String> = []
    var isEmpty: Bool { left == nil && right == nil && podCase == nil }
    var buds: Int? { [left, right].compactMap { $0 }.min() }

    /// Rows as the helper reports them: component (2 right, 4 left, 8 case), level, status (1 charging, 4 absent).
    init?(rows: Any?) {
        guard let rows = rows as? [[Int]], !rows.isEmpty else { return nil }
        for row in rows where row.count == 3 && row[2] != 4 && (0...100).contains(row[1]) {
            let key: String
            switch row[0] {
            case 2: right = row[1]; key = "R"
            case 4: left = row[1]; key = "L"
            case 8: podCase = row[1]; key = "C"
            default: continue
            }
            if row[2] == 1 { charging.insert(key) }
        }
        if isEmpty { return nil }
    }
    /// What macOS itself knows, from `system_profiler`, for the chosen pair.
    init?(system data: Data, address: String?) {
        guard let root = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
              let info = (root["SPBluetoothDataType"] as? [[String: Any]])?.first else { return nil }
        func level(_ v: Any?) -> Int? { (v as? String).flatMap { Int($0.filter(\.isNumber)) } }
        for entry in info["device_connected"] as? [[String: Any]] ?? [] {
            for case let device as [String: Any] in entry.values {
                let found = Battery(left: level(device["device_batteryLevelLeft"]), right: level(device["device_batteryLevelRight"]),
                                    podCase: level(device["device_batteryLevelCase"]))
                guard !found.isEmpty else { continue }
                if let address, let its = device["device_address"] as? String, ClosedCaseAirPods.normalized(its) != ClosedCaseAirPods.normalized(address) { continue }
                self = found; return
            }
        }
        return nil
    }
    init(left: Int?, right: Int?, podCase: Int?) { self.left = left; self.right = right; self.podCase = podCase }
}

// MARK: Out of the case

/// Apple's own headphone motion, for earbuds in the ears or in a hand.
final class BudSource: NSObject, CMHeadphoneMotionManagerDelegate {
    private let manager = CMHeadphoneMotionManager()
    private let operations = OperationQueue()
    private let onSample: (BudSample) -> Void
    var onConnection: ((Bool) -> Void)?
    private(set) var running = false
    private var flipped: Bool?      // whether the attitude maps world to device

    init(queue: DispatchQueue, onSample: @escaping (BudSample) -> Void) {
        self.onSample = onSample
        super.init()
        operations.underlyingQueue = queue; operations.maxConcurrentOperationCount = 1
        manager.delegate = self
    }

    static var denied: Bool { [.denied, .restricted].contains(CMHeadphoneMotionManager.authorizationStatus()) }

    func start() {
        guard !running, manager.isDeviceMotionAvailable else { return }
        running = true
        manager.startDeviceMotionUpdates(to: operations) { [weak self] motion, _ in
            guard let self, let m = motion else { return }
            let g = Vec(m.gravity.x, m.gravity.y, m.gravity.z), n = simd_length(g)
            guard n > 0.5 else { return }
            let raw = m.attitude.quaternion
            var q = Quat(ix: raw.x, iy: raw.y, iz: raw.z, r: raw.w)
            // Core Motion's world has +Z up. Gravity tells which way round the quaternion works, so nothing is assumed.
            let straight = q.act(g / n).z, inverse = q.inverse.act(g / n).z
            if flipped == nil, abs(straight - inverse) > 0.3 { flipped = inverse < straight }
            if flipped == true { q = q.inverse }
            let toScene = Quat.about(Vec(1, 0, 0), degrees: -90)
            onSample(BudSample(t: m.timestamp, rate: Vec(m.rotationRate.x, m.rotationRate.y, m.rotationRate.z), up: -g / n, attitude: (toScene * q).normalized))
        }
    }
    func stop() { guard running else { return }; running = false; manager.stopDeviceMotionUpdates() }
    func headphoneMotionManagerDidConnect(_ manager: CMHeadphoneMotionManager) { DispatchQueue.main.async { self.onConnection?(true) } }
    func headphoneMotionManagerDidDisconnect(_ manager: CMHeadphoneMotionManager) { DispatchQueue.main.async { self.onConnection?(false) } }
}

/// Stem presses reach apps as media keys, so PodMouse becomes the "Now Playing" app while the earbuds point.
final class StemButtons {
    enum Press { case once, twice, thrice }
    var onPress: ((Press) -> Void)?
    private var targets: [(MPRemoteCommand, Any)] = []
    private let engine = AVAudioEngine(), player = AVAudioPlayerNode()
    private(set) var running = false
    private var lastPress = 0.0

    func start() {
        guard !running else { return }
        running = true
        let centre = MPRemoteCommandCenter.shared()
        let pairs: [(MPRemoteCommand, Press)] = [(centre.togglePlayPauseCommand, .once), (centre.playCommand, .once), (centre.pauseCommand, .once),
                                                 (centre.nextTrackCommand, .twice), (centre.previousTrackCommand, .thrice)]
        for (command, press) in pairs {
            command.isEnabled = true
            targets.append((command, command.addTarget { [weak self] _ in
                guard let self else { return .commandFailed }
                let now = ProcessInfo.processInfo.systemUptime
                // Some presses arrive as two commands at once.
                if now - lastPress > 0.12 { lastPress = now; DispatchQueue.main.async { self.onPress?(press) } }
                DispatchQueue.main.async { self.claim() }
                return .success
            }))
        }
        claim()
        // Silence keeps the audio link, and with it the motion, awake.
        if let format = AVAudioFormat(standardFormatWithSampleRate: 44100, channels: 2),
           let quiet = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 44100) {
            quiet.frameLength = 44100
            if player.engine == nil { engine.attach(player); engine.connect(player, to: engine.mainMixerNode, format: format) }
            if (try? engine.start()) != nil { player.scheduleBuffer(quiet, at: nil, options: .loops); player.play() }
        }
    }
    private func claim() {
        guard running else { return }
        MPNowPlayingInfoCenter.default().nowPlayingInfo = [MPMediaItemPropertyTitle: "PodMouse pointer", MPNowPlayingInfoPropertyPlaybackRate: 1.0]
        MPNowPlayingInfoCenter.default().playbackState = .playing
    }
    func stop() {
        guard running else { return }
        running = false
        for (command, target) in targets { command.removeTarget(target) }
        targets = []
        player.stop(); engine.stop()
        MPNowPlayingInfoCenter.default().playbackState = .stopped
        MPNowPlayingInfoCenter.default().nowPlayingInfo = nil
    }
}

enum SoundOutput {
    private static func airPods() -> PointerAudioDevice? {
        PointerAudioHardware.outputs().first { $0.alive && PointerAudioOutputPolicy(targetAddress: ClosedCaseAirPods.saved).isAirPods($0) }
    }
    /// Earbuds only send motion to the device they play sound for.
    static var onAirPods: Bool {
        guard let id = PointerAudioHardware.current(.playback) else { return false }
        return airPods()?.id == id
    }
    static var airPodsAvailable: Bool { airPods() != nil }
    @discardableResult static func useAirPods() -> Bool {
        guard let device = airPods() else { return false }
        return PointerAudioHardware.select(device, for: .playback) == noErr
    }
}

// MARK: In the case

/// Runs the two Bluetooth helpers that keep earbuds in a closed case sending motion. The helpers and the
/// order of steps come from AirPointer (Andy Gao, MIT); see Vendor/AirPointer.
final class CaseSource {
    enum State: Equatable { case off, openLid, connecting, closeLid, streaming, stopping }

    private(set) var state = State.off { didSet { if state != oldValue { onState?(state) } } }
    var onState: ((State) -> Void)?
    var onRows: (([[Double]]) -> Void)?          // on the motion queue
    var onBattery: ((Battery) -> Void)?
    /// A message when something went wrong, and whether opening the lid again is all it needs.
    var onEnded: ((String?, _ reopen: Bool) -> Void)?
    var onBudsOut: (() -> Void)?
    private(set) var pair: ClosedCaseAirPods?
    /// Which bud the battery report lists first. The buds' sensors are mirror images, so each keeps its own calibration.
    private(set) var firstBud = "?"

    private let queue: DispatchQueue
    private let bluetooth = ClosedCaseBluetoothAccess()
    private var watcher: ClosedCaseLidWatcher?, restore: Process?, helper: Process?
    private var silence: PointerSilentOutput?
    private var reader: DispatchSourceRead?
    private var session: URL?, log: FileHandle?
    private var timer: Timer?, attempt = 0, retries = 0
    private var ready = false, closed = false, streamed = false, stoppedAt = 0.0, startedAt = 0.0, closedAt = 0.0
    private var lastLease = 0.0, budsOutSince: Double?
    private var failure: String?
    private var activity: NSObjectProtocol?

    static let folder = airPointerDataFolder
    private var recording: URL? { session?.appendingPathComponent("recording", isDirectory: true) }

    init(queue: DispatchQueue) { self.queue = queue }

    /// `waitForLid` listens for the case's own "lid opened" broadcast before doing anything to the connection.
    func start(waitForLid: Bool) {
        guard state == .off else { return }
        attempt += 1; retries = 0; failure = nil; streamed = false
        let token = attempt
        state = waitForLid ? .openLid : .connecting
        bluetooth.request { [weak self] allowed in
            guard let self, attempt == token, state != .off else { return }
            guard allowed else { finish(ClosedCaseAirPods.bluetoothDenied, reopen: false); return }
            ClosedCaseAirPods.survey { [weak self] survey in
                guard let self, attempt == token, state != .off else { return }
                switch ClosedCaseAirPods.choose(survey, saved: ClosedCaseAirPods.saved) {
                case .chosen(let found):
                    do { try ClosedCaseAirPods.save(found) } catch { finish("PodMouse couldn’t save which AirPods to use. Free some disk space, then connect again.", reopen: false); return }
                    pair = found
                    if waitForLid || !found.connected { listen(found, token: token) } else { launch() }
                case let other: finish(other.failure, reopen: false)
                }
            }
        }
    }

    private func listen(_ pair: ClosedCaseAirPods, token: Int) {
        state = .openLid
        let w = ClosedCaseLidWatcher(productID: pair.productID) { [weak self] in
            guard let self, attempt == token, state == .openLid else { return }
            watcher?.stop(); watcher = nil
            launch()
        }
        watcher = w; w.start()
    }

    private func launch() {
        state = .connecting; ready = false; closed = false; budsOutSince = nil
        guard let tool = Bundle.main.url(forResource: "ClosedCaseRestore", withExtension: "bin") else { finish("A part of PodMouse is missing. Build it again.", reopen: false); return }
        // Only now: while just listening for the lid, earbuds in the ears must keep the sound.
        AudioOutputGuard.shared.sessionStarted(target: pair?.address)
        do {
            let root = Self.folder.appendingPathComponent("Sessions", isDirectory: true)
            prune(root)
            let folder = root.appendingPathComponent(UUID().uuidString, isDirectory: true)
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
            session = folder
            let logURL = folder.appendingPathComponent("helper.log")
            FileManager.default.createFile(atPath: logURL.path, contents: nil, attributes: [.posixPermissions: 0o600])
            log = try FileHandle(forWritingTo: logURL)
            lastLease = 0; renewLease()
            if silence == nil, let pair { silence = PointerSilentOutput(targetAddress: pair.address) }
            if activity == nil {
                activity = ProcessInfo.processInfo.beginActivity(options: [.userInitiatedAllowingIdleSystemSleep, .latencyCritical], reason: "Pointing with AirPods")
            }
            startedAt = now
            let process = Process()
            process.executableURL = tool; process.arguments = [ClosedCaseAirPods.targetURL.path]
            process.standardOutput = log; process.standardError = log
            process.terminationHandler = { [weak self] done in DispatchQueue.main.async {
                guard let self, self.restore === done else { return }
                self.restore = nil
                if self.state == .stopping { self.finish(nil, reopen: false) }
                else if done.terminationStatus == 0 { self.launchHelper() }
                else { self.finish(ClosedCaseAirPods.restoreFailure(done.terminationStatus), reopen: done.terminationStatus == 3) }
            } }
            try process.run(); restore = process
            schedule()
        } catch { finish("PodMouse couldn’t start the connection: \(error.localizedDescription)", reopen: false) }
    }

    private func launchHelper() {
        guard let tool = Bundle.main.url(forResource: "ClosedCaseMotion", withExtension: "bin"), let recording else { finish("A part of PodMouse is missing. Build it again.", reopen: false); return }
        let process = Process(), motion = Pipe()
        process.executableURL = tool
        process.arguments = [ClosedCaseAirPods.targetURL.path, "--pointer-session", recording.path]
        process.standardOutput = motion
        process.standardError = log ?? FileHandle.nullDevice
        process.terminationHandler = { [weak self] done in DispatchQueue.main.async {
            guard let self, self.helper === done else { return }
            self.helper = nil
            let code: Int32? = done.terminationReason == .exit ? done.terminationStatus : nil
            // macOS sometimes holds the channel for a moment. Nothing was changed yet, so simply try again.
            if code == 25, self.state != .stopping, self.retries < 3 {
                self.retries += 1; let token = self.attempt
                DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) { if self.attempt == token, self.state == .connecting { self.launch() } }
                return
            }
            let stopping = self.state == .stopping
            self.finish(stopping ? nil : self.failure ?? ClosedCaseAirPods.helperFailure(code, stopping: false),
                        reopen: !stopping && self.streamed && ClosedCaseAirPods.lostContact(code))
        } }
        do {
            try process.run()
            helper = process; startedAt = now
            try? motion.fileHandleForWriting.close()
            read(motion.fileHandleForReading)
        } catch { finish("PodMouse couldn’t start its motion helper: \(error.localizedDescription)", reopen: false) }
    }

    private func read(_ handle: FileHandle) {
        let descriptor = handle.fileDescriptor
        _ = fcntl(descriptor, F_SETFL, fcntl(descriptor, F_GETFL) | O_NONBLOCK)
        let source = DispatchSource.makeReadSource(fileDescriptor: descriptor, queue: queue)
        var pending = Data(), buffer = [UInt8](repeating: 0, count: 32768)
        source.setEventHandler { [weak self] in
            let n = Darwin.read(descriptor, &buffer, buffer.count)
            guard n > 0 else { if n == 0 { source.cancel() }; return }
            pending.append(contentsOf: buffer[0..<n])
            var rows: [[Double]] = []
            while let end = pending.firstIndex(of: 10) {
                let values = String(decoding: pending[pending.startIndex..<end], as: UTF8.self).split(separator: ",").compactMap { Double($0) }
                pending.removeSubrange(pending.startIndex...end)
                if values.count == 7, values.allSatisfy(\.isFinite) { rows.append(values) }
            }
            if pending.count > 65536 { pending.removeAll() }
            if !rows.isEmpty { self?.onRows?(rows) }
        }
        source.setCancelHandler { try? handle.close() }
        source.resume(); reader = source
    }

    private func schedule() {
        timer?.invalidate()
        let t = Timer(timeInterval: 0.1, repeats: true) { [weak self] _ in self?.tick() }
        RunLoop.main.add(t, forMode: .common); timer = t
    }

    private func tick() {
        if state == .stopping {
            // The helper stops the sensors and lets go of the case itself. It gets a nudge only if it's slow.
            if now - stoppedAt > 3, let helper, helper.isRunning { helper.terminate(); stoppedAt = .infinity }
            return
        }
        guard state != .off else { return }
        renewLease()
        if restore != nil, now - startedAt > 30 { failure = ClosedCaseAirPods.restoreFailure(3); stop(); return }
        guard let recording, let data = try? Data(contentsOf: recording.appendingPathComponent("status.json")),
              let status = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
              let snapshot = status["case_snapshot"] as? [String: Any] else { return }
        if let levels = Battery(rows: status["battery"]) {
            onBattery?(levels)
            if let first = (status["battery"] as? [[Int]])?.first?.first { firstBud = first == 2 ? "R" : first == 4 ? "L" : firstBud }
        }
        silence?.refresh()
        let reports = Self.reports(status["earbud_state_events"])
        if !closed {
            ready = status["open_baseline_verified"] as? Bool == true && snapshot["root_identity_verified"] as? Bool == true
            if ready, state == .connecting { state = .closeLid }
            if ready, Self.lidClosed(reports) { lidIsClosed() }
        } else {
            if state != .streaming, snapshot["case_identity_verified"] as? Bool == true || now - closedAt > 2 { state = .streaming; streamed = true }
            // 0 in an ear, 1 out of the case, 2 in the case, 3 in the closed case.
            if let latest = reports.last, latest.primary < 2 {
                if budsOutSince == nil { budsOutSince = now }
                if now - budsOutSince! > 0.8 { onBudsOut?() }
            } else { budsOutSince = nil }
        }
    }

    /// The lid is normally noticed by itself. This is the button for when it isn't.
    func lidIsClosed() {
        guard ready, !closed, let recording else { return }
        try? Data("closed_confirmed\n".utf8).write(to: recording.appendingPathComponent("phase.txt"), options: .atomic)
        closed = true; closedAt = now
    }

    private static func reports(_ value: Any?) -> [(t: Double, primary: Int, secondary: Int)] {
        (value as? [[String: Any]] ?? []).compactMap {
            guard let t = $0["received_uptime"] as? Double, let p = $0["primary_code"] as? Int, let s = $0["secondary_code"] as? Int else { return nil }
            return (t, p, s)
        }
    }
    /// The case reports the lid as a quick pair of "both in" notices, or as code 3. This rule is AirPointer's.
    static func lidClosed(_ reports: [(t: Double, primary: Int, secondary: Int)]) -> Bool {
        var closed = false, i = 0
        while i < reports.count {
            let r = reports[i]
            if r.primary == 3 || r.secondary == 3 { closed = true }
            else if i + 1 < reports.count, r.primary == 2, r.secondary == 2, reports[i + 1].primary == 2, reports[i + 1].secondary == 2, reports[i + 1].t - r.t <= 0.5 {
                closed.toggle(); i += 2; continue
            }
            i += 1
        }
        return closed
    }

    /// The helper stops by itself if this heartbeat goes quiet, so a crash can't leave the sensors running.
    private func renewLease() {
        guard let session, now - lastLease >= 1 else { return }
        lastLease = now
        try? Data(String(format: "%.6f\n", now).utf8).write(to: session.appendingPathComponent("app-lease.txt"), options: .atomic)
    }

    func stop() {
        guard state != .off, state != .stopping else { return }
        watcher?.stop(); watcher = nil
        silence?.stop(); silence = nil
        if let recording, helper != nil { try? Data("stop\n".utf8).write(to: recording.appendingPathComponent("phase.txt"), options: .atomic) }
        restore?.terminate()
        if helper == nil, restore == nil { finish(failure, reopen: false); return }
        stoppedAt = now; state = .stopping
    }

    private func finish(_ message: String?, reopen: Bool) {
        attempt += 1
        watcher?.stop(); watcher = nil; silence?.stop(); silence = nil
        timer?.invalidate(); timer = nil
        reader?.cancel(); reader = nil
        try? log?.close(); log = nil; session = nil
        if let activity { ProcessInfo.processInfo.endActivity(activity) }; activity = nil
        AudioOutputGuard.shared.sessionEnded()
        state = .off
        onEnded?(message, reopen)
    }

    /// At quit: give the helper time to stop the sensors properly.
    func shutdown() {
        stop()
        let limit = Date().addingTimeInterval(7)
        while helper?.isRunning == true, limit.timeIntervalSinceNow > 0 { RunLoop.current.run(until: Date().addingTimeInterval(0.05)) }
        if helper?.isRunning == true { helper?.terminate() }
        AudioOutputGuard.shared.stop()
    }

    private func prune(_ root: URL) {
        let entries = (try? FileManager.default.contentsOfDirectory(at: root, includingPropertiesForKeys: [.creationDateKey], options: .skipsHiddenFiles)) ?? []
        func made(_ u: URL) -> Date { (try? u.resourceValues(forKeys: [.creationDateKey]).creationDate) ?? .distantPast }
        for old in entries.filter({ UUID(uuidString: $0.lastPathComponent) != nil }).sorted(by: { made($0) > made($1) }).dropFirst(9) {
            try? FileManager.default.removeItem(at: old)
        }
    }
    private var now: Double { ProcessInfo.processInfo.systemUptime }
}

/// Calibrations, kept on this Mac only. They are tied to the pair by a hash, not its address.
struct Calibrations: Codable {
    var frames: [String: CaseFrame] = [:]
    var offsets: [String: [Double]] = [:], offsetTimes: [String: Double] = [:]
    var budLateral: Vec?

    private static let url = CaseSource.folder.appendingPathComponent("calibrations.json")
    static func load() -> Calibrations {
        (try? Data(contentsOf: url)).flatMap { try? JSONDecoder().decode(Calibrations.self, from: $0) } ?? Calibrations()
    }
    func save() {
        guard let data = try? JSONEncoder().encode(self) else { return }
        try? FileManager.default.createDirectory(at: Self.url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try? data.write(to: Self.url, options: .atomic)
        try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: Self.url.path)
    }
    static func key(address: String?, bud: String) -> String {
        let hash = SHA256.hash(data: Data((address ?? "").utf8)).prefix(6).map { String(format: "%02x", $0) }.joined()
        return hash + "-" + bud
    }
    /// A sensor's resting offset holds for days, not for months.
    func offset(_ key: String) -> Vec? {
        guard let v = offsets[key], v.count == 3, let t = offsetTimes[key], Date().timeIntervalSince1970 - t < 7 * 86400 else { return nil }
        return Vec(v[0], v[1], v[2])
    }
}
