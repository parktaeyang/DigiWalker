import DigiWalkerCore
import Foundation
import Testing
import UserNotifications
import WatchConnectivity
@testable import DigiWalker_Watch_App

private let t0 = Date(timeIntervalSince1970: 1_800_000_000)

private struct TestFailure: Error {}

/// A fresh egg with a given partner id. Item drops depend on the id, so tests must not use a random one;
/// `GameState` has no public way to choose it, so the id is replaced through its stored form.
private func egg(id: UUID) -> GameState {
    do {
        let state = GameState(now: t0, timeZone: .gmt)
        var root = try JSONSerialization.jsonObject(with: JSONEncoder().encode(state)) as? [String: Any] ?? [:]
        var monster = root["monster"] as? [String: Any] ?? [:]
        monster["id"] = id.uuidString
        root["monster"] = monster
        return try JSONDecoder().decode(GameState.self, from: JSONSerialization.data(withJSONObject: root))
    } catch {
        fatalError("test egg could not be built: \(error)")
    }
}

private func candidateId(_ n: UInt16) -> UUID {
    UUID(uuid: (0xD2, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, UInt8(n >> 8), UInt8(n & 0xFF)))
}

/// Partners whose first six 5,000-step segments find nothing, so settling up to 30,000 steps adds no item event.
private let quietPartnerIds: [UUID] = {
    let ids = (1...5_000 as ClosedRange<UInt16>).map(candidateId).filter { id in
        (1...6).allSatisfy { ItemDrop.roll(monsterId: id, segment: $0, preferred: []) == nil }
    }
    precondition(ids.count >= 2, "no quiet partner ids found")
    return Array(ids.prefix(2))
}()

/// A fresh egg that never finds an item in its first six segments.
private func quietEgg(_ index: Int = 0) -> GameState { egg(id: quietPartnerIds[index]) }

/// Deterministic SplitMix64, so evolution results do not vary between runs.
private struct SeededGenerator: RandomNumberGenerator {
    private var state: UInt64
    init(seed: UInt64) { state = seed }
    mutating func next() -> UInt64 {
        state &+= 0x9E37_79B9_7F4A_7C15
        var z = state
        z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
        z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
        return z ^ (z >> 31)
    }
}

private final class FakeFile: StateStoring {
    var stored: GameState?
    var failSave = false
    var failLoad = false
    var saves = 0
    init(_ stored: GameState?) { self.stored = stored }
    func load() throws -> GameState? {
        if failLoad { throw TestFailure() }
        return stored
    }
    func save(_ value: GameState) throws {
        if failSave { throw TestFailure() }
        stored = value
        saves += 1
    }
}

/// Credits `steps` for the settlement day; a repeated reading adds nothing.
private final class FakeHealth: HealthReading {
    var steps = 600
    var running = 0
    var maxRunning = 0
    var calls = 0
    /// Returns the saved state untouched, as if the reading changed nothing.
    var passThrough = false
    /// While true, a read parks until `releaseReads()`.
    var holdReads = false
    private var readStarted = 0
    private var startWaiters: [CheckedContinuation<Void, Never>] = []
    private var parked: [CheckedContinuation<Void, Never>] = []

    func requestAccess() async throws {}

    func waitForReadToStart() async {
        if readStarted > 0 { return }
        await withCheckedContinuation { startWaiters.append($0) }
    }

    func releaseReads() {
        holdReads = false
        let waiting = parked
        parked = []
        waiting.forEach { $0.resume() }
    }

    func reconciled(_ saved: GameState, through now: Date) async throws -> GameState {
        calls += 1
        running += 1
        maxRunning = max(maxRunning, running)
        defer { running -= 1 }
        readStarted += 1
        let starting = startWaiters
        startWaiters = []
        starting.forEach { $0.resume() }
        if holdReads { await withCheckedContinuation { parked.append($0) } }
        // Let overlapping callers (if serialization were broken) run into each other.
        await Task.yield()
        if passThrough { return saved }
        var next = saved
        next.settle(day: now, steps: steps, distance: nil)
        return next
    }
}

private final class FakePending: PendingEventStoring {
    var stored: [GrowthEvent] = []
    var failSave = false
    var failLoad = false
    var saves = 0
    func load() throws -> [GrowthEvent] {
        if failLoad { throw TestFailure() }
        return stored
    }
    func save(_ events: [GrowthEvent]) throws {
        if failSave { throw TestFailure() }
        stored = events
        saves += 1
    }
}

private final class FakeSync: SnapshotPublishing {
    var published = 0
    var republished = 0
    var last: MonsterSnapshot?
    func publish(_ snapshot: MonsterSnapshot) { published += 1; last = snapshot }
    func republish(_ snapshot: MonsterSnapshot) { republished += 1; last = snapshot }
}

private final class FakeWidget: WidgetPublishing {
    var published: [(snapshot: WidgetSnapshot, foreground: Bool)] = []
    func publish(_ snapshot: WidgetSnapshot, foreground: Bool) { published.append((snapshot, foreground)) }
}

private final class FakeWakeLog: BackgroundLogging {
    var stored = BackgroundLogData()
    var failSave = false
    var failLoad = false
    var saves = 0
    func load() throws -> BackgroundLogData {
        if failLoad { throw TestFailure() }
        return stored
    }
    func save(_ data: BackgroundLogData) throws {
        if failSave { throw TestFailure() }
        stored = data
        saves += 1
    }
}

private final class FakeAnnouncer: GrowthAnnouncing {
    var haptics: [GrowthEvent] = []
    var notified: [GrowthEvent] = []
    var failNotify = false
    /// Runs inside notify(), i.e. at the moment the notification is being handed to the system.
    var onNotify: (() -> Void)?
    func playHaptic(for event: GrowthEvent) { haptics.append(event) }
    func notify(_ event: GrowthEvent) async throws {
        onNotify?()
        if failNotify { throw TestFailure() }
        notified.append(event)
    }
    var permissionGranted = true
    func requestPermission() async -> Bool { permissionGranted }
    var withdrawn: [String] = []
    func withdraw(identifiers: [String]) { withdrawn += identifiers }
}

private final class FakeScheduler: RefreshScheduling {
    var scheduled = 0
    func scheduleNextRefresh() { scheduled += 1 }
}

private final class FakeObserver: HealthObserving {
    var starts = 0
    var deliveryRetries = 0
    func retryBackgroundDelivery() { deliveryRetries += 1 }
    var handler: (@Sendable (Error?, @escaping @Sendable () -> Void) -> Void)?
    func start(onUpdate: @escaping @Sendable (Error?, @escaping @Sendable () -> Void) -> Void) {
        starts += 1
        handler = onUpdate
    }
}

private final class Completions: @unchecked Sendable {
    private let lock = NSLock()
    private var value = 0
    var count: Int { lock.withLock { value } }
    func hit() { lock.withLock { value += 1 } }
}

/// Yields until `condition` holds, with a bound so a broken signal fails instead of hanging.
@MainActor
private func waitUntil(_ condition: () -> Bool) async {
    var spins = 0
    while !condition(), spins < 20_000 {
        await Task.yield()
        spins += 1
    }
}

private struct FakeActivity: AppActivityProviding { var isActive: Bool }

private final class ToggleActivity: AppActivityProviding {
    var isActive: Bool
    init(_ isActive: Bool) { self.isActive = isActive }
}

@MainActor
private struct Rig {
    let file: FakeFile
    let health = FakeHealth()
    let sync = FakeSync()
    let announcer = FakeAnnouncer()
    let scheduler = FakeScheduler()
    let pending = FakePending()
    let observer = FakeObserver()
    let widget = FakeWidget()
    let wakeLog = FakeWakeLog()
    let store: WatchGameStore

    init(state: GameState? = nil, active: Bool = true, enrolled: Bool = true, publisher: (any WidgetPublishing)? = nil,
         activity: (any AppActivityProviding)? = nil, now: Date = t0) {
        var initial = quietEgg()
        if enrolled { initial.enroll(at: t0) }
        file = FakeFile(state ?? initial)
        store = WatchGameStore(health: health, file: file, sync: sync, announcer: announcer,
                               scheduler: scheduler, activity: activity ?? FakeActivity(isActive: active),
                               pending: pending, observer: observer, widget: publisher ?? widget, wakeLog: wakeLog,
                               now: { now })
    }
}

@MainActor
@Suite(.timeLimit(.minutes(1)))
struct WatchGameStoreTests {
    @Test func overlappingRefreshesNeverRunHealthTogether() async {
        let rig = Rig()
        async let first: Void = rig.store.refresh()
        async let second: Void = rig.store.refresh(requestAccess: true)
        async let third: Void = rig.store.refresh()
        _ = await (first, second, third)
        #expect(rig.health.maxRunning == 1)
        #expect(rig.health.calls >= 2) // the access request is never merged away
        #expect(rig.store.busy == false)
    }

    @Test func plainRequestsWaitingBehindARunJoinOneSettlement() async {
        let rig = Rig()
        rig.health.holdReads = true
        let running = Task { await rig.store.refresh() }
        await rig.health.waitForReadToStart() // the first settlement is parked inside its reading
        let second = Task { await rig.store.refresh() }
        let third = Task { await rig.store.refresh() }
        while rig.store.inFlight < 3 { await Task.yield() } // both are queued behind the parked one
        rig.health.releaseReads()
        await running.value
        await second.value
        await third.value
        #expect(rig.health.calls == 2)
    }

