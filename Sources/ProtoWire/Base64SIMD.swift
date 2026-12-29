// Base64SIMD.swift — High-throughput ARM64 NEON Base64 codec built on SIMDKit's
// `vqtbl1q_u8` (`SIMD16.lanes(at:)`) and `vqtbl4q_u8` (`SIMD64.lanes(at:)`).

import SIMDKit

/// Vectorized RFC 4648 Base64 encoder and validator/decoder powered by `SIMDKit`.
///
/// On Apple Silicon / ARM64:
/// - **Encoding** converts 12 input bytes into 16 Base64 ASCII bytes per iteration using
///   `SIMD16<UInt8>.lanes(at:)` (`vqtbl1q_u8`) byte shuffling and `SIMD64<UInt8>.lanes(at:)`
///   (`vqtbl4q_u8`) 64-entry alphabet lookup in a single hardware table instruction.
/// - **Decoding** validates and unpacks 16 Base64 characters into 12 binary bytes per iteration
///   using parallel range masks and zero-branch classification, rejecting illegal characters.
public enum Base64SIMD {
    /// Full 64-byte standard Base64 alphabet stored directly in a 64-byte SIMD register (`vqtbl4q_u8`).
    private static let standardAlphabet = SIMD64<UInt8>(
        lowHalf: SIMD32<UInt8>(
            lowHalf: SIMD16<UInt8>(65, 66, 67, 68, 69, 70, 71, 72, 73, 74, 75, 76, 77, 78, 79, 80), // A..P
            highHalf: SIMD16<UInt8>(81, 82, 83, 84, 85, 86, 87, 88, 89, 90, 97, 98, 99, 100, 101, 102) // Q..Z, a..f
        ),
        highHalf: SIMD32<UInt8>(
            lowHalf: SIMD16<UInt8>(103, 104, 105, 106, 107, 108, 109, 110, 111, 112, 113, 114, 115, 116, 117, 118), // g..v
            highHalf: SIMD16<UInt8>(119, 120, 121, 122, 48, 49, 50, 51, 52, 53, 54, 55, 56, 57, 43, 47) // w..z, 0..9, +, /
        )
    )

    /// Exact Base64 encoded length (with `=` padding) for `byteCount` binary bytes.
    @inlinable @inline(__always)
    public static func encodedLength(for byteCount: Int) -> Int {
        ((byteCount &+ 2) / 3) &* 4
    }

    /// Encodes `input` into RFC 4648 standard Base64 bytes using NEON `vqtbl1q_u8` + `vqtbl4q_u8`.
    public static func encode(_ input: borrowing Span<UInt8>) -> [UInt8] {
        let outLen = encodedLength(for: input.count)
        guard outLen > 0 else { return [] }
        var out = [UInt8](repeating: 0, count: outLen)
        var ms = out.mutableSpan
        encodeInto(input, destination: &ms)
        return out
    }

