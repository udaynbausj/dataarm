import Darwin
import Foundation

/// Test aid for `--print-launch-time`: milliseconds from process start to a given point.
enum LaunchClock {
    static var processStart: Double? {
        var info = kinfo_proc()
        var size = MemoryLayout<kinfo_proc>.stride
        var mib: [Int32] = [CTL_KERN, KERN_PROC, KERN_PROC_PID, getpid()]
        guard sysctl(&mib, 4, &info, &size, nil, 0) == 0 else { return nil }
        let t = info.kp_proc.p_un.__p_starttime
        return Double(t.tv_sec) + Double(t.tv_usec) / 1_000_000
    }

    static func report(_ label: String) {
        guard CommandLine.arguments.contains("--print-launch-time"), let start = processStart else { return }
        let ms = (Date().timeIntervalSince1970 - start) * 1000
        print("launch \(label): \(Int(ms.rounded())) ms")
        fflush(stdout)
    }
}
