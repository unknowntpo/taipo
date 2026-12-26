// Spec 055 Behavior 13: time in a scenario. It moves only when the scenario says so, and nothing sleeps.
import Foundation

@MainActor
final class SimClock {
    final class Timer {
        let due: Int
        fileprivate let act: @MainActor () -> Void
        fileprivate(set) var isPending = true
        fileprivate init(due: Int, act: @escaping @MainActor () -> Void) { (self.due, self.act) = (due, act) }
        func cancel() { isPending = false }
    }

    /// Milliseconds since the scenario began.
    private(set) var now = 0
    /// In the order they were set: with the same due time the older one runs first.
    private var timers: [Timer] = []

    @discardableResult
    func after(_ ms: Int, _ act: @escaping @MainActor () -> Void) -> Timer {
        let timer = Timer(due: now + ms, act: act)
        timers.append(timer)
        return timer
    }

    /// Runs every timer that is due on the way, also one that another timer sets.
    func advance(_ ms: Int) {
        let end = now + ms
        while true {
            timers.removeAll { !$0.isPending }
            guard let next = timers.filter({ $0.due <= end }).min(by: { $0.due < $1.due }) else { break }
            now = max(now, next.due)
            next.isPending = false
            next.act()
        }
        now = max(now, end)
    }

    /// The main thread stands still: time goes on, and what became due runs at the next `advance`.
    func block(_ ms: Int) { now += ms }
}
