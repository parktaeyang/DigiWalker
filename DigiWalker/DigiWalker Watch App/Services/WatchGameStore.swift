import Combine
import DigiWalkerCore
import Foundation

@MainActor
final class WatchGameStore: ObservableObject {
    @Published private(set) var state: GameState?
    @Published private(set) var message: String?

    static let noReadableStepsMessage = "읽을 수 있는 오늘 걸음 기록이 없어요. 건강 권한을 확인해 주세요."

    /// The message as shown at render time: the quiet "no readable steps" footnote is hidden once the stall banner is
    /// showing (e.g. the app stayed open across the 24-hour boundary). Other messages always stay visible.
    static func visibleMessage(_ message: String?, readableAt: Date?, now: Date) -> String? {
        guard message == noReadableStepsMessage, StepStall.isStalled(readableAt: readableAt, now: now) else { return message }
        return nil
    }
    @Published private(set) var busy = false
    /// Hatches, evolutions and item finds waiting for the foreground alert, oldest first. Persisted until dismissed,
    /// so an event that could not be delivered as a notification survives the app being killed.
    @Published private(set) var alerts: [GrowthEvent] = []
    /// Nil until the permission state is known.
    @Published private(set) var notificationsEnabled: Bool?
    /// Ids of events whose notification is being handed to the system. They are not shown as alerts: if the
    /// notification succeeds they are gone, if it fails they become presentable.
    @Published private(set) var notifying: Set<String> = []
    /// Events the foreground alert may show: those decided for the foreground or whose notification failed.
    var presentableAlerts: [GrowthEvent] { alerts.filter { !notifying.contains($0.id) } }
    var pendingAlert: GrowthEvent? { presentableAlerts.first }
    /// Partner the user was asked about ("start a new egg?"), set by the button, the alert or the notification action.
    /// The confirmation dialog shows only while it is still the current finished partner.
    @Published private(set) var newEggConfirmation: UUID?
    var confirmingNewEgg: Bool {
        guard let id = newEggConfirmation, let monster = state?.monster else { return false }
        return monster.id == id && monster.canStartNewEgg
    }
    private let file: any StateStoring
    private let health: any HealthReading
    private let sync: any SnapshotPublishing
    private let announcer: any GrowthAnnouncing
    private let scheduler: any RefreshScheduling
    private let activity: any AppActivityProviding
    private let pending: any PendingEventStoring
    private let observer: any HealthObserving
    private let widget: any WidgetPublishing
    private let wakeFile: any BackgroundLogging
    private let now: () -> Date
    /// Background wake-ups for the diagnostic line: the newest 20, plus per-day counts and the last time.
    @Published private(set) var wakeData = BackgroundLogData()
    /// True once the log file was read successfully. Until then it is never overwritten (same as the pending file).
    private var wakeLogLoaded = false
    /// The in-memory log differs from the file (merged after a failed read, or a failed write); saved on the next chance.
    private var wakeLogDirty = false
    /// Requests inside refresh(), including ones that joined a queued settlement; internal so tests can tell when others are queued.
    private(set) var inFlight = 0
    /// True once the pending file was read successfully. Until then it is never overwritten.
    private var pendingLoaded = false
    /// The in-memory queue differs from the pending file (unsaved change or failed write); saved on the next chance.
    private var pendingDirty = false
    /// Dismissed while the pending file was unreadable, so merging the file later does not bring them back.
    private var dismissedWhileUnloaded: Set<String> = []
    private var observing = false
    /// Notification permission request, kept outside the settlement chain because it waits for the user.
    private(set) var permissionTask: Task<Void, Never>?
    /// Last queued settlement; the next one starts after it finishes.
    private var tail: Task<SettlementOutcome, Never>?
    /// Queued plain settlement that has not started yet; later plain requests join it and share its outcome.
    private var waitingPlain: Task<SettlementOutcome, Never>?