    @Test func hatchEventIsEmittedOnce() async throws {
        let rig = Rig()
        await rig.store.refresh()
        let event = try #require(rig.store.pendingAlert)
        #expect(event.kind == .hatched)
        #expect(rig.announcer.haptics == [event])
        await rig.store.refresh() // same reading again
        #expect(rig.announcer.haptics.count == 1)
        #expect(rig.announcer.notified.isEmpty)
    }

    @Test func failedSaveKeepsStateFileAndEvents() async {
        let rig = Rig()
        await rig.store.refresh() // load + commit not needed; settles to a hatch
        let saved = rig.store.state
        let stored = rig.file.stored
        rig.health.steps = EvolutionCard.requiredSteps(stage: 1)
        rig.file.failSave = true
        await rig.store.refresh()
        #expect(rig.store.state == saved)
        #expect(rig.file.stored == stored)
        #expect(rig.announcer.haptics.count == 1)
        #expect(rig.store.message != nil)
    }

    @Test func activeAppGetsHapticAndAlertInactiveGetsNotification() async {
        let active = Rig(active: true)
        await active.store.refresh()
        #expect(active.announcer.haptics.count == 1)
        #expect(active.store.pendingAlert != nil)
        #expect(active.announcer.notified.isEmpty)

        let inactive = Rig(active: false)
        await inactive.store.refresh()
        #expect(inactive.announcer.notified.count == 1)
        #expect(inactive.announcer.haptics.isEmpty)
        #expect(inactive.store.pendingAlert == nil)
    }

    @Test func notificationFailureStillKeepsSettlement() async {
        let rig = Rig(active: false)
        rig.announcer.failNotify = true
        await rig.store.refresh()
        #expect(rig.store.state?.monster.isEgg == false)
        #expect(rig.file.stored == rig.store.state)
    }

    @Test func migrationOnlyLoadProducesNoEvent() async throws {
        // The original built-in starter is turned into a digitama by the migration: the species really changes.
        let legacy = #"{"createdAt":821692800,"enrolledAt":821692800,"lastStepDay":821750400,"ledgers":[821750400,{"creditedDistanceMeters":0,"creditedSteps":10,"creditedXP":0},821664000,{"creditedDistanceMeters":1234.5,"creditedSteps":10,"creditedXP":0}],"monster":{"distanceMeters":1234.5,"experience":0,"id":"2540C279-A1C6-49E8-84FA-65F6F0500F83","name":"도토롱","speciesId":"starter_acorn","totalCreditedSteps":20},"observedAt":821779200,"revision":3,"timeZone":{"identifier":"GMT"},"todaySteps":10}"#
        let state = try JSONDecoder().decode(GameState.self, from: Data(legacy.utf8))
        let rig = Rig(state: state, active: true)
        rig.health.passThrough = true // the reading changes nothing, so only the migration is saved
        await rig.store.refresh()
        #expect(rig.file.saves == 1)
        #expect(rig.file.stored?.monster.speciesId == "digitama")
        #expect(rig.store.pendingAlert == nil)
        #expect(rig.announcer.haptics.isEmpty)
        #expect(rig.announcer.notified.isEmpty)
        #expect(rig.pending.stored.isEmpty)
    }

    @Test func undeliveredNotificationIsKeptForNextActivation() async {
        let rig = Rig(active: false)
        rig.announcer.failNotify = true
        await rig.store.refresh()
        #expect(rig.pending.stored.count == 1) // survives a process exit
        #expect(rig.store.pendingAlert == rig.pending.stored.first)
        #expect(rig.announcer.haptics.isEmpty)
    }

    @Test func deliveredNotificationIsNotShownAgain() async {
        let rig = Rig(active: false)
        await rig.store.refresh()
        #expect(rig.announcer.notified.count == 1)
        #expect(rig.pending.stored.isEmpty)
        #expect(rig.store.pendingAlert == nil)
    }

    @Test func storedEventAppearsOnceAfterRelaunchAndIsClearedWhenDismissed() async throws {
        let first = Rig(active: false)
        first.announcer.failNotify = true
        await first.store.refresh()
        let event = try #require(first.pending.stored.first)

        // A new process: same pending file, fresh store.
        let second = Rig(state: first.file.stored, active: true)
        second.pending.stored = first.pending.stored
        second.health.passThrough = true
        await second.store.refresh()
        #expect(second.store.pendingAlert == event)
        await second.store.refresh()
        #expect(second.store.alerts == [event])
        second.store.dismissAlert(id: event.id)
        #expect(second.store.pendingAlert == nil)
        #expect(second.pending.stored.isEmpty)
    }

    @Test func severalEventsQueueInsteadOfOverwriting() async throws {
        let rig = Rig(active: true)
        await rig.store.refresh() // hatch
        let hatch = try #require(rig.store.pendingAlert)
        rig.health.steps = EvolutionCard.requiredSteps(stage: 1)
        await rig.store.refresh() // evolution
        #expect(rig.store.alerts.count == 2)
        #expect(rig.store.alerts.first == hatch)
        rig.store.dismissAlert(id: hatch.id)
        #expect(rig.store.pendingAlert?.kind == .evolved)
        #expect(rig.pending.stored.count == 1)
    }

    @Test func notificationPermissionIsRequestedOnlyWhileActive() async {
        let active = Rig(active: true)
        active.announcer.permissionGranted = false
        await active.store.refresh()
        await active.store.permissionTask?.value
        #expect(active.store.notificationsEnabled == false)
        let inactive = Rig(active: false)
        await inactive.store.refresh()
        #expect(inactive.store.permissionTask == nil)
        #expect(inactive.store.notificationsEnabled == nil)
    }

    @Test func notificationIdentifierDiffersPerTransition() async throws {
        let rig = Rig(active: true)
        await rig.store.refresh() // hatch
        rig.health.steps = EvolutionCard.requiredSteps(stage: 1)
        await rig.store.refresh() // evolution
        let hatch = try #require(rig.store.alerts.first)
        let evolution = try #require(rig.store.alerts.last)
        #expect(hatch != evolution)
        #expect(GrowthNotifier.identifier(for: hatch) == GrowthNotifier.identifier(for: hatch))
        #expect(GrowthNotifier.identifier(for: hatch) != GrowthNotifier.identifier(for: evolution))
    }

    /// An enrolled egg with a fixed partner id whose segments 1...`hits` all drop an item (drops depend on the id).
    private func eggWithDrops(segments: Int) throws -> GameState {
        for n in 1...5_000 as ClosedRange<UInt16> {
            let id = candidateId(n)
            guard (1...segments).allSatisfy({ ItemDrop.roll(monsterId: id, segment: $0, preferred: []) != nil }) else { continue }
            var state = egg(id: id)
            state.enroll(at: t0)
            return state
        }
        throw TestFailure()
    }

    @Test func itemEventsAreQueuedBeforeTheHatchAndOnlyOnceVibrate() async throws {
        let rig = Rig(state: try eggWithDrops(segments: 2), active: true)
        rig.health.steps = 10_000 // two segments, and the egg hatches and evolves in the same settlement
        await rig.store.refresh()
        #expect(rig.store.alerts.map(\.kind) == [.itemFound, .itemFound, .hatched])
        #expect(rig.store.alerts.compactMap(\.segment) == [1, 2])
        #expect(rig.store.state?.items.count == 2)
        #expect(rig.announcer.haptics == [rig.store.alerts[0]]) // one haptic for the whole settlement
        #expect(rig.pending.stored == rig.store.alerts)
        #expect(rig.pending.saves == 1) // the whole settlement is written at once, not event by event
        await rig.store.refresh() // same reading again: nothing new
        #expect(rig.store.alerts.count == 3 && rig.announcer.haptics.count == 1)
    }

    @Test func backgroundItemNotificationsUseTheirOwnIdentifiers() async throws {
        let rig = Rig(state: try eggWithDrops(segments: 1), active: false)
        rig.health.steps = 5_000
        await rig.store.refresh()
        #expect(rig.announcer.notified.map(\.kind) == [.itemFound, .hatched]) // item first, then the hatch
        let ids = rig.announcer.notified.map(GrowthNotifier.identifier(for:))
        #expect(ids[0].hasPrefix("item-") && ids[1].hasPrefix("growth-"))
        #expect(ids[0] == "item-\(rig.announcer.notified[0].monsterId.uuidString)-1")
        #expect(Set(ids).count == 2)
        #expect(rig.store.alerts.isEmpty && rig.pending.stored.isEmpty)
    }

    @Test func failedSaveMakesNoItemEvents() async throws {
        let rig = Rig(state: try eggWithDrops(segments: 1), active: true)
        rig.health.steps = 5_000
        rig.file.failSave = true
        await rig.store.refresh()
        #expect(rig.store.state?.items.isEmpty == true)
        #expect(rig.store.alerts.isEmpty && rig.announcer.haptics.isEmpty && rig.pending.stored.isEmpty)
        // The retry after the save works makes the same item.
        rig.file.failSave = false
        await rig.store.refresh()
        #expect(rig.store.alerts.first?.kind == .itemFound)
        #expect(rig.store.state?.items.first?.segment == 1)
    }

    @Test func refreshIsScheduledAfterSettlementsButNotBeforeEnrollment() async {
        let notEnrolled = Rig(enrolled: false)
        await notEnrolled.store.refresh()
        #expect(notEnrolled.scheduler.scheduled == 0)
        await notEnrolled.store.refresh(requestAccess: true) // enrolls, then settles
        #expect(notEnrolled.scheduler.scheduled == 1)
        await notEnrolled.store.refresh()
        #expect(notEnrolled.scheduler.scheduled == 2) // one per settlement
    }

