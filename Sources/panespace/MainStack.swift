import Darwin
import Foundation
import QuartzCore

/// The main thread's call stack, read from another thread while the main thread is stuck, so a stall names its
/// cause. The main thread is suspended only while its registers and frame records are copied: nothing allocates
/// in that window (it could hold the allocator's lock), and memory is read with `vm_read_overwrite`, which fails
/// cleanly on a bad address instead of crashing.
enum MainStack {
    private static var port: mach_port_t = 0

    /// Call once on the main thread.
    static func register() { port = pthread_mach_thread_np(pthread_self()) }

    /// Return addresses, innermost first. Empty when the stack can't be read.
    static func capture(limit: Int = 40) -> [UInt] {
        guard port != 0 else { return [] }
        var frames = [UInt](repeating: 0, count: limit)  // allocated before the thread is suspended
        var n = 0
        frames.withUnsafeMutableBufferPointer { buf in
            guard thread_suspend(port) == KERN_SUCCESS else { return }
            defer { thread_resume(port) }
            guard let (pc, lr, start) = registers() else { return }
            let mask: UInt = 0x0000_7FFF_FFFF_FFFF  // pointer-authentication bits off
            buf[n] = pc & mask; n += 1
            if lr != 0 { buf[n] = lr & mask; n += 1 }
            var fp = start
            var record: (UInt, UInt) = (0, 0)
            while n < buf.count, fp != 0, fp & 7 == 0 {
                var size: vm_size_t = 0
                let kr = withUnsafeMutableBytes(of: &record) { raw in
                    vm_read_overwrite(mach_task_self_, vm_address_t(fp), vm_size_t(16),
                                      vm_address_t(UInt(bitPattern: raw.baseAddress)), &size)
                }
                guard kr == KERN_SUCCESS, size == 16 else { break }
                let ret = record.1 & mask
                if ret == 0 { break }
                if n < buf.count { buf[n] = ret; n += 1 }
                guard record.0 > fp else { break }  // frames grow upward; anything else is corrupt
                fp = record.0
            }
        }
        return Array(frames.prefix(n))
    }

    private static func registers() -> (pc: UInt, lr: UInt, fp: UInt)? {
        #if arch(arm64)
        var state = arm_thread_state64_t()
        var count = mach_msg_type_number_t(MemoryLayout<arm_thread_state64_t>.size / MemoryLayout<natural_t>.size)
        let kr = withUnsafeMutablePointer(to: &state) {
            $0.withMemoryRebound(to: natural_t.self, capacity: Int(count)) {
                thread_get_state(port, thread_state_flavor_t(6 /* ARM_THREAD_STATE64 */), $0, &count)
            }
        }
        guard kr == KERN_SUCCESS else { return nil }
        return (UInt(state.__pc), UInt(state.__lr), UInt(state.__fp))
        #elseif arch(x86_64)
        var state = x86_thread_state64_t()
        var count = mach_msg_type_number_t(MemoryLayout<x86_thread_state64_t>.size / MemoryLayout<natural_t>.size)
        let kr = withUnsafeMutablePointer(to: &state) {
            $0.withMemoryRebound(to: natural_t.self, capacity: Int(count)) {
                thread_get_state(port, thread_state_flavor_t(4 /* x86_THREAD_STATE64 */), $0, &count)
            }
        }
        guard kr == KERN_SUCCESS else { return nil }
        return (UInt(state.__rip), 0, UInt(state.__rbp))
        #else
        return nil
        #endif
    }

    private typealias Demangle = @convention(c) (UnsafePointer<CChar>?, Int, UnsafeMutablePointer<CChar>?,
                                                 UnsafeMutablePointer<Int>?, UInt32) -> UnsafeMutablePointer<CChar>?
    private static let demangle: Demangle? = dlsym(UnsafeMutableRawPointer(bitPattern: -2), "swift_demangle")
        .map { unsafeBitCast($0, to: Demangle.self) }

