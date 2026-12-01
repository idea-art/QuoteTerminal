import Foundation
import Darwin

/// 进程内存探针（诊断用）。
///
/// v2.56：定位「bridge.json 写入后瞬时 500MB 尖峰」时引入。
/// 通过环境变量 `QT_MEMPROBE=1` 开启；关闭时全部调用点零开销（仅一次环境变量读取）。
///
/// 用 `task_info(TASK_VM_INFO)` 读自己的 `phys_footprint` ——
/// 与 `footprint -p <pid>` 同一口径（物理页占用），可与外部采样直接对照。
public enum MemProbe {
    /// 是否开启（进程启动时读取一次）。
    public static let enabled: Bool =
        ProcessInfo.processInfo.environment["QT_MEMPROBE"] == "1"

    private static let counterLock = NSLock()
    private static var counters: [String: Int] = [:]

    /// 当前进程物理内存占用（字节）。失败返回 0。
    public static func footprintBytes() -> UInt64 {
        var info = task_vm_info_data_t()
        var count = mach_msg_type_number_t(MemoryLayout<task_vm_info_data_t>.size
                                           / MemoryLayout<natural_t>.size)
        let kr = withUnsafeMutablePointer(to: &info) { ptr -> Int32 in
            ptr.withMemoryRebound(to: integer_t.self, capacity: Int(count)) { rebound in
                task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), rebound, &count)
            }
        }
        return kr == KERN_SUCCESS ? UInt64(info.phys_footprint) : 0
    }

    /// 计数器 +1（用于统计调用频次，如 body 求值次数、bars() 调用次数）。
    public static func bump(_ key: String) {
        guard enabled else { return }
        counterLock.lock(); counters[key, default: 0] += 1; counterLock.unlock()
    }

    public static func count(_ key: String) -> Int {
        counterLock.lock(); defer { counterLock.unlock() }
        return counters[key] ?? 0
    }

    public static func resetCounters() {
        counterLock.lock(); counters.removeAll(); counterLock.unlock()
    }

    /// 打印一行诊断：时间戳 + 标签 + 物理占用 + 计数器快照。
    public static func log(_ tag: String) {
        guard enabled else { return }
        let mb = Double(footprintBytes()) / 1_048_576.0
        let ts = Date().timeIntervalSince1970
        counterLock.lock()
        let snap = counters.map { "\($0.key)=\($0.value)" }.sorted().joined(separator: ",")
        counterLock.unlock()
        let line = "[mem \(String(format: "%.3f", ts))] \(tag) fp=\(String(format: "%.1f", mb))MB {\(snap)}\n"
        FileHandle.standardError.write(Data(line.utf8))
    }
}