    /// Encodes `input` directly into a caller-provided `MutableSpan<UInt8>` of size `>= encodedLength(for: input.count)`.
    public static func encodeInto(_ input: borrowing Span<UInt8>, destination out: inout MutableSpan<UInt8>) {
        let n = input.count
        guard n > 0 else { return }
        let rawIn = input.bytes
        var rawOut = out.mutableBytes

        // Single NEON vqtbl1q_u8 maps 4 × 3-byte groups into 8 × 16-bit big-endian pairs:
        // even UInt16 = (b0 << 8) | b1, odd UInt16 = (b1 << 8) | b2.
        // Then ONE right-shift + ONE left-shift + ONE OR extracts all 16 6-bit indices (zero `bsl`!).
        let shuf = SIMD16<UInt8>(1, 0, 2, 1, 4, 3, 5, 4, 7, 6, 8, 7, 10, 9, 11, 10)
        let rShift = SIMD8<UInt16>(10, 6, 10, 6, 10, 6, 10, 6)
        let lShift = SIMD8<UInt16>(4, 8, 4, 8, 4, 8, 4, 8)
        let loMask = SIMD8<UInt16>(repeating: 0x003F)
        let hiMask = SIMD8<UInt16>(repeating: 0x3F00)
        let alpha = standardAlphabet

        var inPos = 0
        var outPos = 0

        // 2× unrolled main loop: 24 input bytes -> 32 Base64 ASCII bytes per iteration (saturates Apple Silicon NEON pipes!)
        while inPos &+ 28 <= n {
            let c0 = rawIn.load(fromByteOffset: inPos, as: SIMD16<UInt8>.self)
            let c1 = rawIn.load(fromByteOffset: inPos &+ 12, as: SIMD16<UInt8>.self)

            let w0 = c0.lanes(at: shuf).uint16s
            let w1 = c1.lanes(at: shuf).uint16s
            let idx0 = (((w0 &>> rShift) & loMask) | ((w0 &<< lShift) & hiMask)).bytes
            let idx1 = (((w1 &>> rShift) & loMask) | ((w1 &<< lShift) & hiMask)).bytes

            rawOut.storeBytes(of: alpha.lanes(at: idx0), toByteOffset: outPos, as: SIMD16<UInt8>.self)
            rawOut.storeBytes(of: alpha.lanes(at: idx1), toByteOffset: outPos &+ 16, as: SIMD16<UInt8>.self)
            inPos &+= 24
            outPos &+= 32
        }

        // Single-block 12 -> 16 loop
        while inPos &+ 16 <= n {
            let c = rawIn.load(fromByteOffset: inPos, as: SIMD16<UInt8>.self)
            let w = c.lanes(at: shuf).uint16s
            let idx = (((w &>> rShift) & loMask) | ((w &<< lShift) & hiMask)).bytes
            rawOut.storeBytes(of: alpha.lanes(at: idx), toByteOffset: outPos, as: SIMD16<UInt8>.self)
            inPos &+= 12
            outPos &+= 16
        }

        // Scalar tail for remaining < 16 bytes
        while inPos &+ 3 <= n {
            let b0 = input[inPos]
            let b1 = input[inPos &+ 1]
            let b2 = input[inPos &+ 2]
            out[outPos] = alpha[Int(b0 &>> 2)]
            out[outPos &+ 1] = alpha[Int(((b0 & 0x03) &<< 4) | (b1 &>> 4))]
            out[outPos &+ 2] = alpha[Int(((b1 & 0x0F) &<< 2) | (b2 &>> 6))]
            out[outPos &+ 3] = alpha[Int(b2 & 0x3F)]
            inPos &+= 3
            outPos &+= 4
        }

        let rem = n &- inPos
        if rem == 1 {
            let b0 = input[inPos]
            out[outPos] = alpha[Int(b0 &>> 2)]
            out[outPos &+ 1] = alpha[Int((b0 & 0x03) &<< 4)]
            out[outPos &+ 2] = 0x3D // '='
            out[outPos &+ 3] = 0x3D
        } else if rem == 2 {
            let b0 = input[inPos]
            let b1 = input[inPos &+ 1]
            out[outPos] = alpha[Int(b0 &>> 2)]
            out[outPos &+ 1] = alpha[Int(((b0 & 0x03) &<< 4) | (b1 &>> 4))]
            out[outPos &+ 2] = alpha[Int((b1 & 0x0F) &<< 2)]
            out[outPos &+ 3] = 0x3D
        }
    }