    @Test func eventIsRecordedBeforeNotificationIsSent() async {
        let rig = Rig(active: false)
        var recordedAtNotify: [GrowthEvent] = []
        rig.announcer.onNotify = { recordedAtNotify = rig.pending.stored }
        await rig.store.refresh()
        #expect(recordedAtNotify.count == 1) // write-ahead: already on disk when notify starts
        #expect(rig.pending.stored.isEmpty)   // cleared after the system accepted it
    }

    @Test func unreadablePendingFileIsNotOverwrittenAndMergesLater() async throws {
        let donor = Rig(active: false)
        donor.announcer.failNotify = true
        await donor.store.refresh()
        let old = try #require(donor.pending.stored.first)

        // Another partner than the donor, whose events would otherwise be the very same event.
        var other = quietEgg(1)
        other.enroll(at: t0)
        let rig = Rig(state: other, active: false)
        rig.pending.stored = [old]
        rig.pending.failLoad = true
        rig.announcer.failNotify = true
        await rig.store.refresh() // hatch while the file cannot be read
        #expect(rig.pending.saves == 0)
        #expect(rig.pending.stored == [old])
        #expect(rig.store.alerts.count == 1) // kept in memory

        rig.pending.failLoad = false
        rig.health.steps = EvolutionCard.requiredSteps(stage: 1)
        await rig.store.refresh() // evolution; the file is readable again
        #expect(rig.pending.stored.first == old)
        #expect(rig.pending.stored.count == 3)
        #expect(rig.store.alerts == rig.pending.stored)
    }

    @Test func observerIsStartedOnceAndOnlyWhenEnrolled() async {
        let fresh = Rig(enrolled: false)
        fresh.store.startObservingIfEnrolled()
        await fresh.store.refresh()
        #expect(fresh.observer.starts == 0)
        await fresh.store.refresh(requestAccess: true)
        await fresh.store.refresh()
        fresh.store.startObservingIfEnrolled()
        #expect(fresh.observer.starts == 1)

        let enrolled = Rig()
        enrolled.store.startObservingIfEnrolled() // launch path, before any settlement
        enrolled.store.startObservingIfEnrolled()
        #expect(enrolled.observer.starts == 1)
    }

    @Test func observerUpdateSettlesReschedulesAndCompletesOnce() async throws {
        let rig = Rig(active: false)
        rig.store.startObservingIfEnrolled()
        let handler = try #require(rig.observer.handler)
        let done = Completions()
        handler(nil) { done.hit() }
        await waitUntil { done.count > 0 }
        try? await Task.sleep(for: .milliseconds(50))
        #expect(done.count == 1)
        #expect(rig.health.calls == 1)
        #expect(rig.scheduler.scheduled == 1)
        #expect(rig.announcer.notified.count == 1)
    }

    @Test func observerErrorCompletesOnceWithoutSettling() async throws {
        let rig = Rig()
        rig.store.startObservingIfEnrolled()
        let handler = try #require(rig.observer.handler)
        let done = Completions()
        handler(TestFailure()) { done.hit() }
        await waitUntil { done.count > 0 }
        try? await Task.sleep(for: .milliseconds(50))
        #expect(done.count == 1)
        #expect(rig.health.calls == 0)
    }

    @Test func eventWithNotificationInFlightIsNotPresentableUntilItFails() async {
        let rig = Rig(active: false)
        var presentableDuringNotify: Int?
        rig.announcer.onNotify = { presentableDuringNotify = rig.store.presentableAlerts.count }
        await rig.store.refresh()
        #expect(presentableDuringNotify == 0) // queued, but hidden while the notification is in flight
        #expect(rig.store.alerts.isEmpty)     // delivered: removed, nothing left to show

        let failing = Rig(active: false)
        failing.announcer.failNotify = true
        await failing.store.refresh()
        #expect(failing.store.presentableAlerts.count == 1) // failed: shown at the next activation
    }

    @Test func dismissByIdRemovesOnlyThatEvent() async throws {
        let rig = Rig(active: true)
        await rig.store.refresh() // hatch
        rig.health.steps = EvolutionCard.requiredSteps(stage: 1)
        await rig.store.refresh() // evolution
        let hatch = try #require(rig.store.alerts.first)
        let evolution = try #require(rig.store.alerts.last)
        rig.store.dismissAlert(id: evolution.id) // not the head of the queue
        #expect(rig.store.alerts == [hatch])
        rig.store.dismissAlert(id: evolution.id) // already gone: no effect
        #expect(rig.store.alerts == [hatch])
        #expect(rig.pending.stored == [hatch])
    }

    @Test func dismissedEventDoesNotReturnWhenUnreadableFileIsMerged() async throws {
        let donor = Rig(active: false)
        donor.announcer.failNotify = true
        await donor.store.refresh()
        let old = try #require(donor.pending.stored.first)

        var other = quietEgg(1)
        other.enroll(at: t0)
        let rig = Rig(state: other, active: true)
        rig.pending.stored = [old]
        rig.pending.failLoad = true
        await rig.store.refresh() // hatch queued in memory only
        let hatch = try #require(rig.store.alerts.first)
        rig.store.dismissAlert(id: hatch.id)
        rig.pending.failLoad = false
        await rig.store.refresh()
        #expect(rig.store.alerts == [old])
        #expect(rig.pending.stored == [old])
    }

    @Test func failedPendingWriteIsRetriedAtNextSettlement() async {
        let rig = Rig(active: true)
        rig.pending.failSave = true
        await rig.store.refresh() // hatch; the queue cannot be written
        #expect(rig.pending.stored.isEmpty)
        rig.pending.failSave = false
        rig.health.passThrough = true
        await rig.store.refresh() // nothing new, but the queue is saved now
        #expect(rig.pending.stored == rig.store.alerts)
        #expect(rig.pending.stored.count == 1)
    }

    @Test func mergeAfterUnreadablePendingFileIsSaved() async throws {
        // A different partner ID, so the two hatch events (random species) can never be equal and merge into one.
        var other = quietEgg(1)
        other.enroll(at: t0)
        let donor = Rig(state: other, active: false)
        donor.announcer.failNotify = true
        await donor.store.refresh()
        let old = try #require(donor.pending.stored.first)

        let rig = Rig(active: true)
        rig.pending.stored = [old]
        rig.pending.failLoad = true
        await rig.store.refresh()
        rig.pending.failLoad = false
        rig.health.passThrough = true
        await rig.store.refresh() // no new event: the merge itself must be written
        #expect(rig.pending.stored == rig.store.alerts)
        #expect(rig.pending.stored.count == 2)
    }

    @Test func coldLoadFailureKeepsRefreshChainAndFile() async {
        let rig = Rig()
        rig.file.failLoad = true
        let stored = rig.file.stored
        await rig.store.refresh()
        #expect(rig.store.state == nil)
        #expect(rig.scheduler.scheduled == 1) // enrollment unknown, still rescheduled
        #expect(rig.file.stored == stored)
        #expect(rig.file.saves == 0)
        rig.file.failLoad = false
        await rig.store.refresh() // retried
        #expect(rig.store.state != nil)
    }

    @Test func widgetCopyIsWrittenWithCommittedStateAndForegroundFlag() async throws {
        let rig = Rig(active: false)
        await rig.store.refresh()
        let last = try #require(rig.widget.published.last)
        let state = try #require(rig.store.state)
        #expect(last.snapshot.sameDisplay(as: WidgetSnapshot(state: state, now: t0)))
        #expect(!last.snapshot.isEgg)
        #expect(!last.foreground)
        let active = Rig(active: true)
        await active.store.refresh()
        #expect(active.widget.published.last?.foreground == true)
    }

    @Test func widgetCopyIsPublishedOnFirstLoadAndEverySettlementWithTheCommittedState() async {
        let rig = Rig()
        await rig.store.refresh()
        #expect(rig.widget.published.count == 2) // first load, then the committed hatch
        await rig.store.refresh() // same reading: no commit, but the publisher decides about a held-back reload
        #expect(rig.widget.published.count == 3)
        await rig.store.refresh()
        #expect(rig.widget.published.count == 4)
        rig.health.steps += 300
        await rig.store.refresh()
        #expect(rig.widget.published.count == 5)
        #expect(rig.widget.published.last?.snapshot.totalCreditedSteps == rig.store.state?.monster.totalCreditedSteps)
    }

    @Test func failedSaveDoesNotPublishTheNewStateToTheWidget() async {
        let rig = Rig()
        await rig.store.refresh()
        let before = rig.widget.published.count
        rig.health.steps = EvolutionCard.requiredSteps(stage: 1)
        rig.file.failSave = true
        await rig.store.refresh()
        // A failed commit publishes nothing, and this is not a first load either.
        #expect(rig.widget.published.count == before)
    }

    @Test func settlementWithoutChangePublishesTheCommittedStateAgain() async throws {
        let rig = Rig()
        await rig.store.refresh()
        let committed = try #require(rig.store.state)
        await rig.store.refresh() // same reading: nothing to commit
        let last = try #require(rig.widget.published.last)
        #expect(last.snapshot.sameDisplay(as: WidgetSnapshot(state: committed, now: t0)))
        #expect(rig.store.state == committed)
    }

