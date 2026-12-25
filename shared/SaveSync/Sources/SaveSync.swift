#if os(iOS)
import Network
import UIKit

/// Syncs one game's saves, and shows the status and the questions.
///
/// The game's view controller creates it with `make`, and starts the game in
/// the completion of `prepare`. `make` returns nil in a build without the
/// feature. The game then starts as if this code did not exist.
@MainActor
final class SaveSync {
    enum Availability { case available, signedOut, notInBuild }

    /// How the sync controls the game.
    struct Game {
        /// Stops the game, and calls back when it no longer uses its files.
        var stop: (@escaping () -> Void) -> Void
        var start: () -> Void
        /// Tells whether the game shows its title screen.
        var isAtTitle: (@escaping (Bool) -> Void) -> Void
        /// Gives the keyboard and the controller back after a question.
        var resumeInput: () -> Void
        var log: (String) -> Void
    }

    private let engine: SyncEngine
    private let store: LiveStore
    private let game: Game
    private weak var host: UIViewController?
    /// Runs the engine and all store access in order.
    private let queue = DispatchQueue(label: "savesync", qos: .userInitiated)

    private var availability = Availability.available
    private var report: SyncEngine.Report?
    private var failed = false
    private var online = true
    private var lastSynced: Date?
    private var uploaded = true
    private var busy = false
    private var needsCheck = false
    private var isRunning = false
    private var isAsking = false
    private var isReplacing = false
    private var skipsWaiting = false
    /// The offer that the player declined. It does not appear again by itself.
    private var declined: SyncEngine.Outcome?
    private var signature: String?
    private var pillEnd = Date.distantPast
    private var loop: Task<Void, Never>?
    private let network = NWPathMonitor()

    private let cover = UIView()
    private let coverLabel = UILabel()
    private let coverButton = UIButton(configuration: .gray())
    private var onCoverButton: (() -> Void)?
    private let pill = UIButton(configuration: .gray())

    private var rules: SaveRules { engine.folder.rules }

    // MARK: - Setup

    static func make(rules: SaveRules, host: UIViewController, game: Game) -> SaveSync? {
        guard Bundle.main.object(forInfoDictionaryKey: "SaveSyncEnabled") as? String == "YES" else { return nil }
        var store: LiveStore = ICloudStore()
        #if targetEnvironment(simulator)
        if let path = ProcessInfo.processInfo.environment["SAVESYNC_FOLDER"] {
            store = FolderStore(folder: URL(fileURLWithPath: path))
        }
        #endif
        do {
            let support = try FileManager.default.url(for: .applicationSupportDirectory, in: .userDomainMask,
                                                      appropriateFor: nil, create: true)
            let documents = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
            let engine = try SyncEngine(folder: SaveFolder(root: documents, rules: rules),
                                        support: support.appendingPathComponent("SaveSync"), store: store,
                                        deviceName: UIDevice.current.name,
                                        vendor: UIDevice.current.identifierForVendor?.uuidString)
            return SaveSync(engine: engine, store: store, host: host, game: game)
        } catch {
            game.log("sync: cannot start: \(error)")
            return nil
        }
    }