    init(
        health: any HealthReading = HealthService(),
        file: any StateStoring = StateFile<GameState>(url: URL.applicationSupportDirectory.appending(path: "game-state.json")),
        sync: any SnapshotPublishing = WatchSyncService(),
        announcer: any GrowthAnnouncing = GrowthNotifier(),
        scheduler: any RefreshScheduling = NoRefreshScheduler(),
        activity: any AppActivityProviding = WatchAppActivity(),
        pending: any PendingEventStoring = PendingEventFile(),
        observer: any HealthObserving = HealthObserver(),
        widget: any WidgetPublishing = WidgetPublisher(),
        wakeLog: any BackgroundLogging = BackgroundLogFile(),
        now: @escaping () -> Date = { .now }
    ) {
        self.health = health
        self.file = file
        self.sync = sync
        self.announcer = announcer
        self.scheduler = scheduler
        self.activity = activity
        self.pending = pending
        self.observer = observer
        self.widget = widget
        self.wakeFile = wakeLog
        self.now = now
    }

    /// Settlements run one at a time. A request made while another runs waits for it instead of being dropped.
    /// Plain requests made before a queued plain one starts share its result.
    /// `wake` names a background wake-up for the diagnostic log. Its arrival is recorded right away, before waiting
    /// in the chain, and the result is added afterwards; neither step is part of the serialized chain. A wake that
    /// arrives while the app is active is not a background run and is not recorded.
    func refresh(requestAccess: Bool = false, wake: WakeSource? = nil) async {
        let wakeId = wake.flatMap { beginWake($0) }
        let outcome = await runSettlement(requestAccess: requestAccess)
        if let wakeId { finishWake(wakeId, outcome: outcome) }
    }

    private func runSettlement(requestAccess: Bool) async -> SettlementOutcome {
        inFlight += 1
        busy = true
        defer {
            inFlight -= 1
            busy = inFlight > 0
        }
        if !requestAccess, let waiting = waitingPlain {
            return await waiting.value
        }
        let previous = tail
        let task = Task { [self] in
            _ = await previous?.value
            if !requestAccess { waitingPlain = nil }
            return await settle(requestAccess: requestAccess)
        }
        tail = task
        if !requestAccess { waitingPlain = task }
        return await task.value
    }

