import Foundation
import CryptoKit

/// Incremental verification; never load an original/downloaded object into Data.
public enum MTPFileDigest {
    public static func sha256(_ url: URL) throws -> (size: UInt64, hex: String) {
        let file = try FileHandle(forReadingFrom: url)
        defer { try? file.close() }
        var hash = SHA256(); var count: UInt64 = 0
        while try autoreleasepool(invoking: { () throws -> Bool in
            let bytes = try file.read(upToCount: 1_048_576) ?? Data()
            if bytes.isEmpty { return false }
            let next = count.addingReportingOverflow(UInt64(bytes.count))
            guard !next.overflow else { throw MTPParseError.malformed("File byte count overflow") }
            count = next.partialValue; hash.update(data: bytes)
            return true
        }) {}
        return (count, hash.finalize().map { String(format:"%02x",$0) }.joined())
    }
}
