import DigiWalkerCore
import Foundation

/// The stall notice on the partner screen. The watch owns the reference time (`stepsReadableAt`, v5); the phone only
/// applies the shared rule with its own clock. Snapshots below v5 carry no reference, so they never show it.
struct StepStallNotice: Equatable {
    let title: String
    let message: String
    /// Where to turn the read permission back on; nil for the "no news from the watch" variant.
    let settingsPath: String?
    let footnote: String?

    static let settingsPath = "설정 > 개인정보 보호 및 보안 > 건강 > DigiWalker"

    static func evaluate(snapshot: MonsterSnapshot, receivedAt: Date, now: Date) -> StepStallNotice? {
        guard snapshot.schemaVersion >= MonsterSnapshot.stepsReadableAtSchemaVersion,
              StepStall.isStalled(readableAt: snapshot.stepsReadableAt, now: now,
                                  threshold: StepStall.phoneThreshold) else { return nil }
        // `receivedAt` is the phone's own clock and has no resend lag, so the plain 24 hours apply ("no news").
        if StepStall.isStalled(readableAt: receivedAt, now: now) {
            return StepStallNotice(title: "걸음이 하루 넘게 멈췄어요",
                                   message: "워치에서 하루 넘게 소식이 없어요. 워치 착용·연결과 건강 권한을 확인해 주세요.",
                                   settingsPath: nil, footnote: nil)
        }
        return StepStallNotice(title: "걸음이 하루 넘게 멈췄어요",
                               message: "하루 넘게 워치가 건강 앱에서 걸음을 읽지 못했어요. 읽기 권한을 켜 주세요. 권한이 켜져 있다면 워치를 착용했는지 확인해 주세요.",
                               settingsPath: settingsPath,
                               footnote: "다시 읽을 수 있게 되면 건강 앱에 남아 있는 걸음은 반영돼요.")
    }
}
