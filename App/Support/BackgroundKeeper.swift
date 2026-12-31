import AVFoundation
import BackgroundTasks
import Observation
import UIKit

/// Lets work that is under way go on after the person leaves the app or turns the screen off. Three ways, the
/// best one that works here, decided while running:
///
/// 1. A continued-processing task: the system's own way, with its progress panel and a cancel button. One for all
///    work together. Under LiveContainer it needs "Fix Background Task Identifiers" (this app's settings there);
///    without it the system never answers, so an answer is awaited for a few seconds only.
/// 2. Silent sound that mixes with everything, only while the app is away and work runs. Needs the `audio`
///    background mode of whichever app is installed (LiveContainer, there).
/// 3. The half minute iPadOS gives everyone (`beginBackgroundTask`), held by whoever has work. Work must be able
///    to stop and go on later in any case: the system may end the app at any moment.
///
/// Nothing here knows or shows names: the system's panel is public, and work of the private library is only "work".
@MainActor @Observable final class BackgroundKeeper {
    static let shared = BackgroundKeeper()
    enum Work: Hashable { case downloads, files }
    enum Route: Equatable { case none, task, sound }

    /// What the system's panel may say. Leave it out for anything private.
    struct Status {
        var title: String, detail: String, fraction: Double?
        /// Says only that there is work, and how far it is.
        static func neutral(_ fraction: Double?) -> Status { .init(title: "Working", detail: "Finishing what you started", fraction: fraction) }
    }
    private struct Holder { var status: @MainActor () -> Status?; var lost: @MainActor () -> Void }

    /// The way in use now.
    private(set) var route = Route.none
    /// Why the system's own way did not work, for Device Capabilities.
    private(set) var refusal: String?
    /// It has worked since the app was opened.
    private(set) var taskWorked = false
    private(set) var soundWorked = false
    var enabled = UserDefaults.standard.object(forKey: "keepWorkingInBackground") as? Bool ?? true {
        didSet { UserDefaults.standard.set(enabled, forKey: "keepWorkingInBackground"); if !enabled { release() } else if !holders.isEmpty { prepare() } }
    }

    @ObservationIgnored private var holders: [Work: Holder] = [:]
    @ObservationIgnored private var away = false
    @ObservationIgnored private var task: BGContinuedProcessingTask?
    @ObservationIgnored private var submission = BackgroundSubmission()
    @ObservationIgnored private var answer: Task<Void, Never>?
    @ObservationIgnored private var registered = false
    /// The system refused, or never called back: not tried again until the app is opened anew.
    @ObservationIgnored private var taskFails = false
    @ObservationIgnored private var asking: Task<Void, Never>?
    @ObservationIgnored private var watch: Task<Void, Never>?
    @ObservationIgnored private var silence: AVAudioPlayer?
    @ObservationIgnored private var interrupted = false
    @ObservationIgnored private var observers: [NSObjectProtocol] = []

    /// Whether the app goes on running although it is not on screen.
    var holds: Bool { route != .none }

    // MARK: Work

    /// Work began. `lost`: the app will be stopped soon; save what is needed to go on later.
    func begin(_ work: Work, status: @escaping @MainActor () -> Status?, lost: @escaping @MainActor () -> Void) {
        holders[work] = Holder(status: status, lost: lost)
        prepare()
        // The next job of a queue can begin while the app is away.
        if enabled, away, route == .none { startSound(); startWatch() }
    }
    func end(_ work: Work) {
        guard holders.removeValue(forKey: work) != nil, holders.isEmpty else { return }
        release()
    }
    /// The app left the screen: call it before anything that waits.
    func left() {
        away = true
        guard enabled, !holders.isEmpty else { return }
        if route == .none { startSound() }
        startWatch()
    }
    func returned() {
        away = false
        // A task goes on: it was begun in front, and the person may leave again.
        stopSound()
        if !holders.isEmpty { prepare() }
    }

    // MARK: 1. The system's task

    /// This app's identifier as its Info.plist lists it.
    static var identifier: String? {
        (Bundle.main.object(forInfoDictionaryKey: "BGTaskSchedulerPermittedIdentifiers") as? [String])?.first { $0.hasSuffix(".work") }
    }
    /// The app that is really installed: LiveContainer when it runs this one.
    static var host: Bundle {
        let name = NSSelectorFromString("lcMainBundle")
        guard UserDefaults.responds(to: name), let bundle = UserDefaults.perform(name)?.takeUnretainedValue() as? Bundle else { return .main }
        return bundle
    }
    static var soundAllowed: Bool { (host.object(forInfoDictionaryKey: "UIBackgroundModes") as? [String])?.contains("audio") == true }