    @Test func heldBackStepChangeIsReloadedByLaterSettlementWithoutNewSteps() async throws {
        var clock = t0
        let dir = FileManager.default.temporaryDirectory.appending(path: "widget-store-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: dir) }
        let reloads = WidgetPublisherTests.Reloads()
        let publisher = WidgetPublisher(
            snapshotURL: dir.appending(path: WidgetSnapshot.fileName), recordURL: dir.appending(path: "record.json"),
            reload: reloads.add, now: { clock })
        let rig = Rig(active: false, publisher: publisher)
        await rig.store.refresh() // first load and hatch: the look changes, so they reload
        let base = reloads.all.count
        #expect(base >= 1)
        rig.health.steps += 300
        clock = t0.addingTimeInterval(10 * 60)
        await rig.store.refresh() // steps only, in the background: held back
        #expect(reloads.all.count == base)
        await rig.store.refresh() // walking stopped: nothing to commit, still within 30 minutes
        #expect(reloads.all.count == base)
        clock = t0.addingTimeInterval(31 * 60)
        await rig.store.refresh() // nothing to commit, but the held-back change is now reloaded
        #expect(reloads.all.count == base + 1)
        await rig.store.refresh()
        #expect(reloads.all.count == base + 1)
    }

    @Test func widgetPublisherFailureDoesNotAffectSettlementOrNotification() async throws {
        // A real publisher whose copy cannot be written: a regular file sits where the directory should be.
        let blocker = FileManager.default.temporaryDirectory.appending(path: "widget-blocker-\(UUID().uuidString)")
        try Data().write(to: blocker)
        let recordURL = FileManager.default.temporaryDirectory.appending(path: "record-\(UUID().uuidString).json")
        defer {
            try? FileManager.default.removeItem(at: blocker)
            try? FileManager.default.removeItem(at: recordURL)
        }
        let reloads = WidgetPublisherTests.Reloads()
        let publisher = WidgetPublisher(
            snapshotURL: blocker.appending(path: "x.json"),
            recordURL: recordURL,
            reload: reloads.add, now: { t0 })
        let rig = Rig(active: false, publisher: publisher)
        await rig.store.refresh()
        #expect(reloads.all.isEmpty) // the failure really happened
        #expect(rig.store.state?.monster.isEgg == false)
        #expect(rig.file.stored == rig.store.state)
        #expect(rig.announcer.notified.count == 1)
    }

    @Test func activeSettlementIsNotRecordedAsABackgroundWake() async {
        let rig = Rig(active: true)
        await rig.store.refresh(wake: .refresh)
        #expect(rig.store.wakeData.entries.isEmpty)
        #expect(rig.wakeLog.saves == 0)
        await rig.store.refresh() // the foreground settlement has no wake name at all
        #expect(rig.store.wakeData.entries.isEmpty)
    }

    @Test func wakeLogRecordsSourceAndOutcome() async throws {
        let rig = Rig(active: false)
        await rig.store.refresh(wake: .refresh)
        #expect(rig.wakeLog.stored.entries.map(\.source) == [.refresh])
        #expect(rig.wakeLog.stored.entries.last?.outcome == .growth) // the egg hatched
        await rig.store.refresh(wake: .healthKit)
        #expect(rig.wakeLog.stored.entries.last?.source == .healthKit)
        #expect(rig.wakeLog.stored.entries.last?.outcome == .unchanged)
        await rig.store.refresh() // no wake name: nothing recorded
        #expect(rig.wakeLog.stored.entries.count == 2)
        #expect(rig.store.wakeData == rig.wakeLog.stored)
        #expect(rig.store.wakeData.lastSource == .healthKit)
        #expect(rig.store.wakeData.todayCount(now: t0) == 2)
    }

    @Test func arrivalIsRecordedBeforeTheSettlementFinishes() async throws {
        let rig = Rig(active: false)
        rig.health.holdReads = true
        let run = Task { await rig.store.refresh(wake: .refresh) }
        await rig.health.waitForReadToStart()
        // Cut off here (timeout, expiration, process stop) the arrival would still be in the file.
        #expect(rig.wakeLog.stored.entries.map(\.outcome) == [.arrived])
        #expect(rig.wakeLog.stored.lastSource == .refresh)
        rig.health.releaseReads()
        await run.value
        #expect(rig.wakeLog.stored.entries.map(\.outcome) == [.growth])
        #expect(rig.wakeLog.stored.entries.count == 1)
    }

    @Test func joinedRequestsEachKeepTheirOwnOutcome() async throws {
        let rig = Rig(active: false)
        rig.health.holdReads = true
        let first = Task { await rig.store.refresh(wake: .refresh) }
        await rig.health.waitForReadToStart()
        let second = Task { await rig.store.refresh(wake: .healthKit) }
        await waitUntil { rig.store.inFlight == 2 }
        rig.health.releaseReads()
        await first.value
        await second.value
        let entries = rig.store.wakeData.entries
        #expect(entries.map(\.source) == [.refresh, .healthKit])
        #expect(entries.map(\.outcome) == [.growth, .unchanged])
    }

    @Test func todayCountIsNotCappedByTheRing() async {
        let rig = Rig(active: false)
        for _ in 0..<25 { await rig.store.refresh(wake: .refresh) }
        #expect(rig.store.wakeData.entries.count == BackgroundLogData.capacity)
        #expect(rig.store.wakeData.todayCount(now: t0) == 25)
        #expect(rig.wakeLog.stored.todayCount(now: t0) == 25)
        #expect(rig.store.wakeData.summary(now: t0).contains("오늘 25회"))
    }

    @Test func wakeLogRecordsNotEnrolledAndFailure() async {
        let fresh = Rig(active: false, enrolled: false)
        await fresh.store.refresh(wake: .refresh)
        #expect(fresh.wakeLog.stored.entries.last?.outcome == .notEnrolled)

        let failing = Rig(active: false)
        failing.file.failLoad = true
        await failing.store.refresh(wake: .refresh)
        #expect(failing.wakeLog.stored.entries.last?.outcome == .failed)
    }

    @Test func wakeLogWriteFailureIsIgnored() async {
        let rig = Rig(active: false)
        rig.wakeLog.failSave = true
        await rig.store.refresh(wake: .refresh)
        #expect(rig.store.state?.monster.isEgg == false)
        #expect(rig.store.wakeData.entries.count == 1)
    }

    @Test func unreadableWakeLogIsNeverOverwrittenAndMergesLater() async {
        let rig = Rig(active: false)
        var old = BackgroundLogData()
        old = old.arriving(BackgroundLogEntry(at: t0.addingTimeInterval(-3_600), source: .healthKit, outcome: .settled))
        rig.wakeLog.stored = old
        rig.wakeLog.failLoad = true
        await rig.store.refresh(wake: .refresh)
        #expect(rig.wakeLog.saves == 0)
        #expect(rig.wakeLog.stored == old) // untouched
        #expect(rig.store.wakeData.entries.count == 1) // still shown from memory
        rig.wakeLog.failLoad = false
        await rig.store.refresh(wake: .healthKit)
        #expect(rig.wakeLog.stored.entries.count == 3) // old + both runs
        #expect(rig.wakeLog.stored.entries.first == old.entries.first)
        #expect(rig.wakeLog.stored.entries.map(\.outcome) == [.settled, .growth, .unchanged])
    }

    @Test func countsRecordedWhileTheLogWasUnreadableAreMergedSeparately() async {
        let rig = Rig(active: false)
        rig.wakeLog.failLoad = true
        for _ in 0..<25 { await rig.store.refresh(wake: .refresh) }
        rig.wakeLog.failLoad = false
        rig.store.loadWakeLog() // the home screen recovers the log
        #expect(rig.store.wakeData.todayCount(now: t0) == 25)
        #expect(rig.store.wakeData.entries.count == BackgroundLogData.capacity)
        #expect(rig.wakeLog.stored == rig.store.wakeData) // saved by the recovery itself
    }

    @Test func recoveryFromTheHomeScreenKeepsTheLogDirtyWhenSavingFails() async {
        let rig = Rig(active: false)
        rig.wakeLog.failLoad = true
        await rig.store.refresh(wake: .refresh)
        rig.wakeLog.failLoad = false
        rig.wakeLog.failSave = true
        rig.store.loadWakeLog()
        #expect(rig.wakeLog.stored.entries.isEmpty)
        rig.wakeLog.failSave = false
        rig.store.loadWakeLog() // retried
        #expect(rig.wakeLog.stored.entries.count == 1)
        #expect(rig.wakeLog.stored == rig.store.wakeData)
    }

    @Test func wakeIsClassifiedByTheStateAtArrival() async {
        let activity = ToggleActivity(false)
        let background = Rig(active: false, activity: activity)
        background.health.holdReads = true
        let first = Task { await background.store.refresh(wake: .refresh) }
        await background.health.waitForReadToStart()
        activity.isActive = true // opened while the settlement is running
        background.health.releaseReads()
        await first.value
        #expect(background.store.wakeData.entries.map(\.source) == [.refresh]) // still a background wake

        let foregroundActivity = ToggleActivity(true)
        let foreground = Rig(active: true, activity: foregroundActivity)
        foreground.health.holdReads = true
        let second = Task { await foreground.store.refresh(wake: .refresh) }
        await foreground.health.waitForReadToStart()
        foregroundActivity.isActive = false // dropped to inactive while it runs
        foreground.health.releaseReads()
        await second.value
        #expect(foreground.store.wakeData.entries.isEmpty) // arrived while active: not recorded
    }

    @Test func observerCallbackWhileActiveIsNotLogged() async throws {
        let rig = Rig(active: true)
        let completions = Completions()
        rig.store.handleObserverUpdate(error: nil, complete: { completions.hit() })
        await waitUntil { completions.count == 1 }
        #expect(completions.count == 1)
        #expect(rig.store.state != nil) // it still settled
        #expect(rig.store.wakeData.entries.isEmpty)
        rig.store.handleObserverUpdate(error: TestFailure(), complete: { completions.hit() })
        #expect(rig.store.wakeData.entries.isEmpty)
    }

    @Test func observerCallbackInBackgroundIsLoggedWithItsOutcome() async throws {
        let rig = Rig(active: false)
        let completions = Completions()
        rig.store.handleObserverUpdate(error: nil, complete: { completions.hit() })
        await waitUntil { completions.count == 1 }
        #expect(rig.store.wakeData.entries.map(\.source) == [.healthKit])
        #expect(rig.store.wakeData.entries.map(\.outcome) == [.growth])
    }

    @Test func observerErrorIsLoggedAsFailedHealthKitWake() async throws {
        let rig = Rig(active: false)
        let completions = Completions()
        rig.store.handleObserverUpdate(error: TestFailure(), complete: { completions.hit() })
        #expect(rig.wakeLog.stored.entries.map(\.source) == [.healthKit])
        #expect(rig.wakeLog.stored.entries.first?.outcome == .failed)
        #expect(completions.count == 1)
    }

    @Test func backgroundDeliveryIsRetriedEachSettlementWhileEnrolled() async {
        let rig = Rig()
        await rig.store.refresh()
        await rig.store.refresh()
        #expect(rig.observer.starts == 1)
        #expect(rig.observer.deliveryRetries == 2)
        let fresh = Rig(enrolled: false)
        await fresh.store.refresh()
        #expect(fresh.observer.deliveryRetries == 0)
    }
}

@MainActor
struct SnapshotSendPolicyTests {
    private let base = quietEgg().snapshot

