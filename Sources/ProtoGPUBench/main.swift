// ProtoGPUBench/main.swift — Real Apple Silicon Metal GPU verification & benchmark suite
// exercising our upgraded `swift-gpu` (`GPUScanPipeline`, `GPUCompactPipeline`) +
// `ProtoParallel` (`GPUVarintDecoder`, `GPUJSONTapeEngine`, `ProtoGPUScanner`) on live Metal hardware!

import Executors
import GPU
import GPUMetal
import MatrixKit
import Parallel
import ProtoParallel
import ProtoRuntime
import ProtoWire

private func expect(_ condition: Bool, _ msg: String) {
    if !condition {
        print("FAIL: \(msg)")
        preconditionFailure(msg)
    }
}

private func fmt2(_ v: Double) -> String {
    let hundredths = Int((v * 100.0).rounded())
    let whole = hundredths / 100
    let frac = abs(hundredths % 100)
    return "\(whole).\(frac < 10 ? "0" : "")\(frac)"
}

do {
    let gpu = try MetalDevice()
    print("=== Live Apple Silicon Metal GPU Verification (swift-gpu + swift-proto) ===")

    // 1. Verify GPUScanPipeline (4× coarsened 256-thread workgroup Brent-Kung scan: 1,024 elems/group!)
    let sumScan = try GPUScanPipeline(device: gpu, monoid: .sumUInt32)

    // 1a. Non-power-of-two edge case (1,023, 1,025, 65,536, and 1,048,576 elements!)
    for edgeCount in [17, 1023, 1024, 1025, 3000] {
        let inp = [UInt32](repeating: 1, count: edgeCount)
        let gIn = try gpu.makeArray(inp.span)
        let gOut = try gpu.makeArray(of: UInt32.self, count: edgeCount)
        try sumScan.scan(input: gIn, output: gOut, count: edgeCount, exclusive: true)
        let res = try gpu.values(of: gOut)
        gpu.release(gIn); gpu.release(gOut)
        expect(res[0] == 0 && res[edgeCount - 1] == UInt32(edgeCount - 1), "GPUScanPipeline edgeCount=\(edgeCount) exact")
    }

    let nScan = 65_536
    let scanInput = [UInt32](repeating: 1, count: nScan)
    let gpuIn = try gpu.makeArray(scanInput.span)
    let gpuOut = try gpu.makeArray(of: UInt32.self, count: nScan)
    try sumScan.scan(input: gpuIn, output: gpuOut, count: nScan, exclusive: true) // warm up
    let tScan0 = Executors.monotonicNanoseconds
    try sumScan.scan(input: gpuIn, output: gpuOut, count: nScan, exclusive: true)
    let tScan1 = Executors.monotonicNanoseconds
    let scanResult = try gpu.values(of: gpuOut)
    gpu.release(gpuIn); gpu.release(gpuOut)
    expect(scanResult.count == nScan && scanResult[0] == 0 && scanResult[nScan - 1] == UInt32(nScan - 1), "GPUScanPipeline 65K exact")
    let scanMs = Double(tScan1 &- tScan0) * 1e-6
    print("PASS: GPUScanPipeline (65,536 UInt32 Brent-Kung 4× scan in \(fmt2(scanMs)) ms)")

    let nScan1M = 1_048_576
    let scan1MIn = try gpu.makeArray([UInt32](repeating: 1, count: nScan1M).span)
    let scan1MOut = try gpu.makeArray(of: UInt32.self, count: nScan1M)
    let t1M0 = Executors.monotonicNanoseconds
    try sumScan.scan(input: scan1MIn, output: scan1MOut, count: nScan1M, exclusive: true)
    let t1M1 = Executors.monotonicNanoseconds
    let res1M = try gpu.values(of: scan1MOut)
    gpu.release(scan1MIn); gpu.release(scan1MOut)
    expect(res1M[0] == 0 && res1M[nScan1M - 1] == UInt32(nScan1M - 1), "GPUScanPipeline 1M exact")
    let scan1MMs = Double(t1M1 &- t1M0) * 1e-6
    let scan1MGBs = fmt2((Double(nScan1M * 4) / (1024.0 * 1024.0 * 1024.0)) / (scan1MMs * 1e-3))
    print("PASS: GPUScanPipeline (1,048,576 UInt32 Brent-Kung 4× scan in \(fmt2(scan1MMs)) ms -> \(scan1MGBs) GB/s)")

    // 2. Verify GPUVarintDecoder (Prefix Scan + Stream Compaction + Parallel Scatter Decode) on 262,144 packed varints!
    let nVarints = 262_144
    var expectedVarints: [UInt64] = []
    expectedVarints.reserveCapacity(nVarints)
    for i in 0..<nVarints {
        // Mix 1-byte, 2-byte, 3-byte, and 5-byte varints!
        expectedVarints.append(UInt64(i % 3 == 0 ? (i & 0x7F) : (i % 3 == 1 ? (200 + (i & 0x1FFF)) : (100_000 + i * 17))))
    }
    var rw = ReverseWireWriter(initialCapacity: nVarints * 4)
    rw.writePackedUInt64(expectedVarints.span, fieldNumber: 1)
    let packedMsg = rw.finish()
    var wr = WireReader(packedMsg.span)
    _ = try wr.nextTag()
    let packedPayload = try wr.readBytesSpan()

    let gpuVarint = try GPUVarintDecoder(device: gpu)
    // Warm up Metal pipeline once, then measure
    _ = try gpuVarint.decodePackedUInt64(packedPayload)
    let tVar0 = Executors.monotonicNanoseconds
    let gpuDecoded = try gpuVarint.decodePackedUInt64(packedPayload)
    let tVar1 = Executors.monotonicNanoseconds
    expect(gpuDecoded == expectedVarints, "GPUVarintDecoder 262,144 mixed varints 100% bit-exact!")
    let varMs = Double(tVar1 &- tVar0) * 1e-6
    let varMBps = Int((Double(packedPayload.count) / (1024.0 * 1024.0)) / (varMs * 1e-3))
    print("PASS: GPUVarintDecoder (262,144 mixed 1..5B varints, \(packedPayload.count) B decoded in \(fmt2(varMs)) ms -> \(varMBps) MB/s on Apple Silicon GPU!)")

    // 3. Verify GPUJSONTapeEngine (3-State Quote-FSM Monoid + Stream Compaction + Depth Scan)
    let jsonEngine = try GPUJSONTapeEngine(device: gpu)

    // 3a. Edge-case correctness test with escaped quotes and brackets inside strings (15 tokens: 0...14!)
    let trickyJSON = #"{"a":[1,"\"[{{",true,false,null]}"#
    let trickyTape = try jsonEngine.parseTape(trickyJSON.utf8Span.span)
    expect(trickyTape.count == 15, "Tricky JSON token count == 15 (got \(trickyTape.count))")
    expect(trickyTape[0].tokenKind == .objectStart && trickyTape[0].depth == 0, "Root object at depth 0")
    expect(trickyTape[3].tokenKind == .arrayStart && trickyTape[3].depth == 1, "Array at depth 1")
    expect(trickyTape[6].tokenKind == .string && trickyTape[6].depth == 2, "Escaped-quote string at depth 2")
    expect(trickyTape[8].tokenKind == .boolTrue && trickyTape[10].tokenKind == .boolFalse && trickyTape[12].tokenKind == .null, "true/false/null literals")
    expect(trickyTape[13].tokenKind == .arrayEnd && trickyTape[14].tokenKind == .objectEnd, "Closing array & object")

    // 3b. Large Proto3 JSON document (256 KB!) parsed into flat structural tape entirely on Metal GPU!
    let item = #"{"requestId":"1234567890123456","hostName":"iosdev.space","statusCode":200,"rawDigest":"ASNFZ4mrze8=","escaped":"a\"b\\c[{}]","buckets":[10,25,100,500]}"#
    var bigJSON = "["
    let repeats = 1600
    for i in 0..<repeats {
        if i > 0 { bigJSON += "," }
        bigJSON += item
    }
    bigJSON += "]"
    let bigJSONBytes = [UInt8](bigJSON.utf8)

    _ = try jsonEngine.parseTape(bigJSONBytes.span) // warm up
    let tJson0 = Executors.monotonicNanoseconds
    let bigTape = try jsonEngine.parseTape(bigJSONBytes.span)
    let tJson1 = Executors.monotonicNanoseconds
    let jsonMs = Double(tJson1 &- tJson0) * 1e-6
    let jsonMBps = Int((Double(bigJSONBytes.count) / (1024.0 * 1024.0)) / (jsonMs * 1e-3))
    expect(bigTape.first?.tokenKind == .arrayStart && bigTape.last?.tokenKind == .arrayEnd, "Large JSON tape root array")
    expect(bigTape.count > repeats * 25, "Large JSON tape token count (\(bigTape.count) tokens)")
    print("PASS: GPUJSONTapeEngine (\(bigJSONBytes.count) B Proto3 JSON -> \(bigTape.count) tokens in \(fmt2(jsonMs)) ms -> \(jsonMBps) MB/s)")

    // 3c. 2 MB JSON saturation benchmark on Apple Silicon GPU!
    var hugeJSON = "["
    let hugeRepeats = 13_000
    hugeJSON.reserveCapacity(hugeRepeats * (item.count + 1) + 2)
    for i in 0..<hugeRepeats {
        if i > 0 { hugeJSON += "," }
        hugeJSON += item
    }
    hugeJSON += "]"
    let hugeJSONBytes = [UInt8](hugeJSON.utf8)
    _ = try jsonEngine.parseTape(hugeJSONBytes.span) // warm up resident buffer pool
    let tH0 = Executors.monotonicNanoseconds
    let hugeTape = try jsonEngine.parseTape(hugeJSONBytes.span)
    let tH1 = Executors.monotonicNanoseconds
    let hMs = Double(tH1 &- tH0) * 1e-6
    let hMBps = Int((Double(hugeJSONBytes.count) / (1024.0 * 1024.0)) / (hMs * 1e-3))
    expect(hugeTape.count == hugeRepeats * 34 + 1, "2 MB JSON exact token count")
    print("PASS: GPUJSONTapeEngine (\(hugeJSONBytes.count) B (~2 MB) JSON -> \(hugeTape.count) tokens in \(fmt2(hMs)) ms -> \(hMBps) MB/s)")

    // 4. Verify pre-compiled GPUFloatScaler on 262,144 floats (1 MB packed float column)
    let floatScaler = try GPUFloatScaler(device: gpu)
    var floats = [Float](repeating: 0, count: 262_144)
    for i in 0..<floats.count { floats[i] = Float(i % 100) * 0.5 }
    _ = try floatScaler.scale(floats.span, by: 2.0) // warm up
    let tF0 = Executors.monotonicNanoseconds
    let scaled = try floatScaler.scale(floats.span, by: 2.0)
    let tF1 = Executors.monotonicNanoseconds
    expect(scaled.count == floats.count && scaled[10] == floats[10] * 2.0, "GPU packed float scaling exact")
    let fMs = Double(tF1 &- tF0) * 1e-6
    let fMBps = Int((Double(floats.count * 4) / (1024.0 * 1024.0)) / (fMs * 1e-3))
    print("PASS: GPUFloatScaler (1 MB packed float column in \(fmt2(fMs)) ms -> \(fMBps) MB/s)")

    // 5. LIVE ZERO-COPY UNIFIED-MEMORY HETEROGENEOUS GEMM:
    //    Apple Silicon Metal GPU (simdgroup_float8x8) + Apple AMX + All-Core NEON on the EXACT SAME matrix!
    let gpuMatMul = try GPUMatrixMultiplier(device: gpu)

    // 5a. Edge-case non-multiple-of-32 bit-exactness check (65 x 97 x 51) against MatrixKit AMX!
    do {
        let em = 65, ek = 97, en = 51
        var ea = [Float](repeating: 0, count: em * ek)
        var eb = [Float](repeating: 0, count: ek * en)
        for i in 0..<ea.count { ea[i] = Float(((i &* 7919 &+ 3) % 13) - 6) }
        for i in 0..<eb.count { eb[i] = Float(((i &* 7919 &+ 7) % 13) - 6) }
        var refC = [Float](repeating: 0, count: em * en)
        do { var ms = refC.mutableSpan; ms.add(product: MatrixSpan(ea.span, rows: em, columns: ek), MatrixSpan(eb.span, rows: ek, columns: en)) }
        let gA = try gpu.makeArray(ea.span), gB = try gpu.makeArray(eb.span), gC = try gpu.makeArray(of: Float.self, count: em * en)
        defer { gpu.release(gA); gpu.release(gB); gpu.release(gC) }
        let tk = try gpuMatMul.submitMultiply(a: gA, b: gB, c: gC, rows: em, inner: ek, columns: en)
        try gpu.wait(for: tk)
        let gpuRes = try gpu.values(of: gC, repeating: Float(0))
        expect(gpuRes == refC, "GPUMatrixMultiplier 65x97x51 bit-exact with MatrixKit \(MatrixAccelerator.active.name)!")
    }

    // 5b. Live 2048x2048x2048 FP32 Heterogeneous Benchmark (17.18 GFLOPs per multiply!):
    //     Compare: 1-Core AMX vs GPU-only (simdgroup_float8x8) vs ZERO-COPY Unified-Memory GPU + CPU AMX co-execution!
    let N = 2048
    let flops = 2.0 * Double(N) * Double(N) * Double(N)
    let gA = try gpu.makeArray(of: Float.self, count: N * N)
    let gB = try gpu.makeArray(of: Float.self, count: N * N)
    let gC = try gpu.makeArray(of: Float.self, count: N * N)
    let gCRef = try gpu.makeArray(of: Float.self, count: N * N)
    defer { gpu.release(gA); gpu.release(gB); gpu.release(gC); gpu.release(gCRef) }

    // Populate directly in Unified Memory (ZERO host-to-device copy!)
    try gpu.withContents(of: gA) { s in for i in 0..<s.count { s[i] = Float(((i &* 17 &+ 3) % 9) - 4) } }
    try gpu.withContents(of: gB) { s in for i in 0..<s.count { s[i] = Float(((i &* 31 &+ 5) % 9) - 4) } }

    // Warm up Metal GPU simdgroup_float8x8
    try gpu.wait(for: try gpuMatMul.submitMultiply(a: gA, b: gB, c: gCRef, rows: N, inner: N, columns: N))

    // Mode 1: GPU-Only (Apple Silicon simdgroup_float8x8 Metal Compute!)
    let tG0 = Executors.monotonicNanoseconds
    try gpu.wait(for: try gpuMatMul.submitMultiply(a: gA, b: gB, c: gCRef, rows: N, inner: N, columns: N))
    let tG1 = Executors.monotonicNanoseconds
    let gpuGflops = flops / Double(tG1 &- tG0)

    // Mode 2: CPU-Only (1-Core MatrixKit AMX directly on zero-copy Unified Memory MTLBuffer!)
    try gpu.withContents(of: gC) { s in for i in 0..<s.count { s[i] = 0 } }
    let tC0 = Executors.monotonicNanoseconds
    try gpu.withContents(of: gA) { (aSpan) throws(GPUError) in
        try gpu.withContents(of: gB) { (bSpan) throws(GPUError) in
            try gpu.withContents(of: gC) { (cSpan) throws(GPUError) in
                cSpan.add(product: MatrixSpan(aSpan.span, rows: N, columns: N), MatrixSpan(bSpan.span, rows: N, columns: N))
            }
        }
    }
    let tC1 = Executors.monotonicNanoseconds
    let amxGflops = flops / Double(tC1 &- tC0)

    // Mode 3: SIMULTANEOUS ZERO-COPY UNIFIED-MEMORY GPU + CPU AMX CO-EXECUTION on the EXACT SAME MTLBuffer!
    // Split proportional to M1 speed (~75% GPU = 1536 rows, ~25% CPU AMX = 512 rows, zero overlap, zero copy!).
    let gpuRows = 1536
    try gpu.withContents(of: gC) { s in
        for i in (gpuRows * N)..<(N * N) { s[i] = 0 }
    }
    let tBoth0 = Executors.monotonicNanoseconds
    // 1. Launch Metal GPU asynchronously on rows 0..<1536
    let gpuTicket = try gpuMatMul.submitMultiply(a: gA, b: gB, c: gC, rows: gpuRows, inner: N, columns: N, rowOffset: 0)
    // 2. SIMULTANEOUSLY run CPU MatrixKit AMX on rows 1536..<2048 directly in the SAME Unified Memory buffer!
    try gpu.withContents(of: gA) { (aSpan) throws(GPUError) in
        try gpu.withContents(of: gB) { (bSpan) throws(GPUError) in
            try gpu.withContents(of: gC) { (cSpan) throws(GPUError) in
                var cpuOut = cSpan._mutatingExtracting((gpuRows * N)..<(N * N))
                cpuOut.add(
                    product: MatrixSpan(aSpan.span, rows: N, columns: N).rows(gpuRows..<N),
                    MatrixSpan(bSpan.span, rows: N, columns: N)
                )
            }
        }
    }
    // 3. Join GPU completion!
    try gpu.wait(for: gpuTicket)
    let tBoth1 = Executors.monotonicNanoseconds
    let bothGflops = flops / Double(tBoth1 &- tBoth0)

    // Verify ZERO-COPY GPU + CPU AMX result is 100% BIT-EXACT across all 4,194,304 elements!
    var mismatch = 0
    try gpu.withContents(of: gC) { (cSpan) throws(GPUError) in
        try gpu.withContents(of: gCRef) { (rSpan) throws(GPUError) in
            for i in 0..<cSpan.count where cSpan[i] != rSpan[i] { mismatch &+= 1 }
        }
    }
    expect(mismatch == 0, "Zero-copy GPU + CPU AMX 2048^3 100% bit-exact (mismatches=\(mismatch))")

    print("PASS: 2048^3 FP32 Zero-Copy Unified Memory Benchmark (17.18 GFLOPs):")
    print("  CPU 1-Core \(MatrixAccelerator.active.name) (Unified Mem):     \(fmt2(amxGflops)) GFLOP/s (\(fmt2(Double(tC1 &- tC0) * 1e-6)) ms)")
    print("  GPU simdgroup_float8x8 (Metal):       \(fmt2(gpuGflops)) GFLOP/s (\(fmt2(Double(tG1 &- tG0) * 1e-6)) ms)")
    print("  ZERO-COPY GPU + CPU \(MatrixAccelerator.active.name) TOGETHER:  \(fmt2(bothGflops)) GFLOP/s (\(fmt2(Double(tBoth1 &- tBoth0) * 1e-6)) ms) [0 mismatches across 4.19M floats!]")

    print("=== LIVE APPLE SILICON METAL GPU VERIFICATION: ALL PASSED! ===")
} catch {
    print("GPU ERROR: \(error)")
    preconditionFailure("GPU benchmark failed")
}
