import Darwin
import QuartzCore

/// 性能计量：帧率（1s 与 30s 滑动平均）、进程 CPU%（rusage 差分）、内存（phys_footprint，与活动监视器一致）。
@MainActor
final class PerfMeter {
    private var frameTimes: [CFTimeInterval] = []
    private var lastSample: (wall: CFTimeInterval, cpu: Double)?
    private(set) var cpuPercent: Double = 0
    private(set) var memoryMB: Double = 0
    private var lastStatsAt: CFTimeInterval = 0

    func frame(at time: CFTimeInterval) {
        frameTimes.append(time)
        let cutoff = time - 30
        if let first = frameTimes.first, first < cutoff {
            frameTimes.removeFirst(frameTimes.firstIndex { $0 >= cutoff } ?? frameTimes.count)
        }
    }

    /// 最近 1 秒的帧数。
    var fps: Int {
        guard let last = frameTimes.last else { return 0 }
        return frameTimes.reversed().prefix { last - $0 < 1 }.count
    }

    /// 最近 30 秒的平均帧率（不足 30 秒按实际时长算）。
    var fps30: Double {
        guard let first = frameTimes.first, let last = frameTimes.last, last > first else { return 0 }
        return Double(frameTimes.count - 1) / (last - first)
    }

    /// 至多每 0.5s 采样一次 CPU 与内存，返回是否更新。
    func sampleIfNeeded(now: CFTimeInterval) -> Bool {
        guard now - lastStatsAt >= 0.5 else { return false }
        lastStatsAt = now
        let cpu = Self.cpuSeconds()
        if let lastSample, now > lastSample.wall {
            cpuPercent = (cpu - lastSample.cpu) / (now - lastSample.wall) * 100
        }
        lastSample = (now, cpu)
        memoryMB = Self.footprintMB()
        return true
    }

    func reset() {
        frameTimes.removeAll()
        lastSample = nil
    }

    static func cpuSeconds() -> Double {
        var usage = rusage()
        getrusage(RUSAGE_SELF, &usage)
        func seconds(_ t: timeval) -> Double { Double(t.tv_sec) + Double(t.tv_usec) / 1_000_000 }
        return seconds(usage.ru_utime) + seconds(usage.ru_stime)
    }

    static func footprintMB() -> Double {
        var info = task_vm_info_data_t()
        var count = mach_msg_type_number_t(MemoryLayout<task_vm_info_data_t>.size / MemoryLayout<natural_t>.size)
        let result = withUnsafeMutablePointer(to: &info) { pointer in
            pointer.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
                task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), $0, &count)
            }
        }
        guard result == KERN_SUCCESS else { return 0 }
        return Double(info.phys_footprint) / 1_048_576
    }
}
