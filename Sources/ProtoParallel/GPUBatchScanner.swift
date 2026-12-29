// GPUBatchScanner.swift — GPU-accelerated Protobuf packed-varint parallel decoder and
// parallel GPU Proto3 JSON structural tape parser built strictly on our local
// `GPU` (`GPUScanPipeline` + `GPUCompactPipeline`) primitives — zero direct Metal imports!

public import GPU
import ProtoWire

// MARK: - GPU Parallel Packed-Varint Decoder (Prefix Scan + Stream Compaction + Parallel Decode)

/// Reusable GPU engine that decodes an entire packed Protobuf `repeated uint64` / `uint32`
/// varint buffer simultaneously across thousands of GPU threads!
///
/// Pipeline (built on `swift-gpu`'s composable ``GPUCompactPipeline``):
/// 1. Mark every varint terminator byte (`(b & 0x80) == 0`) in parallel
/// 2. Compact terminator byte indices via ``GPUCompactPipeline`` (prefix scan + scatter)
/// 3. Launch one GPU thread per varint to decode `[prevEnd+1 ... endOffset]` into `UInt64` in parallel!
public struct GPUVarintDecoder<Device: GPUDevice> {
    public let device: Device
    private var compact: GPUCompactPipeline<Device>
    private let markKernel: GPUKernel
    private let decodeKernel: GPUKernel

    private static var varintMSL: String { """
    #include <metal_stdlib>
    using namespace metal;

    struct MarkArgs {
        device const uchar* input;
        device uint* flags;
        uint byteCount;
    };

    kernel void proto_mark_varint_ends(
        constant MarkArgs& args [[buffer(0)]],
        uint gid [[thread_position_in_grid]]
    ) {
        if (gid < args.byteCount) {
            args.flags[gid] = ((args.input[gid] & 0x80u) == 0u) ? 1u : 0u;
        }
    }

    struct DecodeArgs {
        device const uchar* input;
        device const uint* endOffsets;
        device ulong* output;
        uint elementCount;
    };

    kernel void proto_decode_varints_parallel(
        constant DecodeArgs& args [[buffer(0)]],
        uint gid [[thread_position_in_grid]]
    ) {
        if (gid >= args.elementCount) return;
        uint start = (gid == 0u) ? 0u : (args.endOffsets[gid - 1u] + 1u);
        uint end = args.endOffsets[gid];
        ulong val = 0ul;
        uint shift = 0u;
        for (uint i = start; i <= end; i++) {
            uchar b = args.input[i];
            val |= ulong(b & 0x7Fu) << shift;
            shift += 7u;
        }
        args.output[gid] = val;
    }
    """ }

    public init(device: Device) throws(GPUError) {
        self.device = device
        self.compact = try GPUCompactPipeline(device: device)
        self.markKernel = try device.makeKernel(source: Self.varintMSL, function: "proto_mark_varint_ends")
        self.decodeKernel = try device.makeKernel(source: Self.varintMSL, function: "proto_decode_varints_parallel")
    }

    /// Decodes all packed `UInt64` varints in `bytes` in parallel on `device` in just **2 GPU submits**:
    /// - Submit 1: `mark` + 4×-coarsened workgroup Brent-Kung prefix scan + 4-byte total count
    /// - Submit 2: compacted terminator index scatter + parallel varint decode
    public func decodePackedUInt64(_ bytes: borrowing Span<UInt8>) throws(GPUError) -> [UInt64] {
        let n = bytes.count
        guard n > 0 else { return [] }

        let gpuIn = try device.makeArray(bytes)
        let flags = try device.makeArray(of: UInt32.self, count: n)
        let offsets = try device.makeArray(of: UInt32.self, count: n)
        let totalBuf = try device.makeArray(of: UInt32.self, count: 1)
        var scanTemps: [GPUArray<UInt32>] = []
        defer {
            device.release(gpuIn)
            device.release(flags)
            device.release(offsets)
            device.release(totalBuf)
            for t in scanTemps { device.release(t) }
        }

        // Submit 1 (fused): mark terminators + hierarchical workgroup prefix scan + exact total count!
        let markArgs = GPUArguments(gpuIn.pointer, flags.pointer, UInt32(n))
        let t1 = try device.submit { c throws(GPUError) in
            try c.run(GPUJob(markKernel, count: n, markArgs))
            try compact.recordScanAndTotal(into: &c, flags: flags, offsets: offsets, totalOut: totalBuf, count: n, temps: &scanTemps)
        }
        try device.wait(for: t1)
        let count = Int((try device.values(of: totalBuf))[0])
        guard count > 0 else { return [] }

        let endOffsets = try device.makeArray(of: UInt32.self, count: count)
        let gpuOut = try device.makeArray(of: UInt64.self, count: count)
        defer {
            device.release(endOffsets)
            device.release(gpuOut)
        }

        // Submit 2 (fused): 4×-coarsened scatter + parallel varint decode!
        let decArgs = GPUArguments(gpuIn.pointer, endOffsets.pointer, gpuOut.pointer, UInt32(count))
        let t2 = try device.submit { c throws(GPUError) in
            try compact.recordScatter(into: &c, flags: flags, offsets: offsets, outIndices: endOffsets, count: n)
            try c.run(GPUJob(decodeKernel, count: count, decArgs))
        }
        try device.wait(for: t2)

        return try device.values(of: gpuOut)
    }
}

