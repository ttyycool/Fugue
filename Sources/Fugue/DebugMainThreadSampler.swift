#if DEBUG
    import CDebugSupport
    import Darwin
    import Foundation
    import os

    /// Best-effort self-task frame-pointer samples. The main thread stays running;
    /// no process-wide tracing, thread suspension, signals or UI access is used.
    final class DebugMainThreadSampler {
        private let lock = OSAllocatedUnfairLock<Void>()
        private let timer: DispatchSourceTimer
        private let start: Double
        private let thread: mach_port_t
        private var lastPulse: Double
        private var sampledPulse: Double = -1
        private var entries: [[String: Any]] = []
        private var stopped = false
        init(start: Double) {
            precondition(Thread.isMainThread)
            self.start = start
            lastPulse = start
            thread = pthread_mach_thread_np(pthread_self())
            timer = DispatchSource.makeTimerSource(
                queue: DispatchQueue(label: "fugue.debug.self-stacks", qos: .userInitiated))
            timer.schedule(deadline: .now() + 0.02, repeating: 0.02, leeway: .milliseconds(1))
            timer.setEventHandler { [weak self] in self?.captureIfStalled() }
            timer.resume()
        }
        deinit { timer.cancel() }
        func pulse() {
            lock.lock()
            lastPulse = ProcessInfo.processInfo.systemUptime
            lock.unlock()
        }
        private func captureIfStalled() {
            let now = ProcessInfo.processInfo.systemUptime
            lock.lock()
            let pulse = lastPulse
            guard !stopped, entries.count < 12, now - pulse > 0.1, sampledPulse != pulse else {
                lock.unlock()
                return
            }
            sampledPulse = pulse
            lock.unlock()
            var addresses = [UInt64](repeating: 0, count: 48)
            let count = fugue_debug_thread_frames(thread, &addresses, addresses.count)
            var frames: [[String: Any]] = []
            for address in addresses.prefix(Int(count)) {
                var image = [CChar](repeating: 0, count: 256)
                var symbol = [CChar](repeating: 0, count: 1024)
                _ = fugue_debug_symbol(address, &image, image.count, &symbol, symbol.count)
                frames.append([
                    "address": String(address, radix: 16), "image": String(cString: image),
                    "symbol": String(cString: symbol)
                ])
            }
            let duration = ProcessInfo.processInfo.systemUptime - now
            lock.lock()
            defer { lock.unlock() }
            if !stopped {
                entries.append([
                    "elapsed": now - start, "mainPulseAge": now - pulse, "captureDuration": duration, "frames": frames
                ])
            }
        }
        func stop() -> [String: Any] {
            lock.lock()
            defer { lock.unlock() }
            stopped = true
            timer.cancel()
            return [
                "method": "bounded-self-task-frame-pointers", "threshold": 0.1, "threadSuspended": false,
                "samples": entries
            ]
        }
    }
#endif
