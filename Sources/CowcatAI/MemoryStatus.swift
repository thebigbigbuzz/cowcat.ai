import Darwin
import SwiftUI

/// One compact size format for the strip. Fixed precision per magnitude keeps
/// every readout inside its reserved width: 7.8 GB, 199 MB, 12.4 MB.
enum MemoryFormat {
    static func compact(_ bytes: Int64) -> String {
        guard bytes > 0 else { return "—" }
        // Decimal units on purpose: `lms ps` prints 8.32 GB for the same
        // weights, and the strip must agree with the CLI users cross-check.
        let gb = Double(bytes) / 1_000_000_000
        if gb >= 0.95 { return String(format: "%.1f GB", gb) }
        let mb = Double(bytes) / 1_000_000
        if mb >= 100 { return String(format: "%.0f MB", mb) }
        if mb >= 1 { return String(format: "%.1f MB", mb) }
        return String(format: "%.0f KB", Double(bytes) / 1024)
    }
}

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
        return MemoryFormat.compact(Int64(bytes))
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
                    .frame(width: 84, alignment: .leading)
            }
        }
        .allowsHitTesting(false)
        .help("Physical memory footprint of cowcat.ai")
        .accessibilityIdentifier("status.memory")
    }
}

/// Memory held by models this application (through `lms`) has loaded.
///
/// Shown beside the app's own footprint so the two are never confused: the RAM
/// pill is cowcat.ai the process, this pill is the models it asked LM Studio to
/// load. Weights come from `lms ps --json`; on Apple silicon unified memory that
/// figure is RAM and VRAM at once, and a load on a linked device is that peer's
/// memory, which the tooltip names.
struct ModelMemoryBadge: View {
    @ObservedObject var server: LMSServerStore

    private var localBytes: Int64 {
        server.loaded
            .filter { $0.deviceIdentifier == nil }
            .compactMap(\.sizeBytes).reduce(0, +)
    }

    private var remoteBytes: Int64 {
        server.loaded
            .filter { $0.deviceIdentifier != nil }
            .compactMap(\.sizeBytes).reduce(0, +)
    }

    private var totalText: String {
        if server.loaded.isEmpty { return "MDL —" }
        var text = "MDL " + Self.compact(localBytes)
        if remoteBytes > 0 { text += " +" + Self.compact(remoteBytes) + " LAN" }
        return text
    }

    private var tooltip: String {
        guard !server.loaded.isEmpty else { return "No model is loaded" }
        let lines = server.loaded.map { model -> String in
            let size = model.sizeBytes.map(Self.compact) ?? "unknown size"
            let where_ = model.deviceIdentifier == nil ? "This Mac (unified RAM/VRAM)"
                                                      : "linked device"
            return "\(model.title) · \(size) · \(where_)"
        }
        return (["Memory held by loaded models:"] + lines).joined(separator: "\n")
    }

    /// Fixed width so a load or unload cannot reflow the strip.
    var body: some View {
        StatusPill {
            Text(totalText)
                .frame(width: 148, alignment: .leading)
        }
        .allowsHitTesting(false)
        .help(tooltip)
        .accessibilityLabel(tooltip)
        .accessibilityIdentifier("status.model-memory")
    }

    private static func compact(_ bytes: Int64) -> String {
        MemoryFormat.compact(bytes)
    }
}
