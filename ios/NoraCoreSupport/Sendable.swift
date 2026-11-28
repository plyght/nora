// The UniFFI-generated Swift doesn't declare Sendable, but these are safe to share:
// objects are handles to `Arc`-owned Rust values with internal synchronisation, and
// records are plain immutable values. Declaring it once here keeps the app's Swift 6
// code free of per-call-site workarounds.

extension RingSession: @unchecked Sendable {}
extension LiveMetricsHandle: @unchecked Sendable {}
extension LiveBeat: @unchecked Sendable {}
extension LiveMotion: @unchecked Sendable {}
extension LiveSummary: @unchecked Sendable {}
extension LiveBaseline: @unchecked Sendable {}
extension SyncReport: @unchecked Sendable {}
extension PairReport: @unchecked Sendable {}