    private func snapshot(revision: Int, of origin: MonsterSnapshot? = nil) -> MonsterSnapshot {
        let source = origin ?? base
        return MonsterSnapshot(schemaVersion: source.schemaVersion, revision: revision, createdAt: source.createdAt,
                               monster: source.monster, todaySteps: nil, observedAt: nil, timeZone: nil, dex: source.dex)
    }

    private func context(_ snapshot: MonsterSnapshot) -> [String: Any] {
        [SnapshotSendPolicy.contextKey: try! JSONEncoder().encode(snapshot)]
    }

    @Test func sameRevisionIsSkipped() {
        let sent = snapshot(revision: 4)
        #expect(!SnapshotSendPolicy.shouldSend(sent, lastSubmitted: context(sent)))
    }

    @Test func forceSendsEvenWithSameRevision() {
        let sent = snapshot(revision: 4)
        #expect(SnapshotSendPolicy.shouldSend(sent, lastSubmitted: context(sent), force: true))
    }

    @Test func newerRevisionIsSent() {
        #expect(SnapshotSendPolicy.shouldSend(snapshot(revision: 5), lastSubmitted: context(snapshot(revision: 4))))
    }

    @Test func schemaUpgradeAtTheSameRevisionIsSentButNotADowngrade() {
        let v2 = MonsterSnapshot(schemaVersion: 2, revision: 4, createdAt: base.createdAt, monster: base.monster,
                                 todaySteps: nil, observedAt: nil, timeZone: nil, dex: base.dex)
        let v3 = MonsterSnapshot(schemaVersion: 3, revision: 4, createdAt: base.createdAt, monster: base.monster,
                                 todaySteps: nil, observedAt: nil, timeZone: nil, dex: base.dex, items: [])
        #expect(SnapshotSendPolicy.shouldSend(v3, lastSubmitted: context(v2)))
        #expect(!SnapshotSendPolicy.shouldSend(v2, lastSubmitted: context(v3)))
        #expect(!SnapshotSendPolicy.shouldSend(v3, lastSubmitted: context(v3)))
    }

    @Test func differentPartnerIsSentEvenWithSameRevision() {
        let other = snapshot(revision: 4, of: egg(id: candidateId(60_000)).snapshot)
        #expect(SnapshotSendPolicy.shouldSend(other, lastSubmitted: context(snapshot(revision: 4))))
    }

    @Test func missingOrUndecodableContextIsSent() {
        let current = snapshot(revision: 4)
        #expect(SnapshotSendPolicy.shouldSend(current, lastSubmitted: [:]))
        #expect(SnapshotSendPolicy.shouldSend(current, lastSubmitted: [SnapshotSendPolicy.contextKey: Data("x".utf8)]))
        #expect(SnapshotSendPolicy.shouldSend(current, lastSubmitted: [SnapshotSendPolicy.contextKey: "not data"]))
    }
}

@MainActor
@Suite(.timeLimit(.minutes(1)))
struct BackgroundRunTests {
    private final class Counter { var completed = 0 }

    /// Waits well under the 5 s watchdog, so a pass means the work end completed it and not the timeout.
    private func completedBeforeWatchdog(_ counter: Counter) async -> Bool {
        let deadline = ContinuousClock.now + .seconds(2)
        while counter.completed == 0 {
            if Task.isCancelled || ContinuousClock.now >= deadline { return false }
            try? await Task.sleep(for: .milliseconds(5))
        }
        return true
    }

    @Test func completesOnceWhenWorkFinishes() async {
        let counter = Counter()
        BackgroundRun.run(timeout: .seconds(5), work: { }, complete: { counter.completed += 1 })
        #expect(await completedBeforeWatchdog(counter))
        try? await Task.sleep(for: .milliseconds(50))
        #expect(counter.completed == 1)
    }

    @Test func completesOnceWhenWorkThrows() async {
        let counter = Counter()
        BackgroundRun.run(timeout: .seconds(5), work: { throw TestFailure() }, complete: { counter.completed += 1 })
        #expect(await completedBeforeWatchdog(counter))
        try? await Task.sleep(for: .milliseconds(50))
        #expect(counter.completed == 1)
    }

    @Test func completesOnceOnTimeoutEvenIfWorkFinishesLater() async {
        let counter = Counter()
        var finish: CheckedContinuation<Void, Never>?
        BackgroundRun.run(timeout: .milliseconds(20), work: {
            await withCheckedContinuation { finish = $0 }
        }, complete: { counter.completed += 1 })
        while counter.completed == 0 { await Task.yield() } // the timeout fired
        while finish == nil { await Task.yield() }
        finish?.resume()
        try? await Task.sleep(for: .milliseconds(50))
        #expect(counter.completed == 1)
    }

    @Test func earlyFinishAndLaterCompletionStillCountOnce() async {
        let counter = Counter()
        var finish: CheckedContinuation<Void, Never>?
        let early = BackgroundRun.run(timeout: .seconds(5), work: {
            await withCheckedContinuation { finish = $0 }
        }, complete: { counter.completed += 1 })
        early() // e.g. the expiration handler
        early()
        while finish == nil { await Task.yield() }
        finish?.resume()
        try? await Task.sleep(for: .milliseconds(50))
        #expect(counter.completed == 1)
    }
}

@MainActor
@Suite(.timeLimit(.minutes(1)))
struct WidgetPublisherTests {
    final class Reloads: @unchecked Sendable {
        private let lock = NSLock()
        private var kinds: [String] = []
        func add(_ kind: String) { lock.withLock { kinds.append(kind) } }
        var all: [String] { lock.withLock { kinds } }
    }

    private func rig(clock: @escaping () -> Date, snapshotURL: URL? = nil) throws -> (WidgetPublisher, Reloads, URL) {
        let dir = FileManager.default.temporaryDirectory.appending(path: "widget-\(UUID().uuidString)")
        let url = snapshotURL ?? dir.appending(path: WidgetSnapshot.fileName)
        let reloads = Reloads()
        let publisher = WidgetPublisher(snapshotURL: url, recordURL: dir.appending(path: "record.json"),
                                        reload: reloads.add, now: clock)
        return (publisher, reloads, url)
    }

    private func state(steps: Int) -> GameState {
        var state = quietEgg()
        state.enroll(at: t0)
        var generator = SeededGenerator(seed: 7)
        state.settle(day: t0, steps: steps, distance: nil, at: nil, using: &generator)
        return state
    }

    @Test func firstPublishWritesAndReloadsOnce() throws {
        let (publisher, reloads, url) = try rig(clock: { t0 })
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        let snapshot = WidgetSnapshot(state: state(steps: 600), now: t0)
        publisher.publish(snapshot, foreground: false)
        #expect(try StateFile<WidgetSnapshot>(url: url).load() == snapshot)
        #expect(reloads.all == [WidgetSnapshot.widgetKind])
        publisher.publish(snapshot, foreground: false) // unchanged
        #expect(reloads.all.count == 1)
    }

    @Test func stepOnlyChangeInBackgroundWaitsButIsWrittenAndReloadsLater() throws {
        var now = t0
        let (publisher, reloads, url) = try rig(clock: { now })
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        let base = state(steps: 600)
        publisher.publish(WidgetSnapshot(state: base, now: now), foreground: false)
        var more = base
        var generator = SeededGenerator(seed: 7)
        more.settle(day: t0, steps: 900, distance: nil, at: nil, using: &generator)
        now = t0.addingTimeInterval(10 * 60)
        let moreSnapshot = WidgetSnapshot(state: more, now: now)
        publisher.publish(moreSnapshot, foreground: false)
        #expect(try StateFile<WidgetSnapshot>(url: url).load()?.totalCreditedSteps == moreSnapshot.totalCreditedSteps)
        #expect(reloads.all.count == 1) // held back
        now = t0.addingTimeInterval(31 * 60)
        publisher.publish(WidgetSnapshot(state: more, now: now), foreground: false)
        #expect(reloads.all.count == 2) // the held-back change is reloaded later
        publisher.publish(WidgetSnapshot(state: more, now: now), foreground: true)
        #expect(reloads.all.count == 2)
    }

