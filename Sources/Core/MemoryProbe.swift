import Foundation

/// Reads physical memory footprint of the current process from the kernel.
/// - resident: mach_task_basic_info.resident_size
/// - footprint: task_vm_info.phys_footprint (what Activity Monitor's "Memory" shows)
public struct MemoryProbe {
    public struct Sample {
        public let residentMB: Double
        public let footprintMB: Double
    }

    public static func sample() -> Sample {
        var basic = mach_task_basic_info()
        var basicCount = mach_msg_type_number_t(MemoryLayout<mach_task_basic_info>.size) / 4
        let kr = withUnsafeMutablePointer(to: &basic) { ptr -> kern_return_t in
            ptr.withMemoryRebound(to: integer_t.self,
                                   capacity: MemoryLayout<mach_task_basic_info>.size / 4) { p in
                task_info(mach_task_self_, task_flavor_t(MACH_TASK_BASIC_INFO), p, &basicCount)
            }
        }
        let resident = kr == KERN_SUCCESS ? Double(basic.resident_size) / 1048576 : -1

        var vm = task_vm_info_data_t()
        var vmCount = mach_msg_type_number_t(MemoryLayout<task_vm_info_data_t>.size) / 4
        let kr2 = withUnsafeMutablePointer(to: &vm) { ptr -> kern_return_t in
            ptr.withMemoryRebound(to: integer_t.self,
                                   capacity: MemoryLayout<task_vm_info_data_t>.size / 4) { p in
                task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), p, &vmCount)
            }
        }
        let footprint = kr2 == KERN_SUCCESS
            ? Double(vm.phys_footprint) / 1048576
            : resident
        return Sample(residentMB: resident, footprintMB: footprint)
    }
}