    private func settle(requestAccess: Bool) async -> SettlementOutcome {
        var outcome = SettlementOutcome.unchanged
        let loadingSaved = state == nil
        // One refresh request per settlement, made before the slow work so the chain survives a stopped process.
        var scheduled = false
        func ensureScheduled() {
            guard !scheduled, state?.enrolledAt != nil else { return }
            scheduled = true
            scheduler.scheduleNextRefresh()
        }
        syncPendingEvents()
        do {
            try loadStateIfNeeded()
            guard var saved = state else { return outcome }
            ensureScheduled()
            sync.publish(saved.snapshot)
            // The copy is refreshed after a commit; the first load only fills in a missing or stale one.
            if loadingSaved { publishWidget(saved) }
            if requestAccess {
                try await health.requestAccess()
                if saved.enrolledAt == nil {
                    saved.enroll(at: now())
                    try commit(saved)
                }
            }
            guard saved.enrolledAt != nil else {
                outcome = .notEnrolled
                return outcome
            }
            ensureScheduled()
            startObservingIfEnrolled()
            observer.retryBackgroundDelivery()
            let candidate = try await health.reconciled(saved, through: now())
            if candidate != saved {
                try commit(candidate)
                // Write-ahead: the event is recorded synchronously right after the commit, before anything can
                // suspend, so a stop during delivery cannot lose it. Only a committed settlement makes events.
                // Items found in this settlement come first, then the hatch or evolution (one event per item).
                // Crossing 85,000 comes last: a big batch may evolve and cross in one settlement.
                let events = GrowthEvent.items(between: saved, candidate)
                    + (GrowthEvent.between(saved, candidate).map { [$0] } ?? [])
                    + (GrowthEvent.newEggReady(between: saved, candidate).map { [$0] } ?? [])
                let foreground = activity.isActive
                // Hidden from the alert from the moment they are queued, so an activation while the
                // notification is in flight cannot show them twice.
                if !foreground { events.forEach { notifying.insert($0.id) } }
                enqueueAlerts(events)
                outcome = events.isEmpty ? .settled : .growth
                sync.publish(candidate.snapshot)
                publishWidget(candidate)
                for (index, event) in events.enumerated() {
                    await deliver(event, foreground: foreground, haptic: index == 0)
                }
            } else {
                // Nothing new to commit, but a step change held back earlier may be due for a reload; the
                // publisher compares with its own reload record and skips when there is nothing to do.
                publishWidget(saved)
            }
            // While the stall notice is shown on the home screen, the quieter footnote would only repeat it.
            let stalled = StepStall.isStalled(readableAt: candidate.stepsReadableAt, now: now())
            message = candidate.todaySteps == nil && !stalled ? Self.noReadableStepsMessage : nil
        } catch {
            outcome = .failed
            // A failed first load or migration save keeps the old file; the next refresh retries it.
            // Whether the partner is enrolled is unknown then, so keep the refresh chain alive anyway.
            if state == nil, !scheduled {
                scheduled = true
                scheduler.scheduleNextRefresh()
            }
            message = loadingSaved && state == nil
                ? "저장된 기록을 불러오거나 이전하지 못했어요. 앱을 다시 열면 다시 시도해요. (\(error.localizedDescription))"
                : error.localizedDescription
        }
        // Ask once the partner is connected, only while the user can see the prompt.
        if activity.isActive, state?.enrolledAt != nil, permissionTask == nil {
            permissionTask = Task { [self] in
                notificationsEnabled = await announcer.requestPermission()
                permissionTask = nil
            }
        }
        return outcome
    }

    /// First load: the saved file (migrated if needed) or a new game. A failure leaves `state` nil and the file alone.
    private func loadStateIfNeeded() throws {
        guard state == nil else { return }
        if let saved = try file.load() {
            var updated = saved
            updated.migrateLegacyStarter()
            // Random evolution results only become real once commit() saves them.
            updated.migrateToEvolutionCatalog()
            if updated == saved {
                state = saved
            } else {
                try commit(updated)
            }
        } else {
            try commit(GameState())
        }
    }

    /// Asks for the "start a new egg?" confirmation. Never starts one by itself.
    func requestNewEggConfirmation(for monsterId: UUID) {
        newEggConfirmation = monsterId
    }

    func requestNewEggConfirmation() {
        newEggConfirmation = state?.monster.id
    }

    func cancelNewEggConfirmation() {
        newEggConfirmation = nil
    }

    /// Replaces the finished partner `target` with a new egg. Runs in the settlement chain, so it never overlaps a
    /// settlement and a request made during one runs after it. Applies only if `target` is still the current
    /// partner and can start a new egg (so a repeated or late request changes nothing); returns whether it did.
    /// The change counts only after the file was saved; a failed save leaves state, file and queue as they were.
    @discardableResult
    func startNewEgg(target: UUID) async -> Bool {
        inFlight += 1
        busy = true
        defer {
            inFlight -= 1
            busy = inFlight > 0
        }
        let previous = tail
        let task = Task { [self] in
            _ = await previous?.value
            return performNewEgg(target: target)
        }
        tail = task
        return await task.value == .growth
    }

    private var newEggFailureMessage: String?

    private func setNewEggFailure(_ text: String) {
        newEggFailureMessage = text
        message = text
    }