    private init(engine: SyncEngine, store: LiveStore, host: UIViewController, game: Game) {
        self.engine = engine
        self.store = store
        self.host = host
        self.game = game
        store.onChange = { [weak self] in MainActor.assumeIsolated { self?.needsCheck = true } }
        network.pathUpdateHandler = { [weak self] path in
            let online = path.status == .satisfied
            DispatchQueue.main.async { self?.online = online }
        }
        network.start(queue: .global(qos: .utility))
        for (name, action) in [
            (UIApplication.didEnterBackgroundNotification, { $0.finishInBackground() }),
            (UIApplication.didBecomeActiveNotification, { $0.needsCheck = true }),
        ] as [(Notification.Name, @MainActor (SaveSync) -> Void)] {
            NotificationCenter.default.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { if let self { action(self) } }
            }
        }
    }

    private func run<T>(_ work: @escaping () throws -> T) async throws -> T {
        try await withCheckedThrowingContinuation { done in
            queue.async { done.resume(with: Result { try work() }) }
        }
    }

    // MARK: - Launch

    /// Applies newer saves, and then starts the game. It waits 12 seconds at
    /// most, unless it replaces files or the player must answer a question.
    func prepare() {
        // Hides the game's view until the saves are ready.
        showCover("Checking the saves", button: "Play without waiting")
        var isLocalReady = false
        Task {
            await finishPendingReplacement()
            showCover("Checking iCloud for newer saves", button: "Play without waiting")
            onCoverButton = { self.skipsWaiting = true }
            isLocalReady = true
            availability = await open()
            if availability == .available { await waitForNewestSet() }
            launch()
            loop = Task { await watch() }
        }
        // Calls to iCloud can block, so this limit is outside the task above.
        Task {
            let end = Date() + 12
            while !isRunning {
                try? await Task.sleep(for: .milliseconds(200))
                if skipsWaiting || Date() > end, isLocalReady, !isReplacing, !isAsking { launch() }
            }
        }
    }

    /// Returns only when the save folder holds one complete set. The game must
    /// not start on a mix of two sets.
    private func finishPendingReplacement() async {
        while true {
            do {
                try await run { [engine] in try engine.finishReplacement() }
            } catch {
                failed = true
                game.log("sync: cannot finish the last replacement: \(error)")
            }
            guard engine.isReplacementPending else { return }
            showCover("The saves are only partly copied, so the game cannot start yet.\nMake sure that this device has free storage.",
                      button: "Try again")
            await withCheckedContinuation { done in onCoverButton = { done.resume() } }
        }
    }

    private func launch() {
        guard !isRunning else { return }
        isRunning = true
        game.start()
        cover.removeFromSuperview()
        onCoverButton = nil
        showPill()
    }

    private func open() async -> Availability {
        (try? await run { [store] in store.open() }) ?? .signedOut
    }

    private func waitForNewestSet() async {
        let begin = Date()
        while !isRunning {
            let waited = Date().timeIntervalSince(begin)
            await sync()
            if let report, store.isReady, report.waiting == 0 {
                // iCloud can need time to tell a new device about its files.
                let knowsSaves = report.outcome != .current || rules.hasProgress(report.local.files)
                if knowsSaves || waited > 10 { break }
            } else if waited > 6 {
                break
            }
            try? await Task.sleep(for: .milliseconds(300))
        }
        // After a late answer, the title screen offers the newer saves.
        guard !isRunning, let report else { return }
        switch report.outcome {
        case .current: break
        case .incoming(let set): await use(set, from: report)
        case .choice(let sets): await ask(sets, from: report)
        }
    }

    // MARK: - While the game runs

    /// Uploads a save two seconds after its last write, and offers newer saves.
    private func watch() async {
        signature = nil
        var last = engine.folder.signature()
        while !Task.isCancelled {
            try? await Task.sleep(for: .seconds(2))
            guard availability == .available else {
                // The player can turn iCloud on in Settings and come back.
                if needsCheck {
                    needsCheck = false
                    availability = await open()
                }
                await updatePill()
                continue
            }
            let now = engine.folder.signature()
            let settled = now == last
            last = now
            if settled, needsCheck || now != signature {
                needsCheck = false
                signature = now
                await sync()
            }
            await offer()
            await updatePill()
        }
    }

    /// Records local changes, uploads them, and looks for newer saves.
    private func sync() async {
        while busy { try? await Task.sleep(for: .milliseconds(50)) }
        busy = true
        defer { busy = false }
        do {
            // The games write on the main thread, so this copy is never torn.
            let snapshot = try engine.folder.read()
            let playing = isRunning
            let old = report
            let new = try await run { [engine] in try engine.check(snapshot, playing: playing) }
            report = new
            failed = false
            if new.outcome == .current, new.waiting == 0 { lastSynced = Date() }
            if old?.outcome != new.outcome || old?.local.version != new.local.version {
                game.log("sync: \(label(new.outcome)), \(new.waiting) waiting")
                pillEnd = Date() + 5
            }
        } catch {
            failed = true
            game.log("sync: check failed: \(error)")
        }
    }

    private func label(_ outcome: SyncEngine.Outcome) -> String {
        switch outcome {
        case .current: "current"
        case .incoming: "newer saves"
        case .choice: "both changed"
        }
    }

    /// iOS suspends the app soon after it leaves the screen, so finish first.
    private func finishInBackground() {
        guard isRunning, availability == .available else { return }
        var task = UIBackgroundTaskIdentifier.invalid
        let end: @MainActor @Sendable () -> Void = {
            UIApplication.shared.endBackgroundTask(task)
            task = .invalid
        }
        task = UIApplication.shared.beginBackgroundTask(withName: "Upload saves", expirationHandler: end)
        Task {
            var last = engine.folder.signature()
            for _ in 0..<10 {
                try? await Task.sleep(for: .milliseconds(400))
                let now = engine.folder.signature()
                if now == last { break }
                last = now
            }
            await sync()
            for _ in 0..<40 where task != .invalid {
                if await isUploaded() { break }
                try? await Task.sleep(for: .milliseconds(500))
            }
            if task != .invalid { end() }
        }
    }

    private func isUploaded() async -> Bool {
        guard let local = report?.local, !local.version.isEmpty else { return true }
        return (try? await run { [store] in store.isUploaded(device: local.device) }) == true
    }

    private func isAtTitle() async -> Bool {
        await withCheckedContinuation { done in game.isAtTitle { done.resume(returning: $0) } }
    }

    /// Asks only on the title screen, where a restart loses nothing.
    private func offer() async {
        guard let report, report.outcome != .current, report.outcome != declined, !isAsking,
              UIApplication.shared.applicationState == .active, await isAtTitle() else { return }
        await answer(report)
    }

    private func answer(_ report: SyncEngine.Report) async {
        switch report.outcome {
        case .current: break
        case .choice(let sets): await ask(sets, from: report)
        case .incoming(let set):
            let answer = await alert("Newer saves", """
                \(line(set))
                The game returns to its title screen. The saves on this device stay as a backup.
                """, ["Load the newer saves"], cancel: "Not now")
            if answer == nil { declined = report.outcome } else { await use(set, from: report) }
        }
    }

    // MARK: - Replace

    private func ask(_ sets: [SaveSet], from report: SyncEngine.Report) async {
        let names = sets.map { name($0, in: report) }
        // The whole message must fit on a phone in landscape.
        let details = zip(names, sets).map { "\($0): \(describe($1))" }.joined(separator: "\n")
        let answer = await alert("Which saves do you want to keep?", """
            \(details)
            The others stay as a backup.
            """, names.map { "Keep: \($0)" }, cancel: "Decide later")
        if let answer { await use(sets[answer], from: report) } else { declined = report.outcome }
    }

    private func use(_ set: SaveSet, from report: SyncEngine.Report) async {
        let isLocal = rules.fingerprint(set.files) == rules.fingerprint(report.local.files)
        await replace(stopsGame: !isLocal) { try $0.use(set, from: report) }
    }

    /// Stops the game before its files change.
    private func replace(stopsGame: Bool, _ work: @escaping (SyncEngine) throws -> Void) async {
        while busy { try? await Task.sleep(for: .milliseconds(50)) }
        (busy, isReplacing) = (true, true)
        let stops = stopsGame && isRunning
        if stops { await withCheckedContinuation { done in game.stop { done.resume() } } }
        do {
            try await run { [engine] in try work(engine) }
            declined = nil
            game.log("sync: replaced the saves")
        } catch {
            // The next check compares the sets again.
            game.log("sync: nothing was replaced: \(error)")
            if error as? SyncEngine.Failure != .localSavesChanged { failed = true }
        }
        if engine.isReplacementPending {
            await finishPendingReplacement()
            if isRunning { cover.removeFromSuperview() }
        }
        if stops { game.start() }
        (busy, isReplacing) = (false, false)
        await sync()
    }

    // MARK: - Text

    private func name(_ set: SaveSet, in report: SyncEngine.Report) -> String {
        if set.device == report.local.device { return "This \(UIDevice.current.model)" }
        return set.deviceName == UIDevice.current.name ? "Other \(set.deviceName)" : set.deviceName
    }

    private func describe(_ set: SaveSet) -> String {
        guard !rules.isEmpty(set.files) else { return "No saves. The game deleted them." }
        let time = set.savedAt.formatted(.dateTime.month().day().hour().minute())
        return [time, rules.hasProgress(set.files) ? rules.describe(set.files) : "A new game"]
            .filter { !$0.isEmpty }.joined(separator: ", ")
    }

    private func line(_ set: SaveSet) -> String { "\(set.deviceName): \(describe(set))" }

    private var status: String {
        switch availability {
        case .signedOut: return "iCloud is off on this device"
        case .notInBuild: return "iCloud is not available in this build"
        case .available: break
        }
        if failed { return "Saves did not sync" }
        guard let report else { return "Waiting for iCloud" }
        switch report.outcome {
        case .incoming(let set): return "Newer saves on \(set.deviceName)"
        case .choice: return "Choose which saves to keep"
        case .current: break
        }
        if !online { return "Offline. Saves sync later" }
        if report.waiting > 0 || !uploaded { return "Waiting for iCloud" }
        guard let lastSynced, !report.local.version.isEmpty else { return "iCloud is ready" }
        return "Synced \(lastSynced.formatted(date: .omitted, time: .shortened))"
    }

    // MARK: - Views

    private func showCover(_ text: String, button: String) {
        guard let view = host?.view else { return }
        coverLabel.text = text
        coverButton.configuration?.title = button
        cover.frame = view.bounds
        view.addSubview(cover)
        guard cover.subviews.isEmpty else { return }
        cover.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        cover.backgroundColor = .black
        coverLabel.textColor = .white
        coverLabel.textAlignment = .center
        coverLabel.numberOfLines = 0
        coverButton.tintColor = .white
        coverButton.addAction(UIAction { [weak self] _ in
            // One tap gives one answer.
            let action = self?.onCoverButton
            self?.onCoverButton = nil
            action?()
        }, for: .primaryActionTriggered)
        let stack = UIStackView(arrangedSubviews: [coverLabel, coverButton])
        stack.axis = .vertical
        stack.spacing = 20
        stack.alignment = .center
        stack.translatesAutoresizingMaskIntoConstraints = false
        cover.addSubview(stack)
        NSLayoutConstraint.activate([
            stack.centerXAnchor.constraint(equalTo: cover.centerXAnchor),
            stack.centerYAnchor.constraint(equalTo: cover.centerYAnchor),
            stack.widthAnchor.constraint(lessThanOrEqualTo: cover.widthAnchor, multiplier: 0.8),
        ])
    }

    private func showPill() {
        guard let view = host?.view else { return }
        pill.configuration?.cornerStyle = .capsule
        pill.configuration?.buttonSize = .mini
        pill.configuration?.baseForegroundColor = .white
        pill.configuration?.baseBackgroundColor = .black.withAlphaComponent(0.6)
        pill.addAction(UIAction { [weak self] _ in Task { await self?.showPanel() } }, for: .primaryActionTriggered)
        pill.accessibilityIdentifier = "savesync"
        pill.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(pill)
        NSLayoutConstraint.activate([
            pill.centerXAnchor.constraint(equalTo: view.centerXAnchor),
            pill.topAnchor.constraint(equalTo: view.safeAreaLayoutGuide.topAnchor, constant: 4),
        ])
        pillEnd = Date() + 5
        Task { await updatePill() }
    }

    /// The status stays on the title screen. During play, it hides soon.
    private func updatePill() async {
        uploaded = await isUploaded()
        let atTitle = await isAtTitle()
        pill.configuration?.title = status
        pill.isHidden = Date() > pillEnd && !atTitle
    }

    private func showPanel() async {
        guard !isAsking else { return }
        let atTitle = await isAtTitle()
        var actions = ["Check now", "Restore a backup"]
        if report.map({ $0.outcome != .current }) == true { actions.insert("Compare the saves", at: 0) }
        if availability != .available { actions = [] }
        let hint = atTitle ? "" : "\n\nIf you load other saves now, you lose your progress since the last save in the game."
        guard let answer = await alert("Save sync", status + hint, actions, cancel: "Close") else { return }
        switch actions[answer] {
        case "Check now": needsCheck = true
        case "Restore a backup": await showBackups()
        default: if let report { await self.answer(report) }
        }
    }

    private func showBackups() async {
        let sets = (try? await run { [engine] in engine.backups.all() }) ?? []
        guard !sets.isEmpty else {
            _ = await alert("No backups", "A backup appears here when a sync replaces saves.", [], cancel: "Close")
            return
        }
        let shown = Array(sets.prefix(5))
        let titles = shown.enumerated().map { "\($0 + 1). \($1.deviceName), \($1.savedAt.formatted(date: .abbreviated, time: .shortened))" }
        let details = shown.enumerated().map { "\($0 + 1). \(rules.describe($1.files))" }.joined(separator: "\n")
        guard let index = await alert("Restore a backup", "The game returns to its title screen. The current saves become a backup, and the restored saves sync to your other devices.\n\n\(details)",
                                      titles, cancel: "Close") else { return }
        await replace(stopsGame: true) { try $0.restore(shown[index]) }
    }

    /// Returns the index of the selected action, or nil for `cancel`.
    private func alert(_ title: String, _ message: String, _ actions: [String], cancel: String) async -> Int? {
        guard let host else { return nil }
        isAsking = true
        defer { isAsking = false }
        // The last alert can still be closing. UIKit ignores a second one then,
        // and the missing answer would count as "Not now".
        while host.presentedViewController != nil { try? await Task.sleep(for: .milliseconds(100)) }
        let answer: Int? = await withCheckedContinuation { done in
            let alert = UIAlertController(title: title, message: message, preferredStyle: .alert)
            for (index, name) in actions.enumerated() {
                alert.addAction(UIAlertAction(title: name, style: .default) { _ in done.resume(returning: index) })
            }
            alert.addAction(UIAlertAction(title: cancel, style: .cancel) { _ in done.resume(returning: nil) })
            host.present(alert, animated: true)
        }
        if isRunning { game.resumeInput() }
        return answer
    }
}
#endif