// MARK: - GPU Proto3 JSON Parallel Structural Tape Engine

/// Structural JSON token kind emitted by ``GPUJSONTapeEngine``.
@frozen
public enum GPUJSONTokenKind: UInt32, Equatable, Hashable, Sendable {
    case unknown = 0
    case objectStart = 1
    case objectEnd = 2
    case arrayStart = 3
    case arrayEnd = 4
    case colon = 5
    case comma = 6
    case string = 7
    case number = 8
    case boolTrue = 9
    case boolFalse = 10
    case null = 11
}

/// Flat structural JSON token emitted by ``GPUJSONTapeEngine`` on the GPU.
@frozen
public struct GPUJSONTapeEntry: Equatable, BitwiseCopyable, Sendable {
    public var start: UInt32
    public var end: UInt32
    public var depth: Int32
    public var kind: UInt32

    public init(start: UInt32 = 0, end: UInt32 = 0, depth: Int32 = 0, kind: UInt32 = 0) {
        self.start = start
        self.end = end
        self.depth = depth
        self.kind = kind
    }

    public var tokenKind: GPUJSONTokenKind { GPUJSONTokenKind(rawValue: kind) ?? .unknown }
}

/// GPU-accelerated structural Proto3 JSON tape parser built on composable workgroup prefix scans.
///
/// Transforms raw UTF-8 JSON bytes into a flat structural ``GPUJSONTapeEntry`` tape entirely on the GPU:
/// 1. **Quote-FSM Associative Monoid Exclusive Prefix Scan** (`Outside=0, Inside=1, Escaped=2`,
///    packed in `SIMD4<UInt32>`) determines string/escape state before every byte simultaneously!
/// 2. **Parallel Boundary Detection + `GPUCompactPipeline`** extracts exact start and end byte offsets
///    of every structural punctuation, string, number, and literal token!
/// 3. **Depth Exclusive Prefix Scan** (`GPUMonoid.sumInt32`) computes nesting depth of every token in parallel!
public struct GPUJSONTapeEngine<Device: GPUDevice> {
    public let device: Device
    private var quoteScan: GPUScanPipeline<Device>
    private var depthScan: GPUScanPipeline<Device>
    private var compact: GPUCompactPipeline<Device>
    private let transitionKernel: GPUKernel
    private let boundariesKernel: GPUKernel
    private let depthDeltaKernel: GPUKernel
    private let assembleTapeKernel: GPUKernel

    /// 3-state associative Quote-FSM transition monoid packed into **1 single `uint`** (`f0 | (f1 << 2) | (f2 << 4)`):
    /// 4× smaller buffers & 4× higher Apple Silicon shared-memory occupancy than `uint4`, with branchless shift composition!
    public static var quoteFSMMonoid: GPUMonoid { GPUMonoid(
        name: "json_quote_fsm_u32",
        mslType: "uint",
        identityExpr: "0x24u",
        combineBody: """
        uint f0 = (b >> ((a & 3u) << 1u)) & 3u;
        uint f1 = (b >> (((a >> 2u) & 3u) << 1u)) & 3u;
        uint f2 = (b >> (((a >> 4u) & 3u) << 1u)) & 3u;
        return f0 | (f1 << 2u) | (f2 << 4u);
        """
    ) }

