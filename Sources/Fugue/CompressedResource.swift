import Compression
import Foundation

/// Lazily decodes `.lzfse`-compressed bundled resources via Apple's system `libcompression`.
enum CompressedResource {
    private static let defaultMaxDecodedBytes = 16 * 1024 * 1024

    static func decompressLZFSE(_ compressed: Data, maxBytes: Int = defaultMaxDecodedBytes) -> Data? {
        guard !compressed.isEmpty, maxBytes >= 0 else { return nil }
        var stream = compression_stream(
            dst_ptr: UnsafeMutablePointer<UInt8>(bitPattern: 1)!,
            dst_size: 0,
            src_ptr: UnsafePointer<UInt8>(bitPattern: 1)!,
            src_size: 0,
            state: nil
        )
        guard compression_stream_init(&stream, COMPRESSION_STREAM_DECODE, COMPRESSION_LZFSE) == COMPRESSION_STATUS_OK else {
            return nil
        }
        defer { compression_stream_destroy(&stream) }

        let chunkSize = 64 * 1024
        var output = Data()
        output.reserveCapacity(min(maxBytes, max(chunkSize, compressed.count * 2)))
        var scratch = [UInt8](repeating: 0, count: chunkSize)

        return compressed.withUnsafeBytes { rawInput -> Data? in
            guard let base = rawInput.bindMemory(to: UInt8.self).baseAddress else { return nil }
            stream.src_ptr = base
            stream.src_size = rawInput.count
            let flags = Int32(COMPRESSION_STREAM_FINALIZE.rawValue)

            while true {
                let status: compression_status = scratch.withUnsafeMutableBufferPointer { dst in
                    stream.dst_ptr = dst.baseAddress!
                    stream.dst_size = dst.count
                    return compression_stream_process(&stream, flags)
                }
                let produced = chunkSize - stream.dst_size
                if produced > 0 {
                    if output.count + produced > maxBytes { return nil }
                    output.append(contentsOf: scratch.prefix(produced))
                }
                switch status {
                case COMPRESSION_STATUS_END:
                    return output
                case COMPRESSION_STATUS_OK:
                    if produced == 0 && stream.src_size == 0 { return nil }
                default:
                    return nil
                }
            }
        }
    }

    static func data(
        forResource name: String,
        withExtension ext: String,
        subdirectory: String,
        bundle: Bundle? = FugueResources.bundle,
        maxBytes: Int = defaultMaxDecodedBytes
    ) -> Data? {
        if let url = bundle?.url(forResource: "\(name).\(ext)", withExtension: "lzfse", subdirectory: subdirectory),
           let compressed = try? Data(contentsOf: url),
           let decoded = decompressLZFSE(compressed, maxBytes: maxBytes) {
            return decoded
        }
        if let url = bundle?.url(forResource: name, withExtension: ext, subdirectory: subdirectory),
           let raw = try? Data(contentsOf: url) {
            return raw
        }
        return nil
    }
}
