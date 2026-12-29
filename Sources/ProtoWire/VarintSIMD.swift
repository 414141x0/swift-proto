// VarintSIMD.swift — Branchless O(1) varint size calculation, fast scalar/SWAR varint codec,
// and NEON SIMDKit packed-varint counting and 16-wide decoding.

import SIMDKit

/// High-performance Base-128 varint encoding, decoding, and SIMD packed-field scanners.
public enum Varint {
    // MARK: O(1) Encoded Byte Size (Branchless CLZ)

    /// Returns the exact varint byte length (`1...10`) of `value` in O(1) without branches or loops.
    @inlinable @inline(__always)
    public static func encodedSize(_ value: UInt64) -> Int {
        // bitWidth = 64 - leadingZeroBitCount; ceil(bitWidth / 7) using (9 * (63 - clz) + 73) >> 6
        let lz = (value | 1).leadingZeroBitCount
        return ((9 &* (63 &- lz)) &+ 73) &>> 6
    }

    /// Returns the exact varint byte length (`1...5`) of a 32-bit unsigned integer.
    @inlinable @inline(__always)
    public static func encodedSize(_ value: UInt32) -> Int {
        let lz = (value | 1).leadingZeroBitCount
        return ((9 &* (31 &- lz)) &+ 73) &>> 6
    }

    /// Returns the exact varint byte length of a Protobuf `int32` (`10` bytes if negative).
    @inlinable @inline(__always)
    public static func encodedSize(_ value: Int32) -> Int {
        value < 0 ? 10 : encodedSize(UInt32(bitPattern: value))
    }

    /// Returns the exact varint byte length of a Protobuf `int64`.
    @inlinable @inline(__always)
    public static func encodedSize(_ value: Int64) -> Int {
        encodedSize(UInt64(bitPattern: value))
    }

    // MARK: Fast Decoding (1-byte / 2-byte Hot Path + Strict 10-Byte Conformance)

    /// Decodes a 64-bit unsigned varint from `bytes` starting at `offset`, advancing `offset`.
    ///
    /// Rejects truncated sequences, overlong (>10-byte) sequences, and 10th-byte overflow (`> 0x01`).
    @inlinable @inline(__always)
    public static func decode64(from bytes: borrowing Span<UInt8>, at offset: inout Int) throws(ProtoError) -> UInt64 {
        let count = bytes.count
        var pos = offset
        guard pos < count else { throw .truncated }

        // Hot path 1: single-byte varint (values 0...127 cover >80% of tags, enums, lengths, bools)
        let b0 = bytes[pos]
        if b0 < 0x80 {
            offset = pos &+ 1
            return UInt64(b0)
        }

        // Hot path 2: two-byte varint (values 128...16383)
        pos &+= 1
        guard pos < count else { throw .truncated }
        let b1 = bytes[pos]
        var result = UInt64(b0 & 0x7F) | (UInt64(b1 & 0x7F) &<< 7)
        if b1 < 0x80 {
            offset = pos &+ 1
            return result
        }

        // General path: bytes 2...9
        var shift: UInt64 = 14
        pos &+= 1
        while pos < count {
            let b = bytes[pos]
            pos &+= 1
            if shift == 63 {
                // 10th byte: only bit 0 is valid for UInt64; continuation bit must be 0
                guard b <= 0x01 else { throw .malformedVarint }
                result |= UInt64(b) &<< 63
                offset = pos
                return result
            }
            result |= UInt64(b & 0x7F) &<< shift
            if b < 0x80 {
                offset = pos
                return result
            }
            shift &+= 7
        }
        throw .truncated
    }

    /// Decodes a 32-bit unsigned varint (truncating per Protobuf spec for sign-extended negative `int32`s).
    @inlinable @inline(__always)
    public static func decode32(from bytes: borrowing Span<UInt8>, at offset: inout Int) throws(ProtoError) -> UInt32 {
        UInt32(truncatingIfNeeded: try decode64(from: bytes, at: &offset))
    }

    // MARK: Stack & OutputSpan Encoding

    /// Encodes `value` into a stack-allocated `InlineArray<10, UInt8>`, returning the byte count written (`1...10`).
    @inlinable @inline(__always)
    public static func encodeToInline(_ value: UInt64, into buffer: inout InlineArray<10, UInt8>) -> Int {
        var v = value
        var i = 0
        while v >= 0x80 {
            buffer[i] = UInt8(truncatingIfNeeded: v) | 0x80
            v &>>= 7
            i &+= 1
        }
        buffer[i] = UInt8(truncatingIfNeeded: v)
        return i &+ 1
    }