    private static var jsonTapeMSL: String { """
    #include <metal_stdlib>
    using namespace metal;

    // State encoding: 0 = OUTSIDE, 1 = INSIDE, 2 = ESCAPED; packed as f0 | (f1 << 2) | (f2 << 4).
    struct TransArgs {
        device const uchar* input;
        device uint* transitions;
        uint count;
    };

    kernel void json_quote_transitions(
        constant TransArgs& args [[buffer(0)]],
        uint gid [[thread_position_in_grid]]
    ) {
        if (gid >= args.count) return;
        uchar b = args.input[gid];
        bool isQuote = (b == 34u); // '"'
        bool isSlash = (b == 92u); // '\\'
        uint fromOut = isQuote ? 1u : 0u;
        uint fromIn = isQuote ? 0u : (isSlash ? 2u : 1u);
        // fromEsc is always 1 (1u << 4 == 16u)
        args.transitions[gid] = fromOut | (fromIn << 2u) | 16u;
    }

    inline bool is_punct(uchar b) {
        return b == '{' || b == '}' || b == '[' || b == ']' || b == ':' || b == ',';
    }
    inline bool is_ws(uchar b) {
        return b == ' ' || b == '\\t' || b == '\\n' || b == '\\r';
    }
    inline bool is_delim(uchar b) {
        return is_punct(b) || is_ws(b) || b == '"';
    }

    struct BoundArgs {
        device const uchar* input;
        device const uint* states;
        device uint* startFlags;
        device uint* endFlags;
        uint count;
    };

    kernel void json_token_boundaries(
        constant BoundArgs& args [[buffer(0)]],
        uint gid [[thread_position_in_grid]]
    ) {
        if (gid >= args.count) return;
        uint state = args.states[gid] & 3u; // prefix.from_outside!
        uchar prev = (gid > 0u) ? args.input[gid - 1u] : (uchar)' ';
        uchar cur = args.input[gid];
        uchar next = (gid + 1u < args.count) ? args.input[gid + 1u] : (uchar)' ';

        bool outside = (state == 0u);
        bool punct = outside && is_punct(cur);
        bool strStart = outside && (cur == '"');
        bool strEnd = (state == 1u) && (cur == '"');
        bool prim = outside && !is_delim(cur);

        args.startFlags[gid] = (punct || strStart || (prim && is_delim(prev))) ? 1u : 0u;
        args.endFlags[gid] = (punct || strEnd || (prim && is_delim(next))) ? 1u : 0u;
    }

    struct DepthArgs {
        device const uchar* input;
        device const uint* starts;
        device int* deltas;
        uint tokenCount;
    };

    kernel void json_depth_deltas(
        constant DepthArgs& args [[buffer(0)]],
        uint gid [[thread_position_in_grid]]
    ) {
        if (gid >= args.tokenCount) return;
        uchar b = args.input[args.starts[gid]];
        args.deltas[gid] = (b == '{' || b == '[') ? 1 : ((b == '}' || b == ']') ? -1 : 0);
    }

    struct AssembleArgs {
        device const uchar* input;
        device const uint* starts;
        device const uint* ends;
        device const int* depths;
        device uint4* tape;
        uint tokenCount;
        uint endCount;
    };

    kernel void json_assemble_tape(
        constant AssembleArgs& args [[buffer(0)]],
        uint gid [[thread_position_in_grid]]
    ) {
        if (gid >= args.tokenCount) return;
        uint s = args.starts[gid];
        uint e = (gid < args.endCount) ? args.ends[gid] : 0xFFFFFFFFu;
        uchar b = args.input[s];
        uint k = 0u;
        if (b == '{') k = 1u;
        else if (b == '}') k = 2u;
        else if (b == '[') k = 3u;
        else if (b == ']') k = 4u;
        else if (b == ':') k = 5u;
        else if (b == ',') k = 6u;
        else if (b == '"') k = 7u;
        else if (b == '-' || (b >= '0' && b <= '9')) k = 8u;
        else if (b == 't') k = 9u;
        else if (b == 'f') k = 10u;
        else if (b == 'n') k = 11u;
        args.tape[gid] = uint4(s, e, as_type<uint>(args.depths[gid]), k);
    }
    """ }

    public init(device: Device) throws(GPUError) {
        self.device = device
        self.quoteScan = try GPUScanPipeline(device: device, monoid: Self.quoteFSMMonoid)
        self.depthScan = try GPUScanPipeline(device: device, monoid: .sumInt32)
        self.compact = try GPUCompactPipeline(device: device)
        self.transitionKernel = try device.makeKernel(source: Self.jsonTapeMSL, function: "json_quote_transitions")
        self.boundariesKernel = try device.makeKernel(source: Self.jsonTapeMSL, function: "json_token_boundaries")
        self.depthDeltaKernel = try device.makeKernel(source: Self.jsonTapeMSL, function: "json_depth_deltas")
        self.assembleTapeKernel = try device.makeKernel(source: Self.jsonTapeMSL, function: "json_assemble_tape")
    }