    /// "image: symbol", one per frame, repeated frames collapsed.
    static func symbolicate(_ frames: [UInt]) -> [String] {
        var out: [String] = []
        for addr in frames {
            var info = Dl_info()
            // A return address points after the call: look up the call itself.
            guard dladdr(UnsafeRawPointer(bitPattern: max(addr, 1) - 1), &info) != 0 else { out.append(String(format: "0x%lx", addr)); continue }
            let image = info.dli_fname.map { (String(cString: $0) as NSString).lastPathComponent } ?? "?"
            var name = info.dli_sname.map { String(cString: $0) } ?? String(format: "0x%lx", addr)
            if let raw = info.dli_sname, let demangle, let d = demangle(raw, strlen(raw), nil, nil, 0) {
                name = String(cString: d)
                free(d)
            }
            if name.count > 140 { name = String(name.prefix(140)) + "…" }
            let line = "\(image): \(name)"
            if out.last != line { out.append(line) }
        }
        return out
    }
}

/// Finds main-thread stalls without waking anything while idle. A run-loop observer marks when the main thread
/// starts and stops working; a one-shot timer, armed only while it works, reads the stack 200 ms into a busy period.
/// When a period over 250 ms ends, its length, label and stack go to `report`.
final class StallWatchdog {
    private let lock = NSLock()
    private var busySince = 0.0
    private var period = 0
    private var label = "idle"
    private var captured: (period: Int, label: String, frames: [UInt])?
    private let queue = DispatchQueue(label: "panespace.watchdog", qos: .utility)
    private let timer: DispatchSourceTimer
    private var observers: [CFRunLoopObserver] = []
    private let report: (_ ms: Double, _ doing: String, _ stack: [String]) -> Void

    init(report: @escaping (_ ms: Double, _ doing: String, _ stack: [String]) -> Void) {
        self.report = report
        timer = DispatchSource.makeTimerSource(queue: queue)
    }

    /// What the main thread is starting (a command, a scan result, a key in the switcher), for the report.
    func doing(_ s: String) { lock.withLock { label = s } }

    func start() {
        MainStack.register()
        timer.setEventHandler { [weak self] in self?.fire() }
        timer.schedule(deadline: .distantFuture)
        timer.resume()
        let woke = CFRunLoopObserverCreateWithHandler(nil, CFRunLoopActivity.afterWaiting.rawValue, true, CFIndex.min) { [weak self] _, _ in
            self?.began()
        }
        let sleeping = CFRunLoopObserverCreateWithHandler(nil, CFRunLoopActivity.beforeWaiting.rawValue, true, CFIndex.max) { [weak self] _, _ in
            self?.ended()
        }
        for o in [woke, sleeping].compactMap({ $0 }) {
            CFRunLoopAddObserver(CFRunLoopGetMain(), o, .commonModes)
            observers.append(o)
        }
    }

    private func began() {
        lock.withLock {
            busySince = CACurrentMediaTime()
            period &+= 1
            label = "unlabeled main-thread work"
        }
        timer.schedule(deadline: .now() + .milliseconds(200), leeway: .milliseconds(20))
    }

    private func ended() {
        timer.schedule(deadline: .distantFuture)
        let now = CACurrentMediaTime()
        let (since, p, l, cap) = lock.withLock { () -> (Double, Int, String, (period: Int, label: String, frames: [UInt])?) in
            defer { busySince = 0; label = "idle" }
            return (busySince, period, label, captured)
        }
        guard since > 0 else { return }
        let ms = (now - since) * 1000
        guard ms > 250 else { return }
        let match = cap?.period == p ? cap : nil
        let report = report
        queue.async { report(ms, match?.label ?? l, match.map { MainStack.symbolicate($0.frames) } ?? []) }
    }

    private func fire() {
        let (since, p, l) = lock.withLock { (busySince, period, label) }
        guard since > 0 else { return }
        let frames = MainStack.capture()
        lock.withLock { if period == p { captured = (p, l, frames) } }
    }
}