    /// Writes `value` as a Base-128 varint directly into an `OutputSpan<UInt8>`.
    @inlinable @inline(__always)
    public static func encode(_ value: UInt64, into out: inout OutputSpan<UInt8>) throws(ProtoError) {
        var v = value
        while v >= 0x80 {
            guard out.count < out.capacity else { throw .bufferOverflow }
            out.append(UInt8(truncatingIfNeeded: v) | 0x80)
            v &>>= 7
        }
        guard out.count < out.capacity else { throw .bufferOverflow }
        out.append(UInt8(truncatingIfNeeded: v))
    }

    // MARK: NEON SIMDKit Packed-Varint Scanning & Batch Decoding

    /// Counts the exact number of varint elements inside a packed repeated byte span,
    /// processing 16 bytes per iteration via `SIMDKit`'s `RawSpan.countBytes`.
    ///
    /// Every byte whose MSB (`0x80`) is `0` terminates exactly one varint.
    @inline(__always)
    public static func countPackedElements(_ bytes: borrowing Span<UInt8>) -> Int {
        bytes.bytes.countBytes { $0 .< 0x80 }
    }

    /// Decodes a packed repeated `uint32`/`int32`/`enum` payload using 16-wide `SIMDKit` fast paths:
    /// - `nibbles == 0`: 16 consecutive 1-byte varints widened via `vmovl_u8` + `vmovl_u16` and vector-stored
    /// - `nibbles == 0x0F0F_0F0F_0F0F_0F0F`: 8 consecutive 2-byte varints deinterleaved via `vuzp1_u8`/`vuzp2_u8`,
    ///   widened via `vmovl_u8` + `vmovl_u16`, and vector-stored with ZERO scalar loops and ZERO `Array.append`
    public static func decodePackedUInt32(_ bytes: borrowing Span<UInt8>, into out: inout [UInt32]) throws(ProtoError) {
        let n = bytes.count
        guard n > 0 else { return }
        let expected = countPackedElements(bytes)
        guard expected > 0 else {
            var p = 0
            _ = try decode32(from: bytes, at: &p)
            return
        }

        let startCount = out.count
        if startCount == 0 {
            out = [UInt32](repeating: 0, count: expected)
        } else {
            out.reserveCapacity(startCount &+ expected)
            for _ in 0..<expected { out.append(0) }
        }

        let raw = bytes.bytes
        var pos = 0
        var writePos = startCount

        do {
            var ms = out.mutableSpan
            var rawOut = ms.mutableBytes

            while pos &+ 16 <= n {
                let v = raw.load(fromByteOffset: pos, as: SIMD16<UInt8>.self)
                let nib = (v .>= 0x80).nibbles
                if nib == 0 {
                    // Fast path 1: 16 × 1-byte varints via pure NEON vmovl_u8 -> vmovl_u16 -> 4× 128-bit vector stores!
                    let w = v.widened
                    let lo32 = w.lowHalf.widened
                    let hi32 = w.highHalf.widened
                    rawOut.storeBytes(of: lo32.lowHalf, toByteOffset: writePos &* 4, as: SIMD4<UInt32>.self)
                    rawOut.storeBytes(of: lo32.highHalf, toByteOffset: (writePos &+ 4) &* 4, as: SIMD4<UInt32>.self)
                    rawOut.storeBytes(of: hi32.lowHalf, toByteOffset: (writePos &+ 8) &* 4, as: SIMD4<UInt32>.self)
                    rawOut.storeBytes(of: hi32.highHalf, toByteOffset: (writePos &+ 12) &* 4, as: SIMD4<UInt32>.self)
                    writePos &+= 16
                    pos &+= 16
                    continue
                }
                if nib == 0x0F0F_0F0F_0F0F_0F0F {
                    // Fast path 2: 8 × 2-byte varints via NEON vuzp1/vuzp2 -> vmovl_u8 -> vmovl_u16 -> 2× 128-bit vector stores!
                    let (even, odd) = v.deinterleaved()
                    let combined32 = ((even & 0x7F).widened | (odd.widened &<< 7)).widened
                    rawOut.storeBytes(of: combined32.lowHalf, toByteOffset: writePos &* 4, as: SIMD4<UInt32>.self)
                    rawOut.storeBytes(of: combined32.highHalf, toByteOffset: (writePos &+ 4) &* 4, as: SIMD4<UInt32>.self)
                    writePos &+= 8
                    pos &+= 16
                    continue
                }
                // Mixed multi-byte window
                let target = min(pos &+ 16, n)
                while pos < target {
                    let val = try decode32(from: bytes, at: &pos)
                    rawOut.storeBytes(of: val, toByteOffset: writePos &* 4, as: UInt32.self)
                    writePos &+= 1
                }
            }
            while pos < n {
                let val = try decode32(from: bytes, at: &pos)
                rawOut.storeBytes(of: val, toByteOffset: writePos &* 4, as: UInt32.self)
                writePos &+= 1
            }
        } catch {
            out.removeLast(out.count &- startCount)
            throw error
        }
    }

