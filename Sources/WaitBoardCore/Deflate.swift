// Raw deflate (RFC 1951) on top of zlib, the same on every platform: Darwin's Compression framework and NSData.compressed do not exist on Linux.
import Foundation
import CZlib

public enum Deflate {
    public enum Failure: Error, Equatable { case compress(Int32), decompress(Int32), tooLarge }

    /// Compress with raw deflate (no zlib or gzip header).
    public static func compress(_ input: Data, level: Int32 = 6) throws -> Data {
        var stream = z_stream()
        let initStatus = deflateInit2_(&stream, level, Z_DEFLATED, -15, 8, Z_DEFAULT_STRATEGY, ZLIB_VERSION, Int32(MemoryLayout<z_stream>.size))
        guard initStatus == Z_OK else { throw Failure.compress(initStatus) }
        defer { deflateEnd(&stream) }
        var out = Data(count: Int(deflateBound(&stream, UInt(input.count))))
        var status: Int32 = Z_OK
        let written: Int = try input.withUnsafeBytes { (src: UnsafeRawBufferPointer) -> Int in
            try out.withUnsafeMutableBytes { (dst: UnsafeMutableRawBufferPointer) -> Int in
                stream.next_in = UnsafeMutablePointer(mutating: src.bindMemory(to: Bytef.self).baseAddress)
                stream.avail_in = uInt(input.count)
                stream.next_out = dst.bindMemory(to: Bytef.self).baseAddress
                stream.avail_out = uInt(dst.count)
                status = deflate(&stream, Z_FINISH)
                guard status == Z_STREAM_END else { throw Failure.compress(status) }
                return dst.count - Int(stream.avail_out)
            }
        }
        out.removeSubrange(written...)
        return out
    }

    /// Inflate raw deflate data; `maxSize` bounds the result so a hostile blob cannot exhaust memory.
    public static func decompress(_ input: Data, maxSize: Int = 32 << 20) throws -> Data {
        var stream = z_stream()
        let initStatus = inflateInit2_(&stream, -15, ZLIB_VERSION, Int32(MemoryLayout<z_stream>.size))
        guard initStatus == Z_OK else { throw Failure.decompress(initStatus) }
        defer { inflateEnd(&stream) }
        var out = Data()
        var chunk = [UInt8](repeating: 0, count: 64 * 1024)
        var status: Int32 = Z_OK
        try input.withUnsafeBytes { (src: UnsafeRawBufferPointer) in
            stream.next_in = UnsafeMutablePointer(mutating: src.bindMemory(to: Bytef.self).baseAddress)
            stream.avail_in = uInt(input.count)
            repeat {
                let produced: Int = chunk.withUnsafeMutableBytes { dst in
                    stream.next_out = dst.bindMemory(to: Bytef.self).baseAddress
                    stream.avail_out = uInt(dst.count)
                    status = inflate(&stream, Z_NO_FLUSH)
                    return dst.count - Int(stream.avail_out)
                }
                guard status == Z_OK || status == Z_STREAM_END else { throw Failure.decompress(status) }
                out.append(contentsOf: chunk[0..<produced])
                if out.count > maxSize { throw Failure.tooLarge }
                if status == Z_OK && produced == 0 && stream.avail_in == 0 { throw Failure.decompress(Z_BUF_ERROR) }
            } while status != Z_STREAM_END
        }
        return out
    }
}
