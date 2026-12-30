// Envelope.swift — Protobuf Tip #2 ("Compress Your Protos!") + Length-Delimited Stream Framing.
// Uses OUR OWN `swift-cg/ByteCodecs` (Deflate/Inflate zlib & raw + Brotli with shared dictionary support!).

import ByteCodecs
public import ProtoWire

/// Compression algorithm for ``ProtoEnvelope`` wire framing (powered by `ByteCodecs`).
@frozen
public enum ProtoCompression: UInt8, Equatable, Hashable, Sendable {
    /// Raw uncompressed Protobuf wire bytes.
    case none = 0
    /// RFC 1950 zlib / Deflate (`ByteCodecs.Deflate.zlib` / `Inflate.zlib`).
    case zlib = 1
    /// RFC 1951 raw Deflate (`ByteCodecs.Deflate.raw` / `Inflate.raw`).
    case rawDeflate = 2
    /// RFC 7932 Brotli (`ByteCodecs.Brotli.compress` / `Brotli.decompress`, supporting shared dictionaries!).
    case brotli = 3
}

/// Self-describing compressed Protobuf framing envelope (`"SPB1" || compression || varint(rawSize) || payload`)
/// and length-delimited stream splitter (`varint(len) || message`).
public enum ProtoEnvelope {
    /// 4-byte framing magic `"SPB1"`.
    private static let magic: InlineArray<4, UInt8> = [0x53, 0x50, 0x42, 0x31]

    /// Compresses raw Protobuf wire bytes into a framed envelope using `ByteCodecs`.
    ///
    /// - Parameters:
    ///   - payload: Raw serialized Protobuf bytes.
    ///   - compression: Desired `ByteCodecs` codec (`.zlib`, `.rawDeflate`, `.brotli`, or `.none`).
    ///   - dictionary: Optional shared Brotli dictionary (for compressing batches of similar messages!).
    public static func pack(
        _ payload: [UInt8],
        compression: ProtoCompression = .zlib,
        dictionary: [UInt8] = []
    ) -> [UInt8] {
        let body: [UInt8] = switch compression {
        case .none: payload
        case .zlib: Deflate.zlib(payload, .quick)
        case .rawDeflate: Deflate.raw(payload, .quick)
        case .brotli: Brotli.compress(payload, after: dictionary)
        }
        var sizeBuf = InlineArray<10, UInt8>(repeating: 0)
        let sizeLen = Varint.encodeToInline(UInt64(payload.count), into: &sizeBuf)
        var out: [UInt8] = []
        out.reserveCapacity(5 &+ sizeLen &+ body.count)
        for i in 0..<4 { out.append(magic[i]) }
        out.append(compression.rawValue)
        for i in 0..<sizeLen { out.append(sizeBuf[i]) }
        out += body
        return out
    }

    /// Unpacks and decompresses a framed ``ProtoEnvelope`` back into raw Protobuf wire bytes.
    public static func unpack(
        _ envelope: borrowing Span<UInt8>,
        dictionary: [UInt8] = [],
        maxUncompressedBytes: Int = 64 * 1024 * 1024
    ) throws(ProtoError) -> (compression: ProtoCompression, payload: [UInt8]) {
        guard envelope.count >= 6 else { throw .truncated }
        for i in 0..<4 where envelope[i] != magic[i] { throw .compressionFailed }
        guard let comp = ProtoCompression(rawValue: envelope[4]) else { throw .compressionFailed }
        var pos = 5
        let expectedLen64 = try Varint.decode64(from: envelope, at: &pos)
        guard expectedLen64 <= UInt64(maxUncompressedBytes) else { throw .compressionFailed }
        let expectedLen = Int(expectedLen64)
        let body = envelope.extracting(pos..<envelope.count)

        let payload: [UInt8]
        do throws(CodecError) {
            payload = switch comp {
            case .none: [UInt8](capacity: body.count) { for i in body.indices { $0.append(body[i]) } }
            case .zlib: try Inflate.zlib(body, expecting: expectedLen, limit: expectedLen)
            case .rawDeflate: try Inflate.raw(body, expecting: expectedLen, limit: expectedLen)
            case .brotli: try Brotli.decompress(body, after: dictionary.span, expecting: expectedLen, limit: expectedLen)
            }
        } catch { throw .compressionFailed }
        guard payload.count == expectedLen else { throw .compressionFailed }
        return (comp, payload)
    }

    /// Serializes `message` in one reverse pass and compresses it into a ``ProtoEnvelope``.
    public static func encode<M: ProtoMessage>(
        _ message: M,
        compression: ProtoCompression = .zlib,
        dictionary: [UInt8] = []
    ) throws(ProtoError) -> [UInt8] {
        let raw = try message.serializedBytes()
        return pack(raw, compression: compression, dictionary: dictionary)
    }

    /// Decompresses a ``ProtoEnvelope`` and decodes a typed ``ProtoMessage``.
    public static func decode<M: ProtoMessage>(
        _ type: M.Type = M.self,
        from envelope: borrowing Span<UInt8>,
        dictionary: [UInt8] = [],
        maxUncompressedBytes: Int = 256 * 1024 * 1024
    ) throws(ProtoError) -> M {
        let (_, raw) = try unpack(envelope, dictionary: dictionary, maxUncompressedBytes: maxUncompressedBytes)
        return try M(serializedBytes: raw.span)
    }

    // MARK: Length-Delimited Stream Framing (`varint(length) || message`)

    /// Encodes a batch of homogeneous messages as a length-delimited stream.
    public static func encodeDelimited<M: ProtoMessage>(_ messages: [M]) throws(ProtoError) -> [UInt8] {
        var out: [UInt8] = []
        var lenBuf = InlineArray<10, UInt8>(repeating: 0)
        for msg in messages {
            let raw = try msg.serializedBytes()
            let n = Varint.encodeToInline(UInt64(raw.count), into: &lenBuf)
            out.reserveCapacity(out.count &+ n &+ raw.count)
            for i in 0..<n { out.append(lenBuf[i]) }
            out += raw
        }
        return out
    }

    /// Linearly scans a length-delimited stream into compact zero-copy ``WireRange`` slices
    /// (suitable for fanning out across CPU cores in `ProtoParallel`!).
    public static func indexDelimitedStream(_ stream: borrowing Span<UInt8>) throws(ProtoError) -> [WireRange] {
        var ranges: [WireRange] = []
        var pos = 0
        while pos < stream.count {
            let len64 = try Varint.decode64(from: stream, at: &pos)
            guard len64 <= UInt64(stream.count &- pos) else { throw .truncated }
            guard pos &+ Int(len64) <= Int(UInt32.max) else { throw .bufferOverflow }
            let len = Int(len64)
            ranges.append(WireRange(offset: pos, length: len))
            pos &+= len
        }
        return ranges
    }
}
