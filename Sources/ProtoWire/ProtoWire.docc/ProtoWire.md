# ``ProtoWire``

Zero-copy Protocol Buffers wire format primitives, NEON SIMD varint and Base64 codecs, and single-pass back-to-front serialization in pure Embedded Swift.

## Overview

`ProtoWire` is Layer 1 of `swift-proto`. It depends solely on our workspace `SIMDKit` library—zero Apple frameworks, zero `Foundation`, and zero `unsafe` code.

- **Zero-Copy Decoding**: ``WireReader`` (`~Escapable`) borrows a `Span<UInt8>` directly, exposing length-delimited fields as lifetime-bound `Span<UInt8>`, validated `UTF8Span` (accelerated by `SIMDKit`'s 16-byte `RawSpan.isAllASCII()`), or compact 64-bit ``WireRange`` tokens.
- **Single-Pass Reverse Serialization**: ``ReverseWireWriter`` (`~Copyable`) writes from back to front into a `UniqueArray<UInt8>`, eliminating the traditional two-pass size-measurement walk required by Protobuf length prefixes. See <doc:ReverseEncoding>.
- **Vectorized Codecs**: ``Varint`` accelerates packed repeated integer counting and 1-byte decoding with `SIMD16<UInt8>.highBitMask`; ``Base64SIMD`` encodes 12 bytes to 16 Base64 characters per NEON iteration using `SIMDKit`'s `vqtbl1q_u8` and `vqtbl4q_u8` table lookups.

## Topics

### Essentials
- <doc:ReverseEncoding>
- ``WireReader``
- ``ReverseWireWriter``
- ``ForwardWireWriter``

### Wire Format & Codecs
- ``WireType``
- ``FieldTag``
- ``WireRange``
- ``ZigZag``
- ``Varint``
- ``Base64SIMD``
- ``ProtoError``
