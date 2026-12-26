import Foundation
import Testing
@testable import DigiWalkerCore

@Suite struct StepStallTests {
    private let start = LegacyFixtures.createdAt
    private let hour: TimeInterval = 3600

    private func enrolled() -> GameState {
        var state = GameState.fixedEgg(now: start)
        state.enroll(at: start)
        return state
    }

    @Test func notEnrolledHasNoReferenceAndIsNeverStalled() {
        let state = GameState.fixedEgg(now: start)
        #expect(state.stepsReadableAt == nil)
        #expect(!StepStall.isStalled(readableAt: state.stepsReadableAt, now: start.addingTimeInterval(100 * hour)))
    }

    @Test func boundaryAt24Hours() {
        let state = enrolled()
        #expect(state.stepsReadableAt == start)
        #expect(!StepStall.isStalled(readableAt: start, now: start.addingTimeInterval(23 * hour)))
        #expect(!StepStall.isStalled(readableAt: start, now: start.addingTimeInterval(24 * hour)))
        #expect(StepStall.isStalled(readableAt: start, now: start.addingTimeInterval(25 * hour)))
    }

    @Test func phoneThresholdIs36HoursAndNeverEarlierThanTheWatch() {
        #expect(StepStall.phoneThreshold == 36 * 3600)
        let phone = { (h: Double) in StepStall.isStalled(readableAt: start, now: start.addingTimeInterval(h * 3600), threshold: StepStall.phoneThreshold) }
        #expect(!phone(35))
        #expect(!phone(36))
        #expect(phone(37))
    }

    @Test func recentCreditedReadClearsTheStall() {
        var state = enrolled()
        var generator = SeededGenerator(seed: 1)
        let read = start.addingTimeInterval(48 * hour)
        state.settle(day: start, steps: 10, distance: 1, at: read, using: &generator)
        #expect(state.stepsReadableAt == read)
        #expect(!StepStall.isStalled(readableAt: state.stepsReadableAt, now: read.addingTimeInterval(hour)))
    }

    /// One hour into a resend bucket, so tests can step inside or across bucket edges deterministically.
    private var base: Date {
        Date(timeIntervalSinceReferenceDate: (StepStall.resendBucket(start) + 1) * StepStall.resendInterval + hour)
    }

    private func settled(at: Date, state: inout GameState, generator: inout SeededGenerator) {
        state.settle(day: start, steps: 10, distance: nil, at: at, using: &generator)
    }

    @Test func recoveryFromStallRaisesRevisionOnceEvenWithoutNewSteps() {
        var state = enrolled()
        var generator = SeededGenerator(seed: 1)
        settled(at: base, state: &state, generator: &generator)
        let before = state.revision
        let read = base.addingTimeInterval(60 * hour)
        // Same step total: only the reference time moves, yet the phone must receive a newer revision.
        settled(at: read, state: &state, generator: &generator)
        #expect(state.revision == before + 1)
        settled(at: read.addingTimeInterval(600), state: &state, generator: &generator)
        #expect(state.revision == before + 1)
    }

    @Test func refreshInsideTheSameBucketKeepsRevision() {
        var state = enrolled()
        var generator = SeededGenerator(seed: 1)
        settled(at: base, state: &state, generator: &generator)
        let before = state.revision
        settled(at: base.addingTimeInterval(5 * hour), state: &state, generator: &generator)
        #expect(state.revision == before)
    }

    @Test func refreshAcrossABucketEdgeRaisesRevisionOnce() {
        var state = enrolled()
        var generator = SeededGenerator(seed: 1)
        settled(at: base, state: &state, generator: &generator)
        let before = state.revision
        settled(at: base.addingTimeInterval(12 * hour), state: &state, generator: &generator)
        #expect(state.revision == before + 1)
        settled(at: base.addingTimeInterval(13 * hour), state: &state, generator: &generator)
        #expect(state.revision == before + 1)
    }

    @Test func severalDaysSettledInOneReconcileRaiseRevisionOnce() {
        var state = enrolled()
        var generator = SeededGenerator(seed: 1)
        let days = (0..<3).map { start.addingTimeInterval(Double($0) * 24 * hour) }
        for day in days { state.settle(day: day, steps: 10, distance: nil, at: base, using: &generator) }
        let before = state.revision
        // Same totals again, later: only the reference time moves, across a bucket edge, for every day of the batch.
        let at = base.addingTimeInterval(30 * hour)
        for day in days { state.settle(day: day, steps: 10, distance: nil, at: at, using: &generator) }
        #expect(state.revision == before + 1)
    }

    @Test func unreadableSettleKeepsRevisionWhileStalled() {
        var state = enrolled()
        var generator = SeededGenerator(seed: 1)
        state.settle(day: start, steps: 10, distance: nil, at: start.addingTimeInterval(hour), using: &generator)
        let before = state.revision
        state.settle(day: start, steps: nil, distance: nil, at: start.addingTimeInterval(60 * hour), using: &generator)
        #expect(state.revision == before)
        #expect(StepStall.isStalled(readableAt: state.stepsReadableAt, now: start.addingTimeInterval(60 * hour)))
    }