    private func performNewEgg(target: UUID) -> SettlementOutcome {
        syncPendingEvents()
        let loadingSaved = state == nil
        do {
            try loadStateIfNeeded()
        } catch {
            // Same as a failed first settlement: the refresh chain stays alive while enrollment is unknown.
            if state == nil { scheduler.scheduleNextRefresh() }
            setNewEggFailure("저장된 기록을 불러오지 못해 새 알을 시작하지 못했어요. (\(error.localizedDescription))")
            return .failed
        }
        guard let saved = state else { return .unchanged }
        if saved.enrolledAt != nil { scheduler.scheduleNextRefresh() }
        // The first load only fills in a missing or stale widget copy; a commit below refreshes it anyway.
        if loadingSaved { publishWidget(saved) }
        var candidate = saved
        guard candidate.startNewEgg(target: target, at: now()) else {
            // Already done or no longer possible: nothing changes, but the iPhone may be waiting for an answer.
            if newEggConfirmation == target { newEggConfirmation = nil }
            sync.republish(saved.snapshot)
            return .unchanged
        }
        do {
            try commit(candidate)
        } catch {
            setNewEggFailure("새 알을 시작하지 못했어요. 기록은 그대로예요. (\(error.localizedDescription))")
            return .failed
        }
        // Only a leftover new-egg failure is cleared; a health notice stays.
        if let failure = newEggFailureMessage, message == failure { message = nil }
        newEggFailureMessage = nil
        newEggConfirmation = nil
        // Only the offer for the finished partner is void now; hatches, evolutions and finds stay as records.
        let offer = GrowthEvent.newEggOfferId(for: target)
        notifying.remove(offer)
        removeAlert(id: offer)
        announcer.withdraw(identifiers: [GrowthNotifier.newEggIdentifier(monsterId: target)])
        sync.publish(candidate.snapshot)
        publishWidget(candidate)
        return .growth
    }

    /// Starts the HealthKit observer once the partner is enrolled (enrollment follows the access request).
    /// Called at launch too, because a background delivery relaunch expects the observer to be registered.
    func startObservingIfEnrolled() {
        guard !observing else { return }
        let enrolled = state?.enrolledAt != nil || ((try? file.load()) ?? nil)?.enrolledAt != nil
        guard enrolled else { return }
        observing = true
        observer.start { [weak self] error, complete in
            Task { @MainActor in
                guard let self else { complete(); return }
                self.handleObserverUpdate(error: error, complete: complete)
            }
        }
    }

    /// Settles for an observer wake-up and calls `complete` exactly once on every path. Whether the app was
    /// active is decided here, on arrival, before any waiting: a callback while the app is open is not logged.
    func handleObserverUpdate(error: Error?, complete: @escaping () -> Void) {
        let wakeId = beginWake(.healthKit)
        if let error {
            NSLog("DigiWalker: health observer failed (%@)", error.localizedDescription)
            if let wakeId { finishWake(wakeId, outcome: .failed) }
            complete()
            return
        }
        BackgroundRun.run(work: { [self] in
            let outcome = await runSettlement(requestAccess: false)
            if let wakeId { finishWake(wakeId, outcome: outcome) }
        }, complete: complete)
    }

    /// Display copy for the complication. Never throws, so it cannot affect settlement or notifications.
    private func publishWidget(_ state: GameState) {
        widget.publish(WidgetSnapshot(state: state, now: now()), foreground: activity.isActive)
    }

    /// Reads the log file once. If it cannot be read, nothing is written over it and the next call retries;
    /// runs recorded meanwhile stay in memory and are merged in when the file is read.
    private func loadWakeLogOnce() {
        guard !wakeLogLoaded else { return }
        do {
            let stored = try wakeFile.load()
            let merged = stored.merging(unsaved: wakeData)
            if merged != stored { wakeLogDirty = true }
            wakeData = merged
            wakeLogLoaded = true
        } catch {
            NSLog("DigiWalker: background log unreadable (%@)", error.localizedDescription)
        }
    }

