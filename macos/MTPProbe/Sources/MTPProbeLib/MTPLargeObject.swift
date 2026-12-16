import Foundation

/// Object sizes are UInt64; USB container length and per-partial request counts
/// remain UInt32. A transfer chunk bound is not an object-size limit.
public enum MTPLargeObject {
    public static let ordinaryPayloadMaximum = UInt64(UInt32.max) - 12
    public static let partialChunkSize: UInt32 = 4 * 1024 * 1024
    public static func size(compressed: UInt32, property: UInt64?) -> UInt64? {
        compressed == UInt32.max ? property : UInt64(compressed)
    }
    public static func parseObjectSize(_ payload: Data) throws -> UInt64 {
        guard payload.count == 8 else { throw MTPParseError.malformed("ObjectSize must be UINT64") }
        var reader = MTPDataReader(data: payload)
        return try reader.readUInt64()
    }
    public static func partialParameters(handle: UInt32, offset: UInt64, count: UInt32,
                                         extended: Bool) throws -> [UInt32] {
        guard handle != 0, handle != UInt32.max, count > 0, count <= partialChunkSize,
              !offset.addingReportingOverflow(UInt64(count)).overflow,
              extended || offset <= UInt64(UInt32.max) else {
            throw MTPParseError.malformed("Unsupported or overflowing partial range")
        }
        let low = UInt32(truncatingIfNeeded: offset)
        return extended ? [handle, low, UInt32(offset >> 32), count] : [handle, low, count]
    }
    public static func payloadLength(header: MTPContainerHeader, expected: UInt64?) throws -> UInt64 {
        guard header.containerLength >= 12 else { throw MTPParseError.malformed("Short container") }
        let ordinary = UInt64(header.containerLength) - 12
        guard header.containerType == MTPContainerType.data.rawValue, let expected else { return ordinary }
        if header.containerLength == UInt32.max && expected >= ordinaryPayloadMaximum { return expected }
        guard expected == ordinary else { throw MTPParseError.malformed("Data length disagrees with metadata/range") }
        return ordinary
    }
}
