import Foundation

enum Gunzip {
    /// The contents of a gzip file with at most a file name in its header.
    static func data(_ gzipped: Data) throws -> Data {
        let bytes = [UInt8](gzipped)
        guard bytes.count > 18, bytes[0] == 0x1F, bytes[1] == 0x8B, bytes[3] & ~0x08 == 0 else { throw CocoaError(.fileReadCorruptFile) }
        var start = 10
        if bytes[3] & 0x08 != 0 { start = (bytes[start...].firstIndex(of: 0) ?? start) + 1 }
        return try NSData(data: Data(bytes[start..<(bytes.count - 8)])).decompressed(using: .zlib) as Data
    }
}