    @Test func newEggGraceUsesPartnerSince() {
        var state = enrolled()
        var generator = SeededGenerator(seed: 7)
        let read = start.addingTimeInterval(hour)
        state.settle(day: start, steps: Monster.stepsForNewEgg, distance: nil, at: read, using: &generator)
        let later = start.addingTimeInterval(100 * hour)
        let applied = state.startNewEgg(target: state.monster.id, at: later, newMonsterId: testPartnerId(2))
        #expect(applied)
        #expect(state.stepsReadableAt == state.stepCutoff)
        #expect((state.stepsReadableAt ?? .distantPast) >= later)
        #expect(!StepStall.isStalled(readableAt: state.stepsReadableAt, now: later.addingTimeInterval(23 * hour)))
        #expect(StepStall.isStalled(readableAt: state.stepsReadableAt, now: later.addingTimeInterval(25 * hour)))
    }

    @Test func legacyStateWithoutCreditedThroughFallsBackToEnrollment() throws {
        var json = try #require(JSONSerialization.jsonObject(with: JSONEncoder().encode(enrolled())) as? [String: Any])
        json.removeValue(forKey: "creditedThrough")
        let legacy = try JSONDecoder().decode(GameState.self, from: JSONSerialization.data(withJSONObject: json))
        #expect(legacy.creditedThrough == nil)
        #expect(StepStall.isStalled(readableAt: legacy.stepsReadableAt, now: start.addingTimeInterval(30 * hour)))
    }

    @Test func clockGoingBackwardsIsNotStalled() {
        #expect(!StepStall.isStalled(readableAt: start, now: start.addingTimeInterval(-5 * hour)))
    }

    @Test func snapshotCarriesTheReferenceAndV4MustNotHaveIt() throws {
        let state = enrolled()
        let snapshot = state.snapshot
        #expect(snapshot.stepsReadableAt == state.stepsReadableAt)
        let decoded = try JSONDecoder().decode(MonsterSnapshot.self, from: JSONEncoder().encode(snapshot))
        #expect(decoded == snapshot)
        let v4WithField = MonsterSnapshot(schemaVersion: 4, revision: state.revision, createdAt: state.createdAt,
                                          monster: state.monster, todaySteps: nil, observedAt: nil, timeZone: .gmt,
                                          dex: state.dex, items: state.itemSummaries, generation: 0,
                                          stepsReadableAt: start)
        #expect(!v4WithField.supersedes(nil))
        let v4 = MonsterSnapshot(schemaVersion: 4, revision: state.revision, createdAt: state.createdAt,
                                 monster: state.monster, todaySteps: nil, observedAt: nil, timeZone: .gmt,
                                 dex: state.dex, items: state.itemSummaries, generation: 0)
        #expect(v4.supersedes(nil))
        #expect(snapshot.supersedes(v4))
    }

    @Test func olderSchemaRejectsTheKeyEvenAsNull() throws {
        let state = enrolled()
        var object = try #require(JSONSerialization.jsonObject(
            with: JSONEncoder().encode(state.snapshot)) as? [String: Any])
        object["schemaVersion"] = 4
        object["stepsReadableAt"] = NSNull()
        let data = try JSONSerialization.data(withJSONObject: object)
        #expect((try? JSONDecoder().decode(MonsterSnapshot.self, from: data)) == nil)
        object.removeValue(forKey: "stepsReadableAt")
        let clean = try JSONSerialization.data(withJSONObject: object)
        #expect((try? JSONDecoder().decode(MonsterSnapshot.self, from: clean)) != nil)
    }

    @MainActor @Test func unreadableHealthKeepsCreditedThrough() async throws {
        var state = enrolled()
        var generator = SeededGenerator(seed: 1)
        let first = start.addingTimeInterval(hour)
        state.settle(day: start, steps: 10, distance: nil, at: first, using: &generator)
        let result = try await GrowthService.reconcile(state, through: start.addingTimeInterval(60 * hour)) { _, _, _ in nil }
        #expect(result.creditedThrough == first)
        #expect(StepStall.isStalled(readableAt: result.stepsReadableAt, now: start.addingTimeInterval(60 * hour)))
    }

    @MainActor @Test func olderDayReadAdvancesCreditedThroughWhenTodayIsEmpty() async throws {
        var state = enrolled()
        var generator = SeededGenerator(seed: 1)
        state.settle(day: start, steps: 10, distance: nil, at: start.addingTimeInterval(hour), using: &generator)
        let now = start.addingTimeInterval(30 * hour)
        let today = state.calendar.startOfDay(for: now)
        let result = try await GrowthService.reconcile(state, through: now) { metric, from, _ in
            metric == .steps && from < today ? 10 : nil
        }
        #expect(result.creditedThrough == now)
        #expect(!StepStall.isStalled(readableAt: result.stepsReadableAt, now: now))
    }
}