    /// Decodes standard or URL-safe Base64 ASCII bytes using 16-wide SIMD validation and unpacking.
    ///
    /// Rejects any invalid character or illegal trailing length with ``ProtoError/invalidBase64``.
    public static func decode(_ input: borrowing Span<UInt8>) throws(ProtoError) -> [UInt8] {
        var len = input.count
        if len == 0 { return [] }
        // Trim up to 2 trailing '=' padding chars (Proto3 JSON accepts padded or unpadded Base64)
        var pad = 0
        while pad < 2 && len > 0 && input[len &- 1] == 0x3D {
            len &-= 1
            pad &+= 1
        }
        guard (len & 3) != 1 else { throw .invalidBase64 }

        let outLen = (len / 4) &* 3 &+ ((len & 3) == 3 ? 2 : ((len & 3) == 2 ? 1 : 0))
        var out = [UInt8](repeating: 0, count: outLen)
        let rawIn = input.bytes
        var outMS = out.mutableSpan
        var rawOut = outMS.mutableBytes
        var inPos = 0
        var outPos = 0

        // Dual-vqtbl4q_u8 decode LUTs covering ALL 256 byte values in 6 NEON instructions!
        // Each entry stores `sextet + 1` (1...64), or `0` for invalid bytes.
        // For c in 0x00..0x3F: lut0 looks up, lut1(c &- 0x40) >= 64 -> 0.
        // For c in 0x40..0x7F: lut0 >= 64 -> 0, lut1(c &- 0x40) looks up.
        // For c in 0x80..0xFF: both >= 64 -> 0!
        let lut0 = SIMD64<UInt8>(
            lowHalf: SIMD32<UInt8>(repeating: 0),
            highHalf: SIMD32<UInt8>(
                lowHalf: SIMD16<UInt8>(0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 63, 0, 63, 0, 64),       // 0x20..0x2F ('+','-','/')
                highHalf: SIMD16<UInt8>(53, 54, 55, 56, 57, 58, 59, 60, 61, 62, 0, 0, 0, 0, 0, 0) // 0x30..0x3F ('0'..'9')
            )
        )
        let lut1 = SIMD64<UInt8>(
            lowHalf: SIMD32<UInt8>(
                lowHalf: SIMD16<UInt8>(0, 1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11, 12, 13, 14, 15),       // 0x40..0x4F ('A'..'O')
                highHalf: SIMD16<UInt8>(16, 17, 18, 19, 20, 21, 22, 23, 24, 25, 26, 0, 0, 0, 0, 64) // 0x50..0x5F ('P'..'Z','_')
            ),
            highHalf: SIMD32<UInt8>(
                lowHalf: SIMD16<UInt8>(0, 27, 28, 29, 30, 31, 32, 33, 34, 35, 36, 37, 38, 39, 40, 41), // 0x60..0x6F ('a'..'o')
                highHalf: SIMD16<UInt8>(42, 43, 44, 45, 46, 47, 48, 49, 50, 51, 52, 0, 0, 0, 0, 0)     // 0x70..0x7F ('p'..'z')
            )
        )
        let packA = SIMD16<UInt8>(0, 1, 2, 4, 5, 6, 8, 9, 10, 12, 13, 14, 16, 16, 16, 16)
        let packB = SIMD16<UInt8>(1, 2, 3, 5, 6, 7, 9, 10, 11, 13, 14, 15, 16, 16, 16, 16)
        let dm0 = SIMD16<UInt8>(0xFF, 0, 0, 0xFF, 0, 0, 0xFF, 0, 0, 0xFF, 0, 0, 0, 0, 0, 0)
        let dm1 = SIMD16<UInt8>(0, 0xFF, 0, 0, 0xFF, 0, 0, 0xFF, 0, 0, 0xFF, 0, 0, 0, 0, 0)

        // 16 ASCII -> 12 binary bytes: 2× vqtbl4q_u8 lookup + 1-instruction uminv validation + pure-SIMD packing!
        while inPos &+ 16 <= len {
            let c = rawIn.load(fromByteOffset: inPos, as: SIMD16<UInt8>.self)
            let mapped = lut0.lanes(at: c) | lut1.lanes(at: c &- 0x40)
            if mapped.min() == 0 { throw .invalidBase64 }
            let sextets = mapped &- 1

            let sA = sextets.lanes(at: packA)
            let sB = sextets.lanes(at: packB)
            let b0 = (sA &<< 2) | (sB &>> 4)
            let b1 = (sA &<< 4) | (sB &>> 2)
            let b2 = (sA &<< 6) | sB
            let packed = b0.or(b1.or(b2, mask: dm1), mask: dm0)

            rawOut.storeBytes(of: packed.lowHalf, toByteOffset: outPos, as: SIMD8<UInt8>.self)
            rawOut.storeBytes(of: packed.highHalf.lowHalf, toByteOffset: outPos &+ 8, as: SIMD4<UInt8>.self)
            inPos &+= 16
            outPos &+= 12
        }

        // Scalar tail
        @inline(__always)
        func decodeChar(_ b: UInt8) throws(ProtoError) -> UInt8 {
            if b >= 0x41 && b <= 0x5A { return b &- 65 }
            if b >= 0x61 && b <= 0x7A { return b &- 71 }
            if b >= 0x30 && b <= 0x39 { return b &+ 4 }
            if b == 0x2B || b == 0x2D { return 62 }
            if b == 0x2F || b == 0x5F { return 63 }
            throw .invalidBase64
        }

        while inPos &+ 4 <= len {
            let s0 = try decodeChar(input[inPos])
            let s1 = try decodeChar(input[inPos &+ 1])
            let s2 = try decodeChar(input[inPos &+ 2])
            let s3 = try decodeChar(input[inPos &+ 3])
            rawOut.storeBytes(of: (s0 &<< 2) | (s1 &>> 4), toByteOffset: outPos, as: UInt8.self)
            rawOut.storeBytes(of: (s1 &<< 4) | (s2 &>> 2), toByteOffset: outPos &+ 1, as: UInt8.self)
            rawOut.storeBytes(of: (s2 &<< 6) | s3, toByteOffset: outPos &+ 2, as: UInt8.self)
            inPos &+= 4
            outPos &+= 3
        }

        let rem = len &- inPos
        if rem == 2 {
            let s0 = try decodeChar(input[inPos])
            let s1 = try decodeChar(input[inPos &+ 1])
            rawOut.storeBytes(of: (s0 &<< 2) | (s1 &>> 4), toByteOffset: outPos, as: UInt8.self)
        } else if rem == 3 {
            let s0 = try decodeChar(input[inPos])
            let s1 = try decodeChar(input[inPos &+ 1])
            let s2 = try decodeChar(input[inPos &+ 2])
            rawOut.storeBytes(of: (s0 &<< 2) | (s1 &>> 4), toByteOffset: outPos, as: UInt8.self)
            rawOut.storeBytes(of: (s1 &<< 4) | (s2 &>> 2), toByteOffset: outPos &+ 1, as: UInt8.self)
        }

        return out
    }
}