    /// Parses UTF-8 JSON bytes into a flat structural ``GPUJSONTapeEntry`` tape entirely on `device`
    /// in just **2 fused GPU submits** (down from 7!):
    /// - Submit 1: quote transitions -> 4×-coarsened workgroup Quote-FSM scan -> token boundaries ->
    ///   start & end flag prefix scans + 4-byte counts
    /// - Submit 2: start & end index scatter -> depth deltas -> workgroup Int32 depth scan -> tape assembly
    public func parseTape(_ jsonBytes: borrowing Span<UInt8>) throws(GPUError) -> [GPUJSONTapeEntry] {
        let n = jsonBytes.count
        guard n > 0 else { return [] }

        let gpuIn = try device.makeArray(jsonBytes)
        let trans = try device.makeArray(of: UInt32.self, count: n)
        let states = try device.makeArray(of: UInt32.self, count: n)
        let startFlags = try device.makeArray(of: UInt32.self, count: n)
        let endFlags = try device.makeArray(of: UInt32.self, count: n)
        let startOffsets = try device.makeArray(of: UInt32.self, count: n)
        let endOffsets = try device.makeArray(of: UInt32.self, count: n)
        let startTotalBuf = try device.makeArray(of: UInt32.self, count: 1)
        let endTotalBuf = try device.makeArray(of: UInt32.self, count: 1)
        var quoteTemps: [GPUArray<UInt32>] = []
        var startScanTemps: [GPUArray<UInt32>] = []
        var endScanTemps: [GPUArray<UInt32>] = []
        defer {
            device.release(gpuIn)
            device.release(startFlags)
            device.release(endFlags)
            device.release(startOffsets)
            device.release(endOffsets)
        }

        // Submit 1 (fused): Quote-FSM scan + boundaries + start/end index scans + totals!
        let tArgs = GPUArguments(gpuIn.pointer, trans.pointer, UInt32(n))
        let bArgs = GPUArguments(gpuIn.pointer, states.pointer, startFlags.pointer, endFlags.pointer, UInt32(n))
        let t1 = try device.submit { c throws(GPUError) in
            try c.run(GPUJob(transitionKernel, count: n, tArgs))
            try quoteScan.recordScan(into: &c, input: trans, output: states, count: n, exclusive: true, temps: &quoteTemps)
            try c.run(GPUJob(boundariesKernel, count: n, bArgs))
            try compact.recordScanAndTotal(into: &c, flags: startFlags, offsets: startOffsets, totalOut: startTotalBuf, count: n, temps: &startScanTemps)
            try compact.recordScanAndTotal(into: &c, flags: endFlags, offsets: endOffsets, totalOut: endTotalBuf, count: n, temps: &endScanTemps)
        }
        try device.wait(for: t1)

        let startCount = Int((try device.values(of: startTotalBuf))[0])
        let endCount = Int((try device.values(of: endTotalBuf))[0])

        // Release Submit-1-only intermediates immediately to minimize peak GPU memory!
        device.release(trans)
        device.release(states)
        device.release(startTotalBuf)
        device.release(endTotalBuf)
        for t in quoteTemps { device.release(t) }
        for t in startScanTemps { device.release(t) }
        for t in endScanTemps { device.release(t) }

        guard startCount > 0 else { return [] }

        let starts = try device.makeArray(of: UInt32.self, count: startCount)
        let ends = try device.makeArray(of: UInt32.self, count: max(1, endCount))
        let deltas = try device.makeArray(of: Int32.self, count: startCount)
        let depths = try device.makeArray(of: Int32.self, count: startCount)
        let tape = try device.makeArray(of: SIMD4<UInt32>.self, count: startCount)
        var depthTemps: [GPUArray<Int32>] = []
        defer {
            device.release(starts)
            device.release(ends)
            device.release(deltas)
            device.release(depths)
            device.release(tape)
            for t in depthTemps { device.release(t) }
        }

        // Submit 2 (fused): scatter starts & ends + depth deltas + workgroup depth scan + tape assembly!
        let dArgs = GPUArguments(gpuIn.pointer, starts.pointer, deltas.pointer, UInt32(startCount))
        let aArgs = GPUArguments(
            gpuIn.pointer, starts.pointer, ends.pointer,
            depths.pointer, tape.pointer, UInt32(startCount), UInt32(endCount)
        )
        let t2 = try device.submit { c throws(GPUError) in
            try compact.recordScatter(into: &c, flags: startFlags, offsets: startOffsets, outIndices: starts, count: n)
            if endCount > 0 {
                try compact.recordScatter(into: &c, flags: endFlags, offsets: endOffsets, outIndices: ends, count: n)
            }
            try c.run(GPUJob(depthDeltaKernel, count: startCount, dArgs))
            try depthScan.recordScan(into: &c, input: deltas, output: depths, count: startCount, exclusive: true, temps: &depthTemps)
            try c.run(GPUJob(assembleTapeKernel, count: startCount, aArgs))
        }
        try device.wait(for: t2)

        let rawTape = try device.values(of: tape, repeating: SIMD4<UInt32>.zero)
        var out: [GPUJSONTapeEntry] = []
        out.reserveCapacity(rawTape.count)
        for v in rawTape {
            out.append(GPUJSONTapeEntry(start: v.x, end: v.y, depth: Int32(bitPattern: v.z), kind: v.w))
        }
        return out
    }
}

