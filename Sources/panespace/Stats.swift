import Darwin
import Foundation
import QuartzCore

/// Running numbers for `panespace stats`: how fast keys turn into moving windows, how smooth animations are,
/// how long window scans take, and what Panespace itself costs. Written from main and `axQueue`.
final class Stats {
    private let lock = NSLock()
    private let started = CACurrentMediaTime()
    /// Key (or command) to the first frame on screen, ms. The last 200.
    private var latencies: [Double] = []
    private var commands = 0
    private var animations = 0
    private var frames = 0
    private var animatedSeconds = 0.0
    private var slowestFrame = 0.0
    private var syncs: [Double] = []
    private var syncCount = 0
    private var phases: [String: [Double]] = [:]

    func record(_ phase: String, since start: Double) {
        let elapsed = (CACurrentMediaTime() - start) * 1000
        lock.withLock {
            phases[phase, default: []].append(elapsed)
            if phases[phase]!.count > 200 { phases[phase]!.removeFirst() }
        }
    }
    /// (time, CPU seconds) every 30 s, for the recent CPU use.
    private var cpuSamples: [(Double, Double)] = []

    /// Times the main thread didn't answer for a while (keys and layout wait on it), and what it was doing.
    private var stalls = 0
    private var worstStall = 0.0
    private var lastStall: (ms: Double, doing: String, at: Date, stack: [String])?
    /// Per app: scans that took over 100 ms, and the slowest one, so a slow scan names its app.
    private var slowApps: [String: (count: Int, worst: Double)] = [:]

    func stall(_ ms: Double, doing: String, stack: [String] = []) {
        lock.withLock {
            stalls += 1
            worstStall = max(worstStall, ms)
            lastStall = (ms, doing, Date(), stack)
        }
    }

    func appScan(_ app: String, since start: Double) {
        let ms = (CACurrentMediaTime() - start) * 1000
        lock.withLock {
            phases["app_scan", default: []].append(ms)
            if phases["app_scan"]!.count > 200 { phases["app_scan"]!.removeFirst() }
            guard ms > 100 else { return }
            let old = slowApps[app] ?? (0, 0)
            slowApps[app] = (old.count + 1, max(old.worst, ms))
        }
    }

    func command() { lock.withLock { commands += 1 } }

    func latency(_ ms: Double) {
        lock.withLock {
            latencies.append(ms)
            if latencies.count > 200 { latencies.removeFirst() }
        }
    }

    func animation(frames n: Int, seconds: Double, slowest: Double) {
        lock.withLock {
            animations += 1
            frames += n
            animatedSeconds += seconds
            slowestFrame = max(slowestFrame, slowest)
        }
    }

    func sync(_ ms: Double) {
        lock.withLock {
            syncCount += 1
            syncs.append(ms)
            if syncs.count > 200 { syncs.removeFirst() }
        }
    }

    func sampleCPU() {
        let s = (CACurrentMediaTime(), Self.cpuSeconds())
        lock.withLock {
            cpuSamples.append(s)
            if cpuSamples.count > 10 { cpuSamples.removeFirst() }
        }
    }

    func json(windows: Int, workspaces: Int, displays: Int, raw: Bool = false) -> [String: Any] {
        let now = CACurrentMediaTime(), cpu = Self.cpuSeconds()
        return lock.withLock {
            let up = now - started
            func summary(_ v: [Double]) -> [String: Any] {
                guard !v.isEmpty else { return [:] }
                let s = v.sorted()
                func r(_ x: Double) -> Double { (x * 10).rounded() / 10 }
                var out: [String: Any] = ["last": r(v.last!), "median": r(s[s.count / 2]),
                                          "p95": r(s[min(s.count - 1, s.count * 95 / 100)]), "max": r(s.last!), "samples": v.count]
                if raw { out["values"] = v.map(r) }  // `panespace msg -t get_stats raw`: for before/after comparisons
                return out
            }
            var out: [String: Any] = [
                "uptime_s": Int(up),
                "cpu_avg_percent": up > 0 ? (cpu / up * 1000).rounded() / 10 : 0,
                "memory_mb": (Self.footprintMB() * 10).rounded() / 10,
                "threads": Self.threads(),
                "windows": windows, "workspaces": workspaces, "displays": displays,
                "commands": commands,
                "key_to_frame_ms": summary(latencies),
                "animations": animations,
                "fps_avg": animatedSeconds > 0 ? (Double(frames) / animatedSeconds).rounded() : 0,
                "slowest_frame_ms": (slowestFrame * 10000).rounded() / 10,
                "syncs": syncCount,
                "sync_ms": summary(syncs),
                "stalls": stalls,
                "worst_stall_ms": worstStall.rounded(),
            ]
            for (name, samples) in phases { out[name + "_ms"] = summary(samples) }
            if let l = lastStall {
                out["last_stall"] = ["ms": l.ms.rounded(), "doing": l.doing,
                                     "ago_s": Int(Date().timeIntervalSince(l.at)), "stack": l.stack] as [String: Any]
            }
            if !slowApps.isEmpty {
                out["slow_app_scans"] = slowApps.map { ["app": $0.key, "over_100ms": $0.value.count, "worst_ms": $0.value.worst.rounded()] as [String: Any] }
                    .sorted { ($0["worst_ms"] as! Double) > ($1["worst_ms"] as! Double) }
            }
            if let first = cpuSamples.first, now - first.0 > 1 {
                out["cpu_recent_percent"] = ((cpu - first.1) / (now - first.0) * 1000).rounded() / 10
            }
            return out
        }
    }

    static func cpuSeconds() -> Double {
        var u = rusage()
        getrusage(RUSAGE_SELF, &u)
        func s(_ t: timeval) -> Double { Double(t.tv_sec) + Double(t.tv_usec) / 1e6 }
        return s(u.ru_utime) + s(u.ru_stime)
    }

    /// What Activity Monitor calls Memory.
    static func footprintMB() -> Double {
        var info = task_vm_info_data_t()
        var count = mach_msg_type_number_t(MemoryLayout<task_vm_info_data_t>.size / MemoryLayout<natural_t>.size)
        let kr = withUnsafeMutablePointer(to: &info) {
            $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) { task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), $0, &count) }
        }
        return kr == KERN_SUCCESS ? Double(info.phys_footprint) / 1_048_576 : 0
    }

    static func threads() -> Int {
        var list: thread_act_array_t?
        var count = mach_msg_type_number_t(0)
        guard task_threads(mach_task_self_, &list, &count) == KERN_SUCCESS, let list else { return 0 }
        // Each entry is a send right of ours: give them back, or polling `stats` leaks ports.
        for i in 0..<Int(count) { mach_port_deallocate(mach_task_self_, list[i]) }
        vm_deallocate(mach_task_self_, vm_address_t(bitPattern: list), vm_size_t(Int(count) * MemoryLayout<thread_t>.stride))
        return Int(count)
    }
}
