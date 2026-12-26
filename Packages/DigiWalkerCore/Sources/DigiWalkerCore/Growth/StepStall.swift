import Foundation

/// Judges whether the watch has been unable to read health data for too long. Pure, so the watch and the phone use
/// the same rule: the watch owns the reference time (`GameState.stepsReadableAt`), each side supplies its own clock.
public enum StepStall {
    public static let threshold: TimeInterval = 24 * 3600

    /// Watch-to-phone resend granularity for `stepsReadableAt` (see `GameState.settle`).
    public static let resendInterval: TimeInterval = 12 * 3600

    /// The phone's threshold. The `stepsReadableAt` the phone holds is only re-sent when it crosses a
    /// `resendInterval` bucket, so it can be up to `resendInterval` older than the watch's own value. Judging at
    /// `threshold + resendInterval` means the phone never warns earlier than the watch (it may be up to
    /// `resendInterval` later).
    public static let phoneThreshold: TimeInterval = threshold + resendInterval

    /// Bucket index of a date. Kept as Double: an Int would be 32 bits on arm64_32 (watch) and could trap.
    public static func resendBucket(_ date: Date) -> Double {
        (date.timeIntervalSinceReferenceDate / resendInterval).rounded(.down)
    }

    public static func isStalled(readableAt: Date?, now: Date, threshold: TimeInterval = StepStall.threshold) -> Bool {
        guard let readableAt else { return false }
        return now.timeIntervalSince(readableAt) > threshold
    }
}
