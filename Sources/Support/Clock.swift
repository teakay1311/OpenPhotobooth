import Foundation

/// Đồng hồ có thể thay thế trong kiểm thử (§17.5 TestClock).
public protocol AppClock: Sendable {
    func now() -> Date
}

public struct SystemClock: AppClock {
    public static let shared = SystemClock()
    public init() {}
    public func now() -> Date { Date() }
}

public final class TestClock: AppClock, @unchecked Sendable {
    private let lock = NSLock()
    private var current: Date
    public init(start: Date = Date(timeIntervalSince1970: 1_700_000_000)) { current = start }
    public func now() -> Date { lock.lock(); defer { lock.unlock() }; return current }
    public func advance(seconds: Double) { lock.lock(); current = current.addingTimeInterval(seconds); lock.unlock() }
    public func set(_ date: Date) { lock.lock(); current = date; lock.unlock() }
}

/// Giám sát lệch đồng hồ khi app đang chạy (§12.5, E-TRS-04).
/// So wall-clock với monotonic elapsed; lệch bất thường > 24 giờ ⇒ đóng băng tự động dọn rác.
public final class ClockSanityMonitor: @unchecked Sendable {
    private let lock = NSLock()
    private let wallAtStart: Date
    private let monotonicAtStart: ContinuousClock.Instant
    private let monotonicNow: @Sendable () -> ContinuousClock.Instant
    private var frozen = false
    public static let anomalyThresholdSeconds: Double = 86_400

    public convenience init(clock: AppClock = SystemClock.shared) {
        self.init(clock: clock, monotonicNow: { ContinuousClock.now })
    }

    init(clock: AppClock, monotonicNow: @escaping @Sendable () -> ContinuousClock.Instant) {
        wallAtStart = clock.now()
        monotonicAtStart = monotonicNow()
        self.monotonicNow = monotonicNow
    }

    public func observe(clock: AppClock = SystemClock.shared) {
        _ = sample(clock: clock)
    }

    func sample(clock: AppClock) -> (wall: Date, frozen: Bool) {
        lock.lock(); defer { lock.unlock() }
        let wall = clock.now()
        let elapsed = monotonicAtStart.duration(to: monotonicNow()).components
        let elapsedSeconds = Double(elapsed.seconds) + Double(elapsed.attoseconds) / 1e18
        let drift = wall.timeIntervalSince(wallAtStart) - elapsedSeconds
        let shouldFreeze = abs(drift) > Self.anomalyThresholdSeconds
        if shouldFreeze && !frozen {
            Log.trash.warning("Đồng hồ hệ thống thay đổi bất thường — tạm dừng tự dọn rác (E-TRS-04)")
        } else if !shouldFreeze && frozen {
            Log.trash.info("Đồng hồ trở lại bình thường — tiếp tục tự dọn rác")
        }
        frozen = shouldFreeze
        return (wall, frozen)
    }

    public var isAutoPurgeFrozen: Bool {
        lock.lock(); defer { lock.unlock() }
        return frozen
    }
}