    @Test func stepOnlyChangeReloadsInForeground() throws {
        let (publisher, reloads, url) = try rig(clock: { t0 })
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        let base = state(steps: 600)
        publisher.publish(WidgetSnapshot(state: base, now: t0), foreground: false)
        var more = base
        var generator = SeededGenerator(seed: 7)
        more.settle(day: t0, steps: 700, distance: nil, at: nil, using: &generator)
        publisher.publish(WidgetSnapshot(state: more, now: t0), foreground: true)
        #expect(reloads.all.count == 2)
    }

    @Test func heldBackChangeReloadsWhenTheAppIsInTheForeground() throws {
        var now = t0
        let (publisher, reloads, url) = try rig(clock: { now })
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        let base = state(steps: 600)
        publisher.publish(WidgetSnapshot(state: base, now: now), foreground: false)
        var more = base
        var generator = SeededGenerator(seed: 7)
        more.settle(day: t0, steps: 900, distance: nil, at: nil, using: &generator)
        now = t0.addingTimeInterval(10 * 60)
        publisher.publish(WidgetSnapshot(state: more, now: now), foreground: false)
        #expect(reloads.all.count == 1) // held back
        publisher.publish(WidgetSnapshot(state: more, now: now), foreground: true) // the app is opened
        #expect(reloads.all.count == 2)
    }

    @Test func copyWithUnsupportedSchemaIsRewrittenAndReloaded() throws {
        let (publisher, reloads, url) = try rig(clock: { t0 })
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        let snapshot = WidgetSnapshot(state: state(steps: 600), now: t0)
        publisher.publish(snapshot, foreground: false)
        let json = try String(contentsOf: url, encoding: .utf8)
        let future = json.replacingOccurrences(of: "\"schemaVersion\":1", with: "\"schemaVersion\":99")
        #expect(future != json)
        try Data(future.utf8).write(to: url)
        publisher.publish(snapshot, foreground: false) // same display, but the copy cannot be read by the widget
        #expect(try StateFile<WidgetSnapshot>(url: url).load()?.schemaVersion == WidgetSnapshot.currentSchemaVersion)
        #expect(reloads.all.count == 2)
    }

    @Test func missingContainerIsHarmless() throws {
        let dir = FileManager.default.temporaryDirectory.appending(path: "widget-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: dir) }
        let reloads = Reloads()
        let publisher = WidgetPublisher(snapshotURL: nil, recordURL: dir.appending(path: "record.json"),
                                        reload: reloads.add, now: { t0 })
        publisher.publish(WidgetSnapshot(state: state(steps: 600), now: t0), foreground: true)
        #expect(reloads.all.isEmpty)
    }

    @Test func unwritableCopyDoesNotReload() throws {
        // A regular file where the directory should be makes the write fail.
        let blocker = FileManager.default.temporaryDirectory.appending(path: "widget-blocker-\(UUID().uuidString)")
        try Data().write(to: blocker)
        let (publisher, reloads, _) = try rig(clock: { t0 }, snapshotURL: blocker.appending(path: "x.json"))
        defer { try? FileManager.default.removeItem(at: blocker) }
        publisher.publish(WidgetSnapshot(state: state(steps: 600), now: t0), foreground: true)
        #expect(reloads.all.isEmpty)
    }
}

@MainActor
@Suite(.timeLimit(.minutes(1)))
struct BackgroundLogTests {
    private var gmt: Calendar {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = .gmt
        return calendar
    }

    private func entry(_ minute: Int, _ source: WakeSource = .refresh) -> BackgroundLogEntry {
        BackgroundLogEntry(at: t0.addingTimeInterval(Double(minute) * 60), source: source, outcome: .unchanged)
    }

    @Test func ringKeepsNewestTwentyButCountsEverything() {
        var data = BackgroundLogData()
        for minute in 0..<25 { data = data.arriving(entry(minute), calendar: gmt) }
        #expect(data.entries.count == BackgroundLogData.capacity)
        #expect(data.entries.first?.at == entry(5).at)
        #expect(data.entries.last?.at == entry(24).at)
        #expect(data.todayCount(now: t0, calendar: gmt) == 25)
        #expect(data.lastAt == entry(24).at)
    }

    @Test func summaryUsesTheSeparateCounterAndLastTime() {
        let data = BackgroundLogData()
            .arriving(entry(0, .healthKit), calendar: gmt)
            .arriving(entry(1, .refresh), calendar: gmt)
        let summary = data.summary(now: t0.addingTimeInterval(180), calendar: gmt)
        #expect(summary.contains("앱 새로고침"))
        #expect(summary.contains("오늘 2회"))
        #expect(BackgroundLogData().summary(now: t0) == "백그라운드 실행 기록 없음")
    }

    @Test func countsRestartEachDayAndOldDaysAreDropped() {
        var data = BackgroundLogData()
        for day in 0..<10 {
            data = data.arriving(
                BackgroundLogEntry(at: t0.addingTimeInterval(Double(day) * 86_400), source: .refresh), calendar: gmt)
        }
        #expect(data.dayCounts.count == BackgroundLogData.keptDays)
        #expect(data.todayCount(now: t0.addingTimeInterval(9 * 86_400), calendar: gmt) == 1)
        #expect(data.todayCount(now: t0, calendar: gmt) == 0)
    }

    @Test func mergingKeepsDayCountsApartFromTheRing() {
        let stored = BackgroundLogData().arriving(entry(-60), calendar: gmt)
        var unsaved = BackgroundLogData()
        for minute in 0..<25 { unsaved = unsaved.arriving(entry(minute), calendar: gmt) }
        let merged = stored.merging(unsaved: unsaved, calendar: gmt)
        #expect(merged.todayCount(now: t0, calendar: gmt) == 26)
        #expect(merged.entries.count == BackgroundLogData.capacity)
        #expect(merged.lastAt == entry(24).at)
        #expect(stored.merging(unsaved: BackgroundLogData(), calendar: gmt) == stored)
    }

    @Test func finishingOnlyTouchesTheMatchingEntry() {
        let first = BackgroundLogEntry(at: t0, source: .refresh)
        let second = BackgroundLogEntry(at: t0.addingTimeInterval(60), source: .healthKit)
        let data = BackgroundLogData().arriving(first).arriving(second).finishing(id: first.id, outcome: .settled)
        #expect(data.entries.map(\.outcome) == [.settled, .arrived])
        #expect(data.finishing(id: UUID(), outcome: .failed) == data)
    }

    @Test func fileRoundTripsAndStartsEmpty() throws {
        let url = FileManager.default.temporaryDirectory.appending(path: "log-\(UUID().uuidString).json")
        defer { try? FileManager.default.removeItem(at: url) }
        let file = BackgroundLogFile(url: url)
        #expect(try file.load() == BackgroundLogData())
        let data = BackgroundLogData().arriving(entry(1, .healthKit))
        try file.save(data)
        #expect(try file.load() == data)
    }

    @Test func unreadableFileThrowsInsteadOfLookingEmpty() throws {
        let url = FileManager.default.temporaryDirectory.appending(path: "log-\(UUID().uuidString).json")
        defer { try? FileManager.default.removeItem(at: url) }
        try Data("not json".utf8).write(to: url)
        #expect(throws: (any Error).self) { try BackgroundLogFile(url: url).load() }
    }

    @Test func testHostStoreDoesNotTouchRealFiles() async {
        let store = WatchGameStore.inertForTestHost()
        await store.refresh(wake: .refresh)
        // The test host app may or may not be active; either way nothing reaches a real file.
        #expect(store.wakeData.entries.count <= 1)
    }
}

/// A quiet egg that was settled to `steps` credited steps (a finished partner from 75,000).
private func finishedPartner(steps: Int) -> GameState {
    var state = quietEgg()
    state.enroll(at: t0)
    var generator = SeededGenerator(seed: 11)
    state.settle(day: t0, steps: steps, distance: nil, at: nil, using: &generator)
    return state
}

@MainActor
@Suite(.timeLimit(.minutes(1)))
struct NewEggStoreTests {
    @Test func crossingTheThresholdQueuesOneOffer() async throws {
        let rig = Rig(state: finishedPartner(steps: Monster.stepsForNewEgg - 1), active: true)
        rig.health.steps = Monster.stepsForNewEgg
        await rig.store.refresh()
        let offers = rig.store.alerts.filter { $0.kind == .newEggReady }
        #expect(offers.count == 1)
        #expect(rig.pending.stored.filter { $0.kind == .newEggReady } == offers)
        #expect(rig.store.state?.monster.canStartNewEgg == true)
        await rig.store.refresh() // the same reading again
        await rig.store.refresh()
        #expect(rig.store.alerts.filter { $0.kind == .newEggReady }.count == 1)
        #expect(rig.announcer.haptics.filter { $0.kind == .newEggReady }.count <= 1)
    }

    @Test func aPartnerAlreadyPastTheThresholdOnLoadGetsNoOffer() async {
        let rig = Rig(state: finishedPartner(steps: Monster.stepsForNewEgg + 500), active: true)
        rig.health.passThrough = true
        await rig.store.refresh()
        #expect(rig.store.alerts.contains { $0.kind == .newEggReady } == false)
        rig.health.passThrough = false
        rig.health.steps = Monster.stepsForNewEgg + 800 // more steps, still past it: no crossing
        await rig.store.refresh()
        #expect(rig.store.alerts.contains { $0.kind == .newEggReady } == false)
        #expect(rig.store.state?.monster.canStartNewEgg == true) // only the button is shown
    }

