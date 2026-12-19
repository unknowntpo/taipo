import Combine
import Darwin
import Foundation
import os

/// Spec 063 US2: one reading of this process. Numbers only.
public struct KeyboardUsage: Equatable, Sendable {
    /// How close the process is to its memory limit, from `remainingMB`.
    public enum Level: Equatable, Sendable { case normal, warning, critical }

    /// Warn at about twice, and alarm at about once, the largest rise one typing run caused
    /// (7.4 MB, `test0SustainedTypingMemoryStability`).
    public static let warningMB = 15.0
    public static let criticalMB = 8.0

    /// CPU of every thread since the last reading, 100 = one core; `nil` for the first reading.
    public var cpuPercent: Double?
    /// `phys_footprint`, decimal MB.
    public var memoryMB: Double
    /// `os_proc_available_memory()`, decimal MB; `nil` when iOS reports no limit.
    public var remainingMB: Double?

    public init(cpuPercent: Double?, memoryMB: Double, remainingMB: Double?) {
        self.cpuPercent = cpuPercent
        self.memoryMB = memoryMB
        self.remainingMB = remainingMB
    }

    public var level: Level {
        guard let remainingMB else { return .normal }
        if remainingMB < Self.criticalMB { return .critical }
        return remainingMB < Self.warningMB ? .warning : .normal
    }

    /// 「CPU 12%  48 MB  餘 22」
    public var text: String {
        var parts = [cpuPercent.map { String(format: "CPU %.0f%%", $0) } ?? "CPU –"]
        if memoryMB >= 0 { parts.append(String(format: "%.0f MB", memoryMB)) }
        if let remainingMB { parts.append(String(format: "餘 %.0f", remainingMB)) }
        return parts.joined(separator: "  ")
    }
}

/// Spec 063 US3: reads usage once per second, only between `start()` and `stop()`. Stopped, it has
/// no timer and takes no reading. The spacebar line observes only this object, so a reading never
/// redraws the rest of the keyboard.
@MainActor
public final class KeyboardUsageMonitor: ObservableObject {
    public struct Reading: Sendable {
        public var uptime: Double, cpuSeconds: Double, memoryMB: Double, remainingMB: Double?
        public init(uptime: Double, cpuSeconds: Double, memoryMB: Double, remainingMB: Double?) {
            self.uptime = uptime
            self.cpuSeconds = cpuSeconds
            self.memoryMB = memoryMB
            self.remainingMB = remainingMB
        }

        public static func current() -> Reading {
            let available = os_proc_available_memory()
            return Reading(uptime: ProcessInfo.processInfo.systemUptime,
                           cpuSeconds: Double(clock_gettime_nsec_np(CLOCK_PROCESS_CPUTIME_ID)) / 1e9,
                           memoryMB: iosPhysFootprintMB(),
                           remainingMB: available > 0 ? Double(available) / 1e6 : nil)
        }
    }

    public static let interval: TimeInterval = 1

    /// `nil` while stopped.
    @Published public private(set) var usage: KeyboardUsage?
    /// Readings taken since creation (tests).
    public private(set) var readingCount = 0
    public var isRunning: Bool { timer != nil }

    private let read: () -> Reading
    private var timer: Timer?
    private var last: Reading?

    public init(read: @escaping () -> Reading = Reading.current) { self.read = read }

    deinit { timer?.invalidate() }

    public func start() {
        guard timer == nil else { return }
        takeReading()
        let timer = Timer(timeInterval: Self.interval, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.takeReading() }
        }
        timer.tolerance = 0.1
        RunLoop.main.add(timer, forMode: .common)
        self.timer = timer
    }

    public func stop() {
        timer?.invalidate()
        timer = nil
        last = nil
        if usage != nil { usage = nil }
    }

    public func takeReading() {
        let now = read()
        readingCount += 1
        var cpu: Double?
        if let last, now.uptime > last.uptime {
            cpu = max(now.cpuSeconds - last.cpuSeconds, 0) / (now.uptime - last.uptime) * 100
        }
        last = now
        let next = KeyboardUsage(cpuPercent: cpu, memoryMB: now.memoryMB, remainingMB: now.remainingMB)
        if next != usage { usage = next }
    }
}
