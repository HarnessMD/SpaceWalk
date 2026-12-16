import Darwin
import Foundation

/// What perception may use on an 8 GB Mac. The plan allows about 150 MB for the shell, capture and
/// accessibility tree, and up to 100 MB while text recognition runs.
public enum MemoryBudget {
    public static let processBytes = 250 * 1_048_576
    public static let ringBytes = 32 * 1_048_576
    public static let ringFrames = 3
    /// Longest side of a stored frame, in pixels.
    public static let maxFrameSide = 1920

    /// The process's physical footprint: the number Activity Monitor shows as "Memory".
    public static func footprint() -> Int { Int(info()?.phys_footprint ?? 0) }

    /// The highest footprint since the process started.
    public static func peak() -> Int { Int(info()?.ledger_phys_footprint_peak ?? 0) }

    private static func info() -> task_vm_info_data_t? {
        var info = task_vm_info_data_t()
        var count = mach_msg_type_number_t(MemoryLayout<task_vm_info_data_t>.size / MemoryLayout<integer_t>.size)
        let status = withUnsafeMutablePointer(to: &info) {
            $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) { task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), $0, &count) }
        }
        return status == KERN_SUCCESS ? info : nil
    }

    /// Stored frame size for a display: never enlarged, and never longer than `maxFrameSide`.
    public static func frameSize(width: Double, height: Double) -> (width: Int, height: Int) {
        let scale = min(1, Double(maxFrameSide) / max(width, height, 1))
        return (max(1, Int((width * scale).rounded())), max(1, Int((height * scale).rounded())))
    }
}