    /// Asks for the task a few seconds into the work, so that short work never shows a panel. Only in front:
    /// the system refuses requests from the background.
    private func prepare() {
        guard enabled, !away, !taskFails, task == nil, !submission.pending, asking == nil, Self.identifier != nil else { return }
        asking = Task { [weak self] in
            do { try await Task.sleep(for: .seconds(4)) } catch { return }
            guard let self else { return }
            asking = nil
            submit()
        }
    }
    private func submit() {
        guard enabled, !away, !holders.isEmpty, task == nil, !submission.pending, let identifier = Self.identifier, UIApplication.shared.applicationState == .active else { return }
        if !registered {
            // Once in a run of the app: a second registration of one identifier ends it.
            registered = BGTaskScheduler.shared.register(forTaskWithIdentifier: identifier, using: .main) { given in
                MainActor.assumeIsolated { BackgroundKeeper.shared.started(given) }
            }
            guard registered else { refuse("The system did not accept the task’s identifier."); return }
        }
        let status = status()
        let request = BGContinuedProcessingTaskRequest(identifier: identifier, title: status.title, subtitle: status.detail)
        request.strategy = .fail
        do { try BGTaskScheduler.shared.submit(request) } catch { refuse(error.localizedDescription); return }
        let id = submission.begin()
        answer = Task { [weak self] in
            do { try await Task.sleep(for: .seconds(5)) } catch { return }
            guard let self, submission.take(id), task == nil else { return }
            answer = nil
            BGTaskScheduler.shared.cancel(taskRequestWithIdentifier: identifier)
            refuse("The system took the request but never started it.")
        }
    }
    private func refuse(_ reason: String) {
        taskFails = true; refusal = reason
        if away, route == .none, !holders.isEmpty { startSound() }
    }
    private func started(_ given: BGTask) {
        guard let given = given as? BGContinuedProcessingTask else { given.setTaskCompleted(success: false); return }
        guard task == nil else { given.setTaskCompleted(success: false); return }
        cancelSubmission(cancelSystem: false)
        guard enabled, !holders.isEmpty else { given.setTaskCompleted(success: true); return }
        task = given; taskWorked = true; taskFails = false; refusal = nil
        given.progress.totalUnitCount = Self.units
        let id = ObjectIdentifier(given)
        given.expirationHandler = { DispatchQueue.main.async { MainActor.assumeIsolated { BackgroundKeeper.shared.expired(id) } } }
        stopSound(); route = .task
        report()
        startWatch()
    }
    /// Cancelled in the system's panel, or out of time.
    private func expired(_ id: ObjectIdentifier) {
        guard let task, ObjectIdentifier(task) == id else { return }
        self.task = nil
        route = .none
        // Whoever has work saves its place; the grace the system gives is about five seconds.
        if away { for holder in holders.values { holder.lost() } }
        // On screen the work simply goes on: the system must not announce that it failed.
        task.setTaskCompleted(success: !away)
    }

    private func status() -> Status {
        let all = holders.values.map { $0.status() }
        // One part that must not be told of makes all of it neutral.
        if all.count == 1, let only = all[0] { return only }
        let known = all.compactMap { $0?.fraction }
        return .neutral(known.isEmpty ? nil : known.reduce(0, +) / Double(all.count))
    }
    private func report() {
        guard let task else { return }
        let status = status()
        task.updateTitle(status.title, subtitle: status.detail)
        // It never runs backwards: more work may join while some is done.
        // It always moves a little, also while a big file is measured or checked: the system takes work that
        // stands still for stuck, ends it and tells the person that it failed.
        let units = Double(Self.units), last = task.progress.completedUnitCount
        let known = status.fraction.flatMap { $0.isFinite ? Int64(min(0.99, max(0, $0)) * units) : nil } ?? 0
        task.progress.completedUnitCount = min(Int64(units * 0.995), max(last + 1, known))
    }
    private static let units: Int64 = 100_000

    // MARK: 2. Silence

