#if DEBUG && targetEnvironment(simulator)
import Foundation

/// Only for intercepted simulator sessions without an iOS memory budget.
enum PhotoRehearsalMemory {
    static var available: Int {
        let host = mach_host_self()
        defer { mach_port_deallocate(mach_task_self_, host) }
        var stats = vm_statistics64_data_t()
        var count = mach_msg_type_number_t(MemoryLayout.size(ofValue: stats) / MemoryLayout<integer_t>.size)
        let status = withUnsafeMutablePointer(to: &stats) {
            $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
                host_statistics64(host, HOST_VM_INFO64, $0, &count)
            }
        }
        guard status == KERN_SUCCESS else { return 0 }
        let pages = Int(stats.free_count) + Int(stats.inactive_count)
        return max(0, pages * Int(getpagesize()) - 512 * 1024 * 1024)
    }
}
#endif