    @Test func backgroundOfferUsesItsOwnIdentifier() async throws {
        let rig = Rig(state: finishedPartner(steps: Monster.stepsForNewEgg - 1), active: false)
        rig.health.steps = Monster.stepsForNewEgg
        await rig.store.refresh()
        let offer = try #require(rig.announcer.notified.first { $0.kind == .newEggReady })
        #expect(GrowthNotifier.identifier(for: offer) == "newegg-\(offer.monsterId.uuidString)")
        #expect(GrowthNotifier.identifier(for: offer) != "growth-\(offer.monsterId.uuidString)-\(offer.toSpeciesId)")
        #expect(rig.store.alerts.isEmpty && rig.pending.stored.isEmpty) // delivered offers leave the queue
    }

    @Test func notificationActionsMapToTheConfirmationOnly() {
        let id = candidateId(77)
        let info: [AnyHashable: Any] = [GrowthNotifier.monsterIdKey: id.uuidString]
        func target(_ action: String, category: String = GrowthNotifier.newEggCategory,
                    info: [AnyHashable: Any] = info) -> UUID? {
            GrowthNotifier.newEggTarget(category: category, action: action, userInfo: info)
        }
        #expect(target(GrowthNotifier.newEggStartAction) == id)
        #expect(target(UNNotificationDefaultActionIdentifier) == id)
        #expect(target(GrowthNotifier.newEggKeepAction) == nil)
        #expect(target(UNNotificationDismissActionIdentifier) == nil)
        #expect(target(GrowthNotifier.newEggStartAction, category: "OTHER") == nil)
        #expect(target(GrowthNotifier.newEggStartAction, info: [GrowthNotifier.monsterIdKey: "nope"]) == nil)
        #expect(target(GrowthNotifier.newEggStartAction, info: [:]) == nil)
    }

    @Test func confirmationShowsOnlyForTheCurrentFinishedPartner() async {
        let rig = Rig(state: finishedPartner(steps: Monster.stepsForNewEgg), active: true)
        rig.health.passThrough = true
        await rig.store.refresh()
        #expect(rig.store.confirmingNewEgg == false)
        rig.store.requestNewEggConfirmation(for: candidateId(1)) // some other partner
        #expect(rig.store.confirmingNewEgg == false)
        rig.store.requestNewEggConfirmation()
        #expect(rig.store.confirmingNewEgg)
        rig.store.cancelNewEggConfirmation()
        #expect(rig.store.confirmingNewEgg == false)
        #expect(rig.store.state?.generation == 0) // asking never starts one
    }

    @Test func startCommitsThenPublishesAndRefreshesTheWidget() async throws {
        let rig = Rig(state: finishedPartner(steps: Monster.stepsForNewEgg), active: true)
        let old = try #require(rig.file.stored).monster.id
        rig.store.requestNewEggConfirmation(for: old)
        let published = rig.sync.published
        let applied = await rig.store.startNewEgg(target: old)
        #expect(applied)
        let state = try #require(rig.store.state)
        #expect(state.monster.id != old && state.monster.isEgg && state.generation == 1)
        #expect(rig.file.stored == state)
        #expect(rig.sync.published > published)
        #expect(rig.sync.last == state.snapshot)
        #expect(rig.widget.published.last?.snapshot.monsterId == state.monster.id)
        #expect(rig.store.newEggConfirmation == nil)
    }

    @Test func aFailedSaveChangesNothing() async throws {
        let rig = Rig(state: finishedPartner(steps: Monster.stepsForNewEgg), active: true)
        rig.health.passThrough = true
        await rig.store.refresh()
        let state = rig.store.state
        let stored = rig.file.stored
        let queue = rig.store.alerts
        let pending = rig.pending.stored
        rig.file.failSave = true
        let applied = await rig.store.startNewEgg(target: try #require(state).monster.id)
        #expect(!applied)
        #expect(rig.store.state == state)
        #expect(rig.file.stored == stored)
        #expect(rig.store.alerts == queue && rig.pending.stored == pending)
        #expect(rig.announcer.withdrawn.isEmpty)
        #expect(rig.store.message != nil)
    }

    @Test func theSameTargetTwiceIsIgnoredAndRepublishes() async throws {
        let rig = Rig(state: finishedPartner(steps: Monster.stepsForNewEgg), active: true)
        let old = try #require(rig.file.stored).monster.id
        let first = await rig.store.startNewEgg(target: old)
        #expect(first)
        let after = rig.store.state
        let saves = rig.file.saves
        let second = await rig.store.startNewEgg(target: old)
        #expect(!second)
        #expect(rig.store.state == after && rig.file.saves == saves)
        #expect(rig.sync.republished == 1)
        #expect(rig.sync.last == after?.snapshot)
    }

    @Test func aRequestDuringASettlementRunsAfterIt() async throws {
        let rig = Rig(state: finishedPartner(steps: Monster.stepsForNewEgg - 1), active: true)
        let old = try #require(rig.file.stored).monster.id
        rig.health.steps = Monster.stepsForNewEgg
        rig.health.holdReads = true
        let settling = Task { await rig.store.refresh() }
        await rig.health.waitForReadToStart()
        let request = Task { await rig.store.startNewEgg(target: old) }
        for _ in 0..<50 { await Task.yield() }
        // Parked settlement: the request has not changed anything yet.
        #expect(rig.store.state?.monster.id == old)
        rig.health.releaseReads()
        await settling.value
        let applied = await request.value
        #expect(applied) // the settlement made the partner finished first
        #expect(rig.store.state?.generation == 1)
        #expect(rig.health.maxRunning == 1)
    }

    @Test func onlyTheFinishedPartnersOfferLeavesTheQueue() async throws {
        let rig = Rig(active: true) // a fresh egg: one big reading hatches it, evolves it and crosses 85,000
        rig.health.steps = Monster.stepsForNewEgg
        await rig.store.refresh()
        let before = rig.store.alerts
        let old = try #require(rig.store.state).monster.id
        #expect(before.contains { $0.kind == .newEggReady } && before.contains { $0.kind == .hatched })
        let applied = await rig.store.startNewEgg(target: old)
        #expect(applied)
        #expect(rig.store.alerts == before.filter { $0.kind != .newEggReady })
        #expect(rig.pending.stored == rig.store.alerts)
        #expect(rig.announcer.withdrawn == ["newegg-\(old.uuidString)"])
    }

    @Test func aWrongTargetChangesNothing() async throws {
        let rig = Rig(state: finishedPartner(steps: Monster.stepsForNewEgg), active: true)
        let before = rig.file.stored
        let applied = await rig.store.startNewEgg(target: candidateId(4_000))
        #expect(!applied)
        #expect(rig.file.stored == before && rig.file.saves == 0)
        #expect(rig.sync.republished == 1)
    }
}

@MainActor
@Suite(.timeLimit(.minutes(1)))
struct NewEggRequestReceivingTests {
    private func userInfo(_ request: NewEggRequest) throws -> [String: Any] {
        [NewEggRequest.userInfoKey: try JSONEncoder().encode(request)]
    }

    @Test func payloadDecodesOnlyAWellFormedRequest() throws {
        let request = NewEggRequest(targetMonsterId: candidateId(5), requestedAt: t0)
        #expect(NewEggRequestPayload.decode(try userInfo(request)) == request)
        #expect(NewEggRequestPayload.decode([:]) == nil)
        #expect(NewEggRequestPayload.decode(["other": try JSONEncoder().encode(request)]) == nil)
        #expect(NewEggRequestPayload.decode([NewEggRequest.userInfoKey: Data("{".utf8)]) == nil)
        #expect(NewEggRequestPayload.decode([NewEggRequest.userInfoKey: "text"]) == nil)
    }

    @Test func requestsBeforeTheHandlerWaitAndThenRun() async throws {
        let service = WatchSyncService()
        let request = NewEggRequest(targetMonsterId: candidateId(6), requestedAt: t0)
        service.session(WCSession.default, didReceiveUserInfo: try userInfo(request))
        await waitUntil { service.inFlight.count == 1 }
        for _ in 0..<20 { await Task.yield() }
        #expect(service.inFlight.count == 1) // received, not handled: a background task must keep waiting
        var seen: [NewEggRequest] = []
        service.onNewEggRequest = { seen.append($0) }
        await waitUntil { service.inFlight.count == 0 }
        #expect(seen == [request])
    }

    @Test func aMatchingRequestStartsOneNewEggAndAnOldOneIsIgnored() async throws {
        let rig = Rig(state: finishedPartner(steps: Monster.stepsForNewEgg), active: true)
        let old = try #require(rig.file.stored).monster.id
        let service = WatchSyncService()
        service.onNewEggRequest = { request in await rig.store.startNewEgg(target: request.targetMonsterId) }
        let request = NewEggRequest(targetMonsterId: old, requestedAt: t0)
        service.session(WCSession.default, didReceiveUserInfo: try userInfo(request))
        await waitUntil { rig.store.state?.generation == 1 && service.inFlight.count == 0 }
        let after = rig.store.state
        #expect(after?.generation == 1 && after?.monster.id != old)
        // The same request again (a redelivery) and a request for another partner change nothing.
        service.session(WCSession.default, didReceiveUserInfo: try userInfo(request))
        let other = NewEggRequest(targetMonsterId: candidateId(9), requestedAt: t0)
        service.session(WCSession.default, didReceiveUserInfo: try userInfo(other))
        await waitUntil { rig.sync.republished == 2 && service.inFlight.count == 0 }
        #expect(rig.store.state == after)
        #expect(rig.sync.republished == 2) // each ignored request answers with the latest snapshot
        #expect(rig.file.saves == 1)
    }

