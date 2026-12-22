import Foundation

// Produces the USB bulk data phase without allocating an MTP container-sized buffer.
enum UploadDataPhase {
    static func send(size: UInt64, transaction: UInt32, endpointPacketSize: Int,
                     transferSize: Int, allowSentinel: Bool = false, next: (Int) throws -> Data,
                     write: (Data) throws -> Void) throws {
        guard size <= NativeWrites.maximumPayload,
              allowSentinel || size <= NativeWrites.maximumSize, endpointPacketSize > 0,
              transferSize >= 12, transferSize <= NativeWrites.chunk,
              transferSize % endpointPacketSize == 0 else { throw WriteFailure.invalidInput }
        let length = size + 12
        var header = MTPDataWriter()
        // AOSP SendObjectInfo uses the same sentinel for unknown 32-bit size.
        let encodedLength = size > NativeWrites.maximumSize ? UInt32.max : UInt32(length)
        header.writeUInt32(encodedLength)
        header.writeUInt16(MTPContainerType.data.rawValue)
        header.writeUInt16(WriteCommand.sendObject.rawValue)
        header.writeUInt32(transaction)

        var packet = header.bytes
        var remaining = size
        while true {
            let capacity = Int(min(remaining, UInt64(transferSize - packet.count)))
            if capacity != 0 {
                let data = try next(capacity)
                guard !data.isEmpty, data.count <= capacity else { throw WriteFailure.incomplete }
                remaining -= UInt64(data.count)
                // A complete source chunk already has the exact USB transfer boundary.
                if packet.isEmpty && (data.count == transferSize || remaining == 0) {
                    try write(data)
                    if remaining == 0 { break }
                } else {
                    packet.append(data)
                }
                continue
            }
            try write(packet)
            if remaining == 0 { break }
            packet.removeAll(keepingCapacity: true)
        }
        if length % UInt64(endpointPacketSize) == 0 {
            try write(Data())
        }
    }
}
