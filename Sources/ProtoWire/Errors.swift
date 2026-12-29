// Errors.swift — Typed throws error domain for ProtoWire, ProtoRuntime, and ProtoParallel.
// Zero existential `any Error` allocations in pure Embedded Swift.

/// Errors raised during Protocol Buffers wire decoding, encoding, schema compilation,
/// JSON conversion, or compressed envelope framing.
@frozen
public enum ProtoError: Error, Equatable, Hashable, Sendable {
    /// The input buffer ended before a complete tag, varint, fixed value, or length-delimited payload could be read.
    case truncated
    /// A varint exceeded 10 bytes or overflowed the 64-bit unsigned integer range on its 10th byte.
    case malformedVarint
    /// A field tag decoded to field number `0` or exceeded the Protobuf maximum (`536_870_911`).
    case invalidTag
    /// A wire type value outside `0...5` was encountered.
    case unsupportedWireType(UInt8)
    /// A field carried a wire type incompatible with the schema expectation.
    case unexpectedWireType(expected: WireType, actual: WireType)
    /// A `string` field contained ill-formed UTF-8 bytes.
    case invalidUTF8
    /// Nested message or group depth exceeded the safety bound (default: 100).
    case recursionLimitExceeded
    /// An `endGroup` tag did not match its enclosing `startGroup` field number.
    case unmatchedGroupEnd
    /// A caller-provided fixed-capacity `OutputSpan` or `MutableRawSpan` ran out of room.
    case bufferOverflow
    /// A Base64-encoded `bytes` field contained illegal characters or malformed padding.
    case invalidBase64
    /// A Proto3 canonical JSON document was syntactically or semantically malformed.
    case invalidJSON
    /// A compiled schema table or message descriptor contained conflicting or invalid field metadata.
    case invalidSchema
    /// A compressed envelope failed decompression or had an unknown framing header.
    case compressionFailed
    /// A Well-Known Type value violated RFC/Protobuf bounds (e.g., Timestamp nanos outside `0..<1_000_000_000`).
    case invalidWellKnownValue

    /// Human-readable error identifier usable in Embedded Swift without runtime reflection.
    public var label: String {
        switch self {
        case .truncated: "truncated"
        case .malformedVarint: "malformedVarint"
        case .invalidTag: "invalidTag"
        case .unsupportedWireType(let w): "unsupportedWireType(\(w))"
        case .unexpectedWireType(let e, let a): "unexpectedWireType(expected:\(e.rawValue),actual:\(a.rawValue))"
        case .invalidUTF8: "invalidUTF8"
        case .recursionLimitExceeded: "recursionLimitExceeded"
        case .unmatchedGroupEnd: "unmatchedGroupEnd"
        case .bufferOverflow: "bufferOverflow"
        case .invalidBase64: "invalidBase64"
        case .invalidJSON: "invalidJSON"
        case .invalidSchema: "invalidSchema"
        case .compressionFailed: "compressionFailed"
        case .invalidWellKnownValue: "invalidWellKnownValue"
        }
    }
}