    @Test func aDelegateCallOffTheMainActorIsCountedAndApplied() async throws {
        let rig = Rig(state: finishedPartner(steps: Monster.stepsForNewEgg), active: true)
        let old = try #require(rig.file.stored).monster.id
        let service = WatchSyncService()
        service.onNewEggRequest = { request in await rig.store.startNewEgg(target: request.targetMonsterId) }
        let data = try JSONEncoder().encode(NewEggRequest(targetMonsterId: old, requestedAt: t0))
        let info: [String: Data] = [NewEggRequest.userInfoKey: data]
        // WatchConnectivity calls its delegate on a background queue.
        await Task.detached {
            service.session(WCSession.default, didReceiveUserInfo: info)
            // Counted before the call returns, so a background task never sees "nothing arrived".
            #expect(service.inFlight.count == 1)
        }.value
        await waitUntil { rig.store.state?.generation == 1 && service.inFlight.count == 0 }
        #expect(rig.store.state?.generation == 1)
        #expect(service.inFlight.count == 0)
    }

    @Test func connectivityIsIdleOnlyAfterActivationAndWithNothingPending() {
        func idle(supported: Bool = true, activated: Bool, reported: Bool = false, pending: Bool = false, inFlight: Int = 0) -> Bool {
            ConnectivityIdle.isIdle(supported: supported, activated: activated, activationReported: reported,
                                    hasContentPending: pending, requestsInFlight: inFlight)
        }
        #expect(!idle(activated: false)) // woken by a transfer, not activated yet: wait
        #expect(!idle(activated: true, pending: true))
        #expect(idle(activated: true))
        #expect(!idle(activated: true, inFlight: 1))
        #expect(idle(activated: false, reported: true)) // activation failed: do not wait forever
        #expect(!idle(activated: false, reported: true, inFlight: 1))
        #expect(idle(supported: false, activated: false))
        #expect(!idle(supported: false, activated: false, inFlight: 1))
    }

    @Test func anUnreadableTransferIsDropped() async throws {
        let service = WatchSyncService()
        var seen = 0
        service.onNewEggRequest = { _ in seen += 1 }
        service.session(WCSession.default, didReceiveUserInfo: [NewEggRequest.userInfoKey: Data("x".utf8)])
        for _ in 0..<20 { await Task.yield() }
        #expect(seen == 0 && service.inFlight.count == 0)
    }
}

private func offerEvent(_ id: UUID = candidateId(70)) -> GrowthEvent {
    let json = """
    {"kind":"newEggReady","monsterId":"\(id.uuidString)","fromSpeciesId":"a","toSpeciesId":"a",
     "intermediateSpeciesIds":[],"evolutionSteps":0,"fromName":"A","toName":"A"}
    """
    return try! JSONDecoder().decode(GrowthEvent.self, from: Data(json.utf8))
}

private func hatchEvent(_ id: UUID = candidateId(71)) -> GrowthEvent {
    let json = """
    {"kind":"hatched","monsterId":"\(id.uuidString)","fromSpeciesId":"egg","toSpeciesId":"b",
     "intermediateSpeciesIds":[],"evolutionSteps":0,"fromName":"Egg","toName":"B"}
    """
    return try! JSONDecoder().decode(GrowthEvent.self, from: Data(json.utf8))
}

@MainActor
@Suite(.timeLimit(.minutes(1)))
struct AlertFlowTests {
    @Test func anAlertNeverShowsWhileADialogIsWantedOrClosing() {
        var flow = AlertFlow()
        flow.present(hatchEvent(), dialogWanted: true)
        #expect(flow.presented == nil)
        flow.present(hatchEvent(), dialogWanted: false)
        #expect(flow.presented != nil && !flow.dialogMayShow)
        let shown = flow.close()
        #expect(shown != nil)
        #expect(flow.closing && !flow.dialogMayShow)
        flow.present(offerEvent(), dialogWanted: false) // closing: nothing presents
        #expect(flow.presented == nil)
    }

    @Test func aWantedDialogTakesTheNextSlotInsteadOfTheNextAlert() {
        var flow = AlertFlow()
        let offer = offerEvent()
        flow.present(offer, dialogWanted: false)
        _ = flow.close()
        // "새 알 키우기" was chosen: the dialog is wanted, a queued alert waits.
        flow.pauseEnded(next: hatchEvent(), dialogWanted: true)
        #expect(flow.presented == nil && !flow.closing && flow.dialogMayShow)
        // Dialog dismissed: the queued alert continues.
        flow.present(hatchEvent(), dialogWanted: false)
        #expect(flow.presented == hatchEvent())
    }

    @Test func withoutADialogTheNextAlertFollowsTheClosingPause() {
        var flow = AlertFlow()
        flow.present(hatchEvent(), dialogWanted: false)
        _ = flow.close()
        flow.pauseEnded(next: offerEvent(), dialogWanted: false)
        #expect(flow.presented == offerEvent())
    }

    @Test func aShownOfferIsDroppedOnceItLeavesTheQueue() {
        var flow = AlertFlow()
        let offer = offerEvent()
        flow.present(offer, dialogWanted: false)
        let kept = flow.dropOfferIfGone(from: [offer])
        #expect(!kept)
        #expect(flow.presented == offer)
        let dropped = flow.dropOfferIfGone(from: [hatchEvent()])
        #expect(dropped)
        #expect(flow.presented == nil && !flow.closing)
        // Other kinds stay on screen: they are records.
        flow.present(hatchEvent(), dialogWanted: false)
        let recordKept = flow.dropOfferIfGone(from: [])
        #expect(!recordKept)
        #expect(flow.presented != nil)
    }
}

@MainActor
@Suite(.timeLimit(.minutes(1)))
struct NewEggFirstLoadTests {
    @Test func aRequestThatLoadsFirstSchedulesTheRefreshAndFillsTheWidget() async throws {
        let rig = Rig(state: finishedPartner(steps: Monster.stepsForNewEgg), active: false)
        let old = try #require(rig.file.stored).monster.id
        #expect(rig.store.state == nil)
        let ignored = await rig.store.startNewEgg(target: candidateId(4_001)) // ignored path still loads
        #expect(!ignored)
        #expect(rig.scheduler.scheduled == 1)
        #expect(rig.widget.published.count == 1)
        let applied = await rig.store.startNewEgg(target: old)
        #expect(applied)
        #expect(rig.scheduler.scheduled == 2)
    }

    @Test func aFailedFirstLoadKeepsTheRefreshChainAlive() async {
        let rig = Rig(state: finishedPartner(steps: Monster.stepsForNewEgg), active: false)
        rig.file.failLoad = true
        let applied = await rig.store.startNewEgg(target: candidateId(1))
        #expect(!applied)
        #expect(rig.scheduler.scheduled == 1)
    }

    @Test func startingAnEggKeepsAHealthNotice() async throws {
        let rig = Rig(state: finishedPartner(steps: Monster.stepsForNewEgg), active: true)
        rig.health.passThrough = true
        await rig.store.refresh()
        let notice = try #require(rig.store.message) // no readable steps today
        let old = try #require(rig.store.state).monster.id
        let applied = await rig.store.startNewEgg(target: old)
        #expect(applied)
        #expect(rig.store.message == notice)
    }

    @Test func startingAnEggClearsItsOwnEarlierFailure() async throws {
        let rig = Rig(state: finishedPartner(steps: Monster.stepsForNewEgg), active: true)
        let old = try #require(rig.file.stored).monster.id
        rig.file.failSave = true
        _ = await rig.store.startNewEgg(target: old)
        #expect(rig.store.message != nil)
        rig.file.failSave = false
        let applied = await rig.store.startNewEgg(target: old)
        #expect(applied)
        #expect(rig.store.message == nil)
    }

    @Test func stalledHealthReadHidesTheQuietFootnote() async {
        let rig = Rig(now: t0.addingTimeInterval(25 * 3600))
        rig.health.passThrough = true
        await rig.store.refresh()
        #expect(rig.store.message == nil)
        let readableAt = rig.store.state?.stepsReadableAt
        #expect(StepStall.isStalled(readableAt: readableAt, now: t0.addingTimeInterval(25 * 3600)))
    }

    @Test func renderTimeStallHidesOnlyTheQuietFootnote() {
        let readableAt = t0
        let quiet = WatchGameStore.noReadableStepsMessage
        #expect(WatchGameStore.visibleMessage(quiet, readableAt: readableAt, now: t0.addingTimeInterval(23 * 3600)) == quiet)
        #expect(WatchGameStore.visibleMessage(quiet, readableAt: readableAt, now: t0.addingTimeInterval(25 * 3600)) == nil)
        #expect(WatchGameStore.visibleMessage("다른 오류", readableAt: readableAt, now: t0.addingTimeInterval(25 * 3600)) == "다른 오류")
        #expect(WatchGameStore.visibleMessage(nil, readableAt: readableAt, now: t0.addingTimeInterval(25 * 3600)) == nil)
    }

    @Test func beforeTheStallThresholdTheFootnoteStays() async {
        let rig = Rig(now: t0.addingTimeInterval(23 * 3600))
        rig.health.passThrough = true
        await rig.store.refresh()
        #expect(rig.store.message != nil)
        #expect(!StepStall.isStalled(readableAt: rig.store.state?.stepsReadableAt, now: t0.addingTimeInterval(23 * 3600)))
    }
}
