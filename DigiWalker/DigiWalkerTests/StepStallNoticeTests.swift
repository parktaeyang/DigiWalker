import DigiWalkerCore
import Foundation
import Testing
@testable import DigiWalker

@MainActor
struct StepStallNoticeTests {
    private let readable = Date(timeIntervalSince1970: 1_800_000_000)
    private let hour: TimeInterval = 3600

    private func snapshot(version: Int = 5, readableAt: Date? = nil) throws -> MonsterSnapshot {
        let readablePart = readableAt.map { #","stepsReadableAt":\#($0.timeIntervalSinceReferenceDate)"# } ?? ""
        let json = #"{"schemaVersion":\#(version),"revision":2,"createdAt":821692800,"monster":{"id":"7770E692-324B-4A27-90EA-437743B4195A","speciesId":"digitama","name":"디지타마","totalCreditedSteps":0,"distanceMeters":0},"timeZone":{"identifier":"GMT"},"dex":[{"speciesId":"digitama","firstMetAt":821692800,"firstMetSteps":0}],"items":[],"generation":0\#(readablePart)}"#
        return try JSONDecoder().decode(MonsterSnapshot.self, from: Data(json.utf8))
    }

    @Test func v4SnapshotNeverShowsTheNotice() throws {
        let v4 = try snapshot(version: 4)
        #expect(StepStallNotice.evaluate(snapshot: v4, receivedAt: readable, now: readable.addingTimeInterval(100 * hour)) == nil)
    }

    @Test func boundaryAt35And37Hours() throws {
        let v5 = try snapshot(readableAt: readable)
        #expect(v5.supersedes(nil))
        let received = { (now: Date) in now.addingTimeInterval(-hour) }
        let early = readable.addingTimeInterval(35 * hour)
        let late = readable.addingTimeInterval(37 * hour)
        #expect(StepStallNotice.evaluate(snapshot: v5, receivedAt: received(early), now: early) == nil)
        let notice = try #require(StepStallNotice.evaluate(snapshot: v5, receivedAt: received(late), now: late))
        #expect(notice.settingsPath == StepStallNotice.settingsPath)
    }

    @Test func between24And36HoursThePhoneStaysQuiet() throws {
        let v5 = try snapshot(readableAt: readable)
        let now = readable.addingTimeInterval(30 * hour)
        #expect(StepStallNotice.evaluate(snapshot: v5, receivedAt: now.addingTimeInterval(-hour), now: now) == nil)
    }

    @Test func notEnrolledV5HasNoReference() throws {
        let v5 = try snapshot(readableAt: nil)
        #expect(StepStallNotice.evaluate(snapshot: v5, receivedAt: readable, now: readable.addingTimeInterval(100 * hour)) == nil)
    }

    @Test func staleReceptionUsesTheNoNewsVariant() throws {
        let v5 = try snapshot(readableAt: readable)
        let now = readable.addingTimeInterval(60 * hour)
        let notice = try #require(StepStallNotice.evaluate(snapshot: v5, receivedAt: readable.addingTimeInterval(hour), now: now))
        #expect(notice.message.contains("소식이 없어요"))
        #expect(notice.settingsPath == nil)
    }
}
