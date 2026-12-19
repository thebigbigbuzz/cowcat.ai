import Darwin
import SwiftUI

/// Live physical-memory footprint of this process (same metric as `footprint`,
/// `phys_footprint` from TASK_VM_INFO).
enum MemoryFootprint {
    static func currentBytes() -> UInt64 {
        var info = task_vm_info_data_t()
        var count = mach_msg_type_number_t(
            MemoryLayout<task_vm_info_data_t>.size / MemoryLayout<natural_t>.size)
        let result = withUnsafeMutablePointer(to: &info) { pointer in
            pointer.withMemoryRebound(to: integer_t.self,
                                      capacity: Int(count)) { rebound in
                task_info(mach_task_self_,
                          task_flavor_t(TASK_VM_INFO),
                          rebound,
                          &count)
            }
        }
        return result == KERN_SUCCESS ? info.phys_footprint : 0
    }

    static func formatted() -> String {
        let bytes = currentBytes()
        guard bytes > 0 else { return "-" }
        return ByteCountFormatter.string(fromByteCount: Int64(bytes),
                                         countStyle: .memory)
    }
}

/// Bottom-right memory readout. Refreshes every 3 s (cheap; no continuous loop).
struct MemoryStatusBadge: View {
    var body: some View {
        TimelineView(.periodic(from: .now, by: 3)) { _ in
            StatusPill {
                // "RAM 176 MB" and "RAM 1.2 GB" are different lengths; the pill
                // reserves the wider one so the strip never reflows.
                Text("RAM " + MemoryFootprint.formatted())
                    .frame(width: 74, alignment: .leading)
            }
        }
        .allowsHitTesting(false)
        .help("Physical memory footprint of cowcat.ai")
        .accessibilityIdentifier("status.memory")
    }
}