    private func saveWakeLog() {
        guard wakeLogLoaded else { return }
        do {
            try wakeFile.save(wakeData)
            wakeLogDirty = false
        } catch {
            wakeLogDirty = true
            NSLog("DigiWalker: background log not saved (%@)", error.localizedDescription)
        }
    }

    /// Records that a background wake-up arrived. Returns nil (nothing recorded) if the app is active.
    private func beginWake(_ source: WakeSource) -> UUID? {
        guard !activity.isActive else { return nil }
        loadWakeLogOnce()
        let entry = BackgroundLogEntry(at: now(), source: source)
        wakeData = wakeData.arriving(entry)
        saveWakeLog()
        return entry.id
    }

    private func finishWake(_ id: UUID, outcome: SettlementOutcome) {
        loadWakeLogOnce()
        wakeData = wakeData.finishing(id: id, outcome: outcome)
        saveWakeLog()
    }

    /// Shows the saved log on the home screen; retried on each call until the file could be read.
    func loadWakeLog() {
        loadWakeLogOnce()
        if wakeLogDirty { saveWakeLog() }
    }

    /// Removes the event the alert showed. Matching by id keeps a queue change from deleting another event.
    func dismissAlert(id: String) {
        removeAlert(id: id)
    }

    private func removeAlert(id: String) {
        if !pendingLoaded { dismissedWhileUnloaded.insert(id) }
        guard alerts.contains(where: { $0.id == id }) else { return }
        alerts.removeAll { $0.id == id }
        persistAlerts()
    }

    /// Reads the pending file once, then writes the queue if it holds changes the file lacks.
    private func syncPendingEvents() {
        loadPendingEventsOnce()
        if pendingLoaded, pendingDirty { writePendingEvents() }
    }

    private func loadPendingEventsOnce() {
        guard !pendingLoaded else { return }
        do {
            let stored = try pending.load().filter { !dismissedWhileUnloaded.contains($0.id) }
            pendingLoaded = true
            let merged = stored + alerts.filter { event in !stored.contains(event) }
            // Anything the file lacked (or that was dismissed meanwhile) still has to be written.
            if merged != stored || !dismissedWhileUnloaded.isEmpty { pendingDirty = true }
            dismissedWhileUnloaded = []
            alerts = merged
        } catch {
            // Stay unloaded: nothing is written over the unreadable file, and the next call retries.
            NSLog("DigiWalker: pending growth events unreadable (%@)", error.localizedDescription)
        }
    }

    /// One settlement's events are queued in order and written together, so a stop in between cannot keep the
    /// first item event but lose the evolution after it.
    private func enqueueAlerts(_ events: [GrowthEvent]) {
        var added = false
        for event in events where !alerts.contains(event) {
            alerts.append(event)
            added = true
        }
        if added { persistAlerts() }
    }

    private func persistAlerts() {
        pendingDirty = true
        syncPendingEvents()
    }

    private func writePendingEvents() {
        do {
            try pending.save(alerts)
            pendingDirty = false
        } catch {
            // Stays dirty: the next settlement writes the queue again.
            NSLog("DigiWalker: pending growth events not saved (%@)", error.localizedDescription)
        }
    }

    /// The event is already queued (write-ahead). In the foreground it stays as an alert; in the background
    /// it is dropped once the system accepted the notification, and kept for the next activation otherwise.
    /// In the foreground only the first event of a settlement vibrates; the rest wait as alerts.
    private func deliver(_ event: GrowthEvent, foreground: Bool, haptic: Bool) async {
        if foreground {
            if haptic { announcer.playHaptic(for: event) }
            return
        }
        do {
            try await announcer.notify(event)
            removeAlert(id: event.id)
        } catch {
            NSLog("DigiWalker: growth notification failed (%@)", error.localizedDescription)
        }
        notifying.remove(event.id) // a failed one is now presentable
    }

    private func commit(_ candidate: GameState) throws {
        try file.save(candidate)
        state = candidate
    }
}
