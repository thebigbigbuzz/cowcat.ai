import Foundation
import Metal

/// Process-wide GPU resource cache: one compiled shader library + render
/// pipeline per device, shared by every pane/window, and persisted through an
/// `MTLBinaryArchive` so subsequent launches skip pipeline compilation.
final class MetalPipelineCache {
    static let shared = MetalPipelineCache()

    /// Reports which shader path was used: "metallib" (build-time compiled)
    /// or "source" (runtime fallback).
    private(set) static var lastLibrarySource = "source"

    private struct Entry {
        let pipeline: MTLRenderPipelineState
        let archive: MTLBinaryArchive?
    }

    private var entries: [UInt64: Entry] = [:]
    private let lock = NSLock()

    private var archiveURL: URL {
        let base = FileManager.default.urls(for: .applicationSupportDirectory,
                                            in: .userDomainMask).first
            ?? FileManager.default.temporaryDirectory
        let dir = base.appendingPathComponent("cowcat.ai", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir.appendingPathComponent("MetalPipelines.metallib")
    }

    private var legacyArchiveURL: URL {
        let base = FileManager.default.urls(for: .applicationSupportDirectory,
                                            in: .userDomainMask).first
            ?? FileManager.default.temporaryDirectory
        return base.appendingPathComponent("cowcat.ai/MetalPipelines.metallib")
    }

    func pipeline(for device: MTLDevice) throws -> MTLRenderPipelineState {
        lock.lock()
        if let entry = entries[device.registryID] {
            lock.unlock()
            return entry.pipeline
        }
        lock.unlock()

        let library = try Self.loadLibrary(device: device)
        guard let vertex = library.makeFunction(name: "quad_vertex"),
              let fragment = library.makeFunction(name: "textured_fragment") else {
            throw NSError(domain: "cowcat.ai", code: 1, userInfo:
                [NSLocalizedDescriptionKey: "shader functions not found"])
        }
        let descriptor = MTLRenderPipelineDescriptor()
        descriptor.vertexFunction = vertex
        descriptor.fragmentFunction = fragment
        descriptor.colorAttachments[0].pixelFormat = MetalRenderer.pixelFormat
        // Premultiplied-alpha source (CGBitmapContext .premultipliedLast)
        descriptor.colorAttachments[0].isBlendingEnabled = true
        descriptor.colorAttachments[0].sourceRGBBlendFactor = .one
        descriptor.colorAttachments[0].destinationRGBBlendFactor = .oneMinusSourceAlpha
        descriptor.colorAttachments[0].sourceAlphaBlendFactor = .one
        descriptor.colorAttachments[0].destinationAlphaBlendFactor = .oneMinusSourceAlpha

        var archive: MTLBinaryArchive?
        if #available(macOS 11.0, *) {
            // Migrate the pre-rename pipeline cache once.
            if !FileManager.default.fileExists(atPath: archiveURL.path),
               FileManager.default.fileExists(atPath: legacyArchiveURL.path) {
                try? FileManager.default.copyItem(at: legacyArchiveURL, to: archiveURL)
            }
            let archiveDescriptor = MTLBinaryArchiveDescriptor()
            let url = archiveURL
            if FileManager.default.fileExists(atPath: url.path) {
                archiveDescriptor.url = url
            }
            archive = try? device.makeBinaryArchive(descriptor: archiveDescriptor)
            if let archive {
                descriptor.binaryArchives = [archive]
            }
        }

        let pipeline = try device.makeRenderPipelineState(descriptor: descriptor)

        // Persist newly compiled functions for fast cold launch next time.
        if #available(macOS 11.0, *), let archive {
            if !FileManager.default.fileExists(atPath: archiveURL.path) {
                try? archive.addRenderPipelineFunctions(descriptor: descriptor)
                try? archive.serialize(to: archiveURL)
            }
        }

        lock.lock()
        entries[device.registryID] = Entry(pipeline: pipeline, archive: archive)
        lock.unlock()
        return pipeline
    }

    /// Prefer a build-time `default.metallib` (app bundle Resources); fall back
    /// to compiling the embedded MSL source at runtime (CLT-only builds).
    private static func loadLibrary(device: MTLDevice) throws -> MTLLibrary {
        if let library = try? device.makeDefaultLibrary(bundle: Bundle.main) {
            lastLibrarySource = "metallib"
            return library
        }
        if let library = device.makeDefaultLibrary() {
            lastLibrarySource = "metallib"
            return library
        }
        lastLibrarySource = "source"
        return try device.makeLibrary(source: MetalShaders.source, options: nil)
    }
}
