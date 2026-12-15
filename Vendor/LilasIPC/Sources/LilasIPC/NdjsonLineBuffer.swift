import Foundation

/// Splits a byte stream into newline-terminated lines. A line may arrive in
/// any number of chunks and one chunk may carry several lines.
struct NdjsonLineBuffer {
    let maxLineBytes: Int
    private var pending = Data()

    init(maxLineBytes: Int) {
        self.maxLineBytes = maxLineBytes
    }

    /// Returns the lines the chunk completed, without their newline. Throws
    /// once a single line exceeds `maxLineBytes`.
    mutating func append(_ chunk: Data) throws -> [Data] {
        pending.append(chunk)
        var lines: [Data] = []
        while let newline = pending.firstIndex(of: UInt8(ascii: "\n")) {
            lines.append(Data(pending[pending.startIndex..<newline]))
            pending = Data(pending[pending.index(after: newline)...])
        }
        guard pending.count <= maxLineBytes else {
            throw IPCError.responseTooLarge(limit: maxLineBytes)
        }
        for line in lines where line.count > maxLineBytes {
            throw IPCError.responseTooLarge(limit: maxLineBytes)
        }
        return lines
    }
}