    private func startSound() {
        guard enabled, away, task == nil, silence == nil, Self.soundAllowed, !ProcessInfo.processInfo.isLowPowerModeEnabled, !hot else { return }
        guard let player = try? AVAudioPlayer(data: Self.quiet, fileTypeHint: AVFileType.wav.rawValue) else { return }
        observe()
        player.numberOfLoops = -1
        silence = player
        Task {
            do { try await PlaybackAudioSession.shared.hold(true) } catch {
                if silence === player { stopSound() }
                return
            }
            // A foreground/lock transition can replace this player during the actor hop.
            // A callback belonging to its predecessor must never stop the new one.
            guard silence === player else { return }
            guard away, !holders.isEmpty else { stopSound(); return }
            guard player.play() else { stopSound(); return }
            route = .sound
        }
    }
    private func stopSound() {
        guard silence != nil else { return }
        silence?.stop(); silence = nil; interrupted = false
        for observer in observers { NotificationCenter.default.removeObserver(observer) }
        observers = []
        if route == .sound { route = .none }
        Task { [weak self] in
            guard self?.silence == nil else { return }
            try? await PlaybackAudioSession.shared.hold(false)
        }
    }
    /// A call or an alarm takes the sound away for a while, headphones come and go, the sound server restarts.
    private func observe() {
        guard observers.isEmpty else { return }
        let center = NotificationCenter.default
        observers = [
            center.addObserver(forName: AVAudioSession.interruptionNotification, object: nil, queue: .main) { [weak self] note in
                let began = (note.userInfo?[AVAudioSessionInterruptionTypeKey] as? UInt).flatMap(AVAudioSession.InterruptionType.init) == .began
                MainActor.assumeIsolated { self?.interrupted = began; if !began { self?.playAgain() } }
            },
            center.addObserver(forName: AVAudioSession.routeChangeNotification, object: nil, queue: .main) { [weak self] _ in MainActor.assumeIsolated { self?.playAgain() } },
            center.addObserver(forName: AVAudioSession.mediaServicesWereResetNotification, object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { self?.stopSound(); self?.startSound() }
            },
        ]
    }
    private func playAgain() {
        guard let player = silence, away, !interrupted, !player.isPlaying else { return }
        Task { try? await PlaybackAudioSession.shared.hold(true); if silence === player { player.play() } }
    }
    private var hot: Bool { ProcessInfo.processInfo.thermalState == .critical }

    /// One second of nothing: 8 kHz, one channel, 16 bits.
    private static let quiet: Data = {
        var data = Data("RIFF".utf8)
        func add(_ value: UInt32, _ bytes: Int) { for index in 0..<bytes { data.append(UInt8(truncatingIfNeeded: value >> (8 * UInt32(index)))) } }
        let samples: UInt32 = 16_000
        add(36 + samples, 4); data.append(Data("WAVEfmt ".utf8)); add(16, 4); add(1, 2); add(1, 2); add(8_000, 4); add(16_000, 4); add(2, 2); add(16, 2)
        data.append(Data("data".utf8)); add(samples, 4); data.append(Data(count: Int(samples)))
        return data
    }()

    // MARK: Looking after it

    /// Tells the panel how far things are, and notices when the app will be stopped after all. Runs only while
    /// one of the two ways is in use.
    private func startWatch() {
        guard watch == nil, enabled, task != nil || silence != nil else { return }
        watch = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(2))
                guard !Task.isCancelled, let self else { return }
                guard !holders.isEmpty, task != nil || silence != nil else { watch = nil; return }
                report()
                guard away, silence != nil else { continue }
                playAgain()
                // Unlimited while the sound keeps the app running; a short count otherwise.
                let left = UIApplication.shared.backgroundTimeRemaining
                if left > 1_000, !hot, !ProcessInfo.processInfo.isLowPowerModeEnabled { if silence?.isPlaying == true { soundWorked = true }; continue }
                // A call in between: the sound returns after it, or the time runs out.
                if !interrupted || left < 12 {
                    route = .none; stopSound(); watch = nil
                    for holder in holders.values { holder.lost() }
                    return
                }
            }
        }
    }
    private func cancelSubmission(cancelSystem: Bool) {
        let wasPending = submission.cancel()
        answer?.cancel(); answer = nil
        if cancelSystem, wasPending, let identifier = Self.identifier {
            BGTaskScheduler.shared.cancel(taskRequestWithIdentifier: identifier)
        }
    }
    private func release() {
        cancelSubmission(cancelSystem: true)
        asking?.cancel(); asking = nil
        watch?.cancel(); watch = nil
        stopSound()
        if let task { task.progress.completedUnitCount = task.progress.totalUnitCount; task.setTaskCompleted(success: true) }
        task = nil; route = .none
    }

    /// Which way is used here, in words.
    var summary: String {
        if !enabled { return "Off" }
        if route == .task || taskWorked { return "System task with a progress panel" }
        if route == .sound || soundWorked { return "Silent sound" }
        if !taskFails, Self.identifier != nil { return "Not needed yet" }
        return Self.soundAllowed ? "Silent sound" : "About half a minute"
    }
}

/// A late callback from a completed queue must not cancel a later queue or permanently
/// mark the scheduler unavailable. Only the current request can consume its timeout.
struct BackgroundSubmission {
    private var id: UUID?
    var pending: Bool { id != nil }
    mutating func begin() -> UUID { let next = UUID(); id = next; return next }
    mutating func take(_ expected: UUID) -> Bool {
        guard id == expected else { return false }
        id = nil; return true
    }
    mutating func cancel() -> Bool {
        guard id != nil else { return false }
        id = nil; return true
    }
}