    /// Decodes a packed repeated `uint64`/`int64` payload using 16-wide `SIMDKit` `deinterleaved()` + `widened()` fast paths.
    public static func decodePackedUInt64(_ bytes: borrowing Span<UInt8>, into out: inout [UInt64]) throws(ProtoError) {
        let n = bytes.count
        guard n > 0 else { return }
        let expected = countPackedElements(bytes)
        guard expected > 0 else {
            var p = 0
            _ = try decode64(from: bytes, at: &p)
            return
        }

        let startCount = out.count
        if startCount == 0 {
            out = [UInt64](repeating: 0, count: expected)
        } else {
            out.reserveCapacity(startCount &+ expected)
            for _ in 0..<expected { out.append(0) }
        }

        let raw = bytes.bytes
        var pos = 0
        var writePos = startCount

        do {
            var ms = out.mutableSpan
            var rawOut = ms.mutableBytes

            while pos &+ 16 <= n {
                let v = raw.load(fromByteOffset: pos, as: SIMD16<UInt8>.self)
                let nib = (v .>= 0x80).nibbles
                if nib == 0 {
                    let w = v.widened
                    let w0 = w.lowHalf
                    let w1 = w.highHalf
                    for lane in 0..<8 {
                        rawOut.storeBytes(of: UInt64(w0[lane]), toByteOffset: (writePos &+ lane) &* 8, as: UInt64.self)
                    }
                    for lane in 0..<8 {
                        rawOut.storeBytes(of: UInt64(w1[lane]), toByteOffset: (writePos &+ 8 &+ lane) &* 8, as: UInt64.self)
                    }
                    writePos &+= 16
                    pos &+= 16
                    continue
                }
                if nib == 0x0F0F_0F0F_0F0F_0F0F {
                    let (even, odd) = v.deinterleaved()
                    let combined16 = (even & 0x7F).widened | (odd.widened &<< 7)
                    for lane in 0..<8 {
                        rawOut.storeBytes(of: UInt64(combined16[lane]), toByteOffset: (writePos &+ lane) &* 8, as: UInt64.self)
                    }
                    writePos &+= 8
                    pos &+= 16
                    continue
                }
                let target = min(pos &+ 16, n)
                while pos < target {
                    let val = try decode64(from: bytes, at: &pos)
                    rawOut.storeBytes(of: val, toByteOffset: writePos &* 8, as: UInt64.self)
                    writePos &+= 1
                }
            }
            while pos < n {
                let val = try decode64(from: bytes, at: &pos)
                rawOut.storeBytes(of: val, toByteOffset: writePos &* 8, as: UInt64.self)
                writePos &+= 1
            }
        } catch {
            out.removeLast(out.count &- startCount)
            throw error
        }
    }

    /// Decodes a packed repeated `sint32` payload with SIMD 1-byte acceleration and ZigZag decoding.
    public static func decodePackedSInt32(_ bytes: borrowing Span<UInt8>, into out: inout [Int32]) throws(ProtoError) {
        let expected = countPackedElements(bytes)
        out.reserveCapacity(out.count &+ expected)
        let raw = bytes.bytes
        let n = bytes.count
        var pos = 0

        while pos &+ 16 <= n {
            let v = raw.load(fromByteOffset: pos, as: SIMD16<UInt8>.self)
            if v.highBitMask == 0 {
                for lane in 0..<16 {
                    out.append(ZigZag.decode(UInt32(v[lane])))
                }
                pos &+= 16
                continue
            }
            let target = min(pos &+ 16, n)
            while pos < target {
                out.append(ZigZag.decode(try decode32(from: bytes, at: &pos)))
            }
        }
        while pos < n {
            out.append(ZigZag.decode(try decode32(from: bytes, at: &pos)))
        }
    }

    /// Decodes a packed repeated `sint64` payload with SIMD 1-byte acceleration and ZigZag decoding.
    public static func decodePackedSInt64(_ bytes: borrowing Span<UInt8>, into out: inout [Int64]) throws(ProtoError) {
        let expected = countPackedElements(bytes)
        out.reserveCapacity(out.count &+ expected)
        let raw = bytes.bytes
        let n = bytes.count
        var pos = 0

        while pos &+ 16 <= n {
            let v = raw.load(fromByteOffset: pos, as: SIMD16<UInt8>.self)
            if v.highBitMask == 0 {
                for lane in 0..<16 {
                    out.append(ZigZag.decode(UInt64(v[lane])))
                }
                pos &+= 16
                continue
            }
            let target = min(pos &+ 16, n)
            while pos < target {
                out.append(ZigZag.decode(try decode64(from: bytes, at: &pos)))
            }
        }
        while pos < n {
            out.append(ZigZag.decode(try decode64(from: bytes, at: &pos)))
        }
    }
}