// MARK: - Reusable Pre-Compiled Adaptive CPU/GPU Packed Float Column Pipeline

/// Pre-compiled adaptive CPU/GPU packed float column scaler: dispatches small columns (`< 64 KB`)
/// to 4-wide NEON `SIMD4<Float>` and large columns (`>= 64 KB`) to `some GPUDevice` with zero per-call shader compilation.
public struct GPUFloatScaler<Device: GPUDevice> {
    public static var gpuDispatchThresholdBytes: Int { 64 * 1024 }

    public let device: Device
    private let kernel: GPUKernel

    private static var msl: String { """
    #include <metal_stdlib>
    using namespace metal;

    struct Arguments {
        device const float* input;
        device float* output;
        uint count;
        float scale;
    };

    kernel void proto_scale_floats(
        constant Arguments& args [[buffer(0)]],
        uint gid [[thread_position_in_grid]]
    ) {
        uint base = gid * 4u;
        if (base + 3u < args.count) {
            float4 v = float4(args.input[base], args.input[base + 1u], args.input[base + 2u], args.input[base + 3u]);
            v *= args.scale;
            args.output[base] = v.x;
            args.output[base + 1u] = v.y;
            args.output[base + 2u] = v.z;
            args.output[base + 3u] = v.w;
        } else {
            for (uint i = base; i < args.count; i++) {
                args.output[i] = args.input[i] * args.scale;
            }
        }
    }
    """ }

    public init(device: Device) throws(GPUError) {
        self.device = device
        self.kernel = try device.makeKernel(source: Self.msl, function: "proto_scale_floats")
    }

    public func scale(_ values: borrowing Span<Float>, by scale: Float) throws(GPUError) -> [Float] {
        let n = values.count
        guard n > 0 else { return [] }
        if n &* 4 < Self.gpuDispatchThresholdBytes {
            var out = [Float](repeating: 0, count: n)
            let rawIn = values.bytes
            var ms = out.mutableSpan
            var rawOut = ms.mutableBytes
            let sv = SIMD4<Float>(repeating: scale)
            var i = 0
            while i &+ 4 <= n {
                let v = rawIn.load(fromByteOffset: i &* 4, as: SIMD4<Float>.self) * sv
                rawOut.storeBytes(of: v, toByteOffset: i &* 4, as: SIMD4<Float>.self)
                i &+= 4
            }
            while i < n {
                rawOut.storeBytes(of: values[i] * scale, toByteOffset: i &* 4, as: Float.self)
                i &+= 1
            }
            return out
        }
        let gpuIn = try device.makeArray(values)
        let gpuOut = try device.makeArray(of: Float.self, count: n)
        defer {
            device.release(gpuIn)
            device.release(gpuOut)
        }
        let args = GPUArguments(gpuIn.pointer, gpuOut.pointer, UInt32(n), scale)
        let ticket = try device.submit { c throws(GPUError) in
            try c.run(GPUJob(kernel, count: (n &+ 3) / 4, args))
        }
        try device.wait(for: ticket)
        return try device.values(of: gpuOut, repeating: Float(0))
    }
}
