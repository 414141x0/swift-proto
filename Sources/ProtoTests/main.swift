// ProtoTests/main.swift — Pure Embedded Swift conformance, edge-case, Table-Driven VM,
// Proto3 JSON, ByteCodecs compression, Parallel + Executors (WorkerCheckout), and throughput benchmarks.

import Executors
import Parallel
import ProtoParallel
import ProtoRuntime
import ProtoWire
import SIMDKit
import Synchronization
import _Concurrency

private func containsASCII(_ hay: borrowing Span<UInt8>, _ needle: String) -> Bool {
    let n = needle.utf8Span.span
    guard n.count > 0, hay.count >= n.count else { return false }
    for i in 0...(hay.count &- n.count) {
        var ok = true
        for j in 0..<n.count where hay[i &+ j] != n[j] { ok = false; break }
        if ok { return true }
    }
    return false
}

private func expect(_ condition: Bool, _ msg: String) {
    if !condition {
        print("FAIL: \(msg)")
        preconditionFailure(msg)
    }
}

private func measureSeconds(_ body: () -> Void) -> Double {
    let t0 = Executors.monotonicNanoseconds
    body()
    let t1 = Executors.monotonicNanoseconds
    return Double(t1 &- t0) * 1e-9
}

private func measureSecondsAsync(_ body: () async -> Void) async -> Double {
    let t0 = Executors.monotonicNanoseconds
    await body()
    let t1 = Executors.monotonicNanoseconds
    return Double(t1 &- t0) * 1e-9
}

// MARK: - Sample Typed ProtoMessage

private struct TelemetryStatus: ProtoOpenEnum {
    let rawValue: Int32
    init(rawValue: Int32) { self.rawValue = rawValue }

    static let unspecified = TelemetryStatus(rawValue: 0)
    static let ok = TelemetryStatus(rawValue: 1)
    static let degraded = TelemetryStatus(rawValue: 2)

    var isRecognized: Bool { rawValue >= 0 && rawValue <= 2 }
}

private struct SpanMetric: ProtoMessage {
    var name: String = ""
    var durationNanos: Int64 = 0
    var latencyDelta: Int32 = 0
    var samples: [UInt32] = []
    var unknownFields = UnknownFieldStorage()

    mutating func decodeField(tag: FieldTag, from reader: inout WireReader) throws(ProtoError) -> Bool {
        switch tag.fieldNumber {
        case 1:
            guard tag.wireType == .lengthDelimited else { throw .unexpectedWireType(expected: .lengthDelimited, actual: tag.wireType) }
            name = try reader.readString(); return true
        case 2:
            guard tag.wireType == .varint else { throw .unexpectedWireType(expected: .varint, actual: tag.wireType) }
            durationNanos = try reader.readInt64(); return true
        case 3:
            guard tag.wireType == .varint else { throw .unexpectedWireType(expected: .varint, actual: tag.wireType) }
            latencyDelta = try reader.readSInt32(); return true
        case 4:
            if tag.wireType == .lengthDelimited {
                let packed = try reader.readBytesSpan()
                try Varint.decodePackedUInt32(packed, into: &samples)
                return true
            } else if tag.wireType == .varint {
                samples.append(try reader.readVarint32()); return true
            }
            throw .unexpectedWireType(expected: .lengthDelimited, actual: tag.wireType)
        default:
            return false
        }
    }

    func encodeReverse(into writer: inout ReverseWireWriter) throws(ProtoError) {
        if !samples.isEmpty { writer.writePackedUInt32(samples.span, fieldNumber: 4) }
        if latencyDelta != 0 { writer.writeSInt32(latencyDelta, fieldNumber: 3) }
        if durationNanos != 0 { writer.writeInt64(durationNanos, fieldNumber: 2) }
        if !name.isEmpty { writer.writeString(name, fieldNumber: 1) }
    }
}

private struct TelemetryEvent: ProtoMessage {
    var eventID: UInt64 = 0
    var service: String = ""
    var status: TelemetryStatus = .unspecified
    var metric: SpanMetric? = nil
    var payload: [UInt8] = []
    var score: Double = 0
    var isSampled: Bool = false
    var presence = FieldPresence<1>()
    var unknownFields = UnknownFieldStorage()

    static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.eventID == rhs.eventID && lhs.service == rhs.service && lhs.status == rhs.status
            && lhs.metric == rhs.metric && lhs.payload == rhs.payload
            && lhs.score == rhs.score && lhs.isSampled == rhs.isSampled
            && lhs.unknownFields == rhs.unknownFields
    }

    mutating func decodeField(tag: FieldTag, from reader: inout WireReader) throws(ProtoError) -> Bool {
        switch tag.fieldNumber {
        case 1: eventID = try reader.readVarint64(); presence.set(bit: 0); return true
        case 2: service = try reader.readString(); presence.set(bit: 1); return true
        case 3: status = TelemetryStatus(rawValue: try reader.readInt32()); presence.set(bit: 2); return true
        case 4:
            var sub = try reader.readSubmessageReader()
            var m = metric ?? SpanMetric()
            try m.decode(from: &sub)
            metric = m
            presence.set(bit: 3)
            return true
        case 5: payload = try reader.readBytes(); presence.set(bit: 4); return true
        case 6: score = try reader.readDouble(); presence.set(bit: 5); return true
        case 7: isSampled = try reader.readBool(); presence.set(bit: 6); return true
        default: return false
        }
    }

    func encodeReverse(into writer: inout ReverseWireWriter) throws(ProtoError) {
        if isSampled { writer.writeBool(true, fieldNumber: 7) }
        if score != 0 { writer.writeDouble(score, fieldNumber: 6) }
        if !payload.isEmpty { writer.writeBytes(payload.span, fieldNumber: 5) }
        if let metric { try metric.encodeSubmessage(fieldNumber: 4, into: &writer) }
        if status.rawValue != 0 { writer.writeInt32(status.rawValue, fieldNumber: 3) }
        if !service.isEmpty { writer.writeString(service, fieldNumber: 2) }
        if eventID != 0 { writer.writeVarint(eventID, fieldNumber: 1) }
    }
}

// MARK: - 1. Varint, ZigZag, 1-Byte & 2-Byte NEON SIMD Packed Varints

func testVarintsAndZigZag() {
    let vals: [UInt64] = [0, 1, 127, 128, 255, 16383, 16384, 0x1FFF_FFFF, UInt64(UInt32.max), UInt64.max]
    for v in vals {
        var buf = InlineArray<10, UInt8>(repeating: 0)
        let n = Varint.encodeToInline(v, into: &buf)
        expect(n == Varint.encodedSize(v), "Varint.encodedSize mismatch")
        var pos = 0
        let dec = try! Varint.decode64(from: buf.span.extracting(first: n), at: &pos)
        expect(dec == v && pos == n, "Varint round-trip failed")
    }

    var negW = ReverseWireWriter()
    negW.writeInt32(-1, fieldNumber: 1)
    let negBytes = negW.finish()
    expect(negBytes.count == 11, "Negative int32 encodes as 10-byte varint + tag")
    var negR = WireReader(negBytes.span)
    let t = try! negR.nextTag()!
    expect(t.fieldNumber == 1 && (try! negR.readInt32()) == -1, "Negative int32 decode")

    for x: Int32 in [0, -1, 1, -2, 2, Int32.max, Int32.min] { expect(ZigZag.decode(ZigZag.encode(x)) == x, "ZigZag32") }
    for x: Int64 in [0, -1, 1, -2, Int64.max, Int64.min] { expect(ZigZag.decode(ZigZag.encode(x)) == x, "ZigZag64") }

    let overflow10: [UInt8] = [0x80, 0x80, 0x80, 0x80, 0x80, 0x80, 0x80, 0x80, 0x80, 0x02]
    var p = 0
    var caughtOverflow = false
    do { _ = try Varint.decode64(from: overflow10.span, at: &p) } catch .malformedVarint { caughtOverflow = true } catch {}
    expect(caughtOverflow, "10th-byte varint overflow rejected")

    var packedSrc: [UInt32] = []
    for i in 0..<128 { packedSrc.append(UInt32(i % 100)) }          // 1-byte SIMD path
    for i in 0..<128 { packedSrc.append(UInt32(200 + i * 97)) }     // 2-byte NEON vqtbl1q_u8 path (mask == 0x5555!)
    for i in 0..<64 { packedSrc.append(UInt32(50_000 + i * 7919)) } // 3..4-byte mixed path
    var pw = ReverseWireWriter()
    pw.writePackedUInt32(packedSrc.span, fieldNumber: 1)
    let pBytes = pw.finish()
    var pr = WireReader(pBytes.span)
    _ = try! pr.nextTag()
    let packedSlice = try! pr.readBytesSpan()
    expect(Varint.countPackedElements(packedSlice) == packedSrc.count, "SIMDKit countBytes exact varint count")
    var decodedPacked: [UInt32] = []
    try! Varint.decodePackedUInt32(packedSlice, into: &decodedPacked)
    expect(decodedPacked == packedSrc, "NEON 1-byte + 2-byte + mixed packed varint decode exact")

    let v4 = SIMD4<UInt32>(3, 1, 4, 2)
    expect(v4.runningSums == SIMD4<UInt32>(3, 4, 8, 10), "SIMD4 inclusivePrefixSum")

    print("PASS: Varint (CLZ O(1), 10-byte conformance, ZigZag, NEON 1B & 2B SIMD packed decode)")
}

// MARK: - 2. Pure-SIMD NEON Base64 (vqtbl1q_u8 + vqtbl4q_u8)

func testBase64SIMD() {
    let vectors: [(String, String)] = [
        ("", ""), ("f", "Zg=="), ("fo", "Zm8="), ("foo", "Zm9v"),
        ("foob", "Zm9vYg=="), ("fooba", "Zm9vYmE="), ("foobar", "Zm9vYmFy"),
    ]
    for (plain, expectedB64) in vectors {
        let enc = Base64SIMD.encode(plain.utf8Span.span)
        expect(String(decoding: enc, as: UTF8.self) == expectedB64, "Base64SIMD encode '\(plain)'")
        let dec = try! Base64SIMD.decode(enc.span)
        expect(String(decoding: dec, as: UTF8.self) == plain, "Base64SIMD decode '\(expectedB64)'")
    }

    for size in [15, 16, 17, 63, 64, 65, 1021, 1022, 1023, 1024] {
        var raw: [UInt8] = []
        raw.reserveCapacity(size)
        for i in 0..<size { raw.append(UInt8(truncatingIfNeeded: i &* 37 &+ 13)) }
        let enc = Base64SIMD.encode(raw.span)
        let dec = try! Base64SIMD.decode(enc.span)
        expect(dec == raw, "Base64SIMD round-trip size=\(size)")
    }

    let bad = "AAAAAAAAAAAAAAAA$AAAAAAAAAAAAAAA"
    var caughtBad = false
    do { _ = try Base64SIMD.decode(bad.utf8Span.span) } catch .invalidBase64 { caughtBad = true } catch {}
    expect(caughtBad, "Base64SIMD rejects invalid byte in 16-byte SIMD block")

    print("PASS: NEON Base64SIMD (pure-SIMD vqtbl1q_u8 + vqtbl4q_u8 encode & decode)")
}

// MARK: - 3. Typed ProtoMessage, Reverse vs Forward, Open Enums, Unknowns

func testTypedMessagesReverseAndUnknowns() {
    var ev = TelemetryEvent()
    ev.eventID = 9_876_543_210_123
    ev.service = "masthain-edge-🚀"
    ev.status = TelemetryStatus(rawValue: 99)
    ev.metric = SpanMetric(name: "tls13.handshake", durationNanos: 14_250_000, latencyDelta: -420, samples: [1, 2, 3, 127, 128, 9999])
    ev.payload = [0xDE, 0xAD, 0xBE, 0xEF, 0x01, 0x02, 0x03, 0x04]
    ev.score = 99.75
    ev.isSampled = true

    let bytes = try! ev.serializedBytes()
    var withUnknown = bytes
    var unkWriter = ReverseWireWriter()
    unkWriter.writeString("future-v2", fieldNumber: 777)
    withUnknown += unkWriter.finish()

    let decoded = try! TelemetryEvent(serializedBytes: withUnknown.span)
    expect(decoded.eventID == ev.eventID && decoded.service == ev.service, "eventID & UTF-8")
    expect(decoded.status.rawValue == 99 && !decoded.status.isRecognized, "Open enum unknown preserved")
    expect(decoded.metric == ev.metric && decoded.payload == ev.payload, "Submessage & bytes")
    expect(!decoded.unknownFields.isEmpty, "Unknown captured")

    let reencoded = try! decoded.serializedBytes()
    let decoded2 = try! TelemetryEvent(serializedBytes: reencoded.span)
    expect(decoded2.unknownFields == decoded.unknownFields, "Unknown field lossless round-trip")

    let fwdBytes = [UInt8](capacity: 64) { out in
        try! ForwardWireWriter.writeVarint(42, fieldNumber: 1, into: &out)
        try! ForwardWireWriter.writeString("hello", fieldNumber: 2, into: &out)
        try! ForwardWireWriter.writeFixed32(0x11223344, fieldNumber: 3, into: &out)
    }
    var revW = ReverseWireWriter()
    revW.writeFixed32(0x11223344, fieldNumber: 3)
    revW.writeString("hello", fieldNumber: 2)
    revW.writeVarint(42, fieldNumber: 1)
    expect(revW.finish() == fwdBytes, "ReverseWireWriter == ForwardWireWriter byte-for-byte")

    var badUTF8W = ReverseWireWriter()
    let badBytes: [UInt8] = [0xFF, 0xFE, 0x80]
    badUTF8W.writeBytes(badBytes.span, fieldNumber: 2)
    var caughtUTF8 = false
    do { _ = try TelemetryEvent(serializedBytes: badUTF8W.finish().span) } catch .invalidUTF8 { caughtUTF8 = true } catch {}
    expect(caughtUTF8, "Invalid UTF-8 rejected")

    // Verify WireReader recursion limit (depth 100 succeeds, depth 101 throws .recursionLimitExceeded)
    func descend(_ r: inout WireReader) throws(ProtoError) -> Int {
        guard let tag = try r.nextTag(), tag.fieldNumber == 1 else { return 0 }
        var sub = try r.readSubmessageReader()
        return 1 &+ (try descend(&sub))
    }
    var deep: [UInt8] = []
    for _ in 0..<101 {
        var w = ReverseWireWriter()
        w.writeBytes(deep.span, fieldNumber: 1)
        deep = w.finish()
    }
    var caughtDepth = false
    do {
        var dr = WireReader(deep.span, recursionLimit: 100)
        _ = try descend(&dr)
    } catch .recursionLimitExceeded { caughtDepth = true } catch {}
    expect(caughtDepth, "Recursion depth limit enforced")

    print("PASS: Typed ProtoMessage (ReverseWireWriter, ForwardWireWriter, Open Enum, Unknowns, UTF-8, Recursion)")
}

// MARK: - 4. Table-Driven VM + SlabArena + PGO + Proto3 JSON + ByteCodecs Envelopes

func testTableVMAndJSONAndEnvelopes() {
    let schema = MessageSchema("masthain.v1.RequestLog") {
        FieldDescriptor(number: 1, name: "request_id", kind: .uint64)
        FieldDescriptor(number: 2, name: "host_name", kind: .string)
        FieldDescriptor(number: 3, name: "status_code", kind: .int32)
        FieldDescriptor(number: 4, name: "latency_delta", kind: .sint32)
        FieldDescriptor(number: 5, name: "raw_digest", kind: .bytes)
        FieldDescriptor(number: 6, name: "sample_buckets", kind: .uint64, isRepeated: true)
        FieldDescriptor(number: 500, name: "cold_trace_tag", kind: .string)
    }
    let table = try! CompiledTable.compile(schema, hotLimit: 32)
    expect(table.hotMaxFieldNumber == 6 && table.coldOps.count == 1, "Hot/Cold split table")

    var w = ReverseWireWriter()
    w.writeString("unknown-ext", fieldNumber: 999)
    w.writeString("trace-cold-500", fieldNumber: 500)
    let buckets: [UInt64] = [10, 25, 100, 500, 1000]
    w.writePackedUInt64(buckets.span, fieldNumber: 6)
    let digest: [UInt8] = [0x01, 0x23, 0x45, 0x67, 0x89, 0xAB, 0xCD, 0xEF]
    w.writeBytes(digest.span, fieldNumber: 5)
    w.writeSInt32(-77, fieldNumber: 4)
    w.writeInt32(200, fieldNumber: 3)
    w.writeString("iosdev.space", fieldNumber: 2)
    w.writeVarint(1_234_567_890_123_456, fieldNumber: 1)
    let wire = w.finish()

    var arena = SlabArena(capacity: 8192)
    var profile: AccessProfile? = AccessProfile()
    for _ in 0..<20 {
        arena.reset()
        let dyn = try! HyperParser.parse(bytes: wire.span, table: table, arena: &arena, profile: &profile)
        expect(dyn.uint64(field: 1, in: arena) == 1_234_567_890_123_456, "HyperParser uint64")
        expect(dyn.string(field: 2, in: arena) == "iosdev.space", "HyperParser zero-copy string")
        expect(dyn.int32(field: 3, in: arena) == 200 && dyn.int32(field: 4, in: arena) == -77, "HyperParser int32/sint32")
        expect(dyn.bytesSpan(field: 5, in: arena).count == 8, "HyperParser bytesSpan")
        expect(dyn.repeatedCount(field: 6) == 5 && dyn.repeatedWord(field: 6, at: 4, in: arena) == 1000, "HyperParser packed list")
        expect(dyn.string(field: 500, in: arena) == "trace-cold-500", "HyperParser cold table lookup")
        expect(dyn.unknownFieldRanges.count == 1, "HyperParser unknown field range")
    }
    expect(arena.capacity == 8192, "SlabArena recycled 20 parses with ZERO slab growth")

    var pgoProfile = AccessProfile()
    pgoProfile.hitCounts[500] = 10_000
    pgoProfile.hitCounts[2] = 5_000
    let pgoTable = try! table.recompile(with: pgoProfile)
    expect(pgoTable.lookup(fieldNumber: 500).slotIndex == 0 && pgoTable.lookup(fieldNumber: 2).slotIndex == 1, "PGO hot slot packing")

    arena.reset()
    let parsed = try! HyperParser.parse(bytes: wire.span, table: table, arena: &arena)
    let jsonBytes = try! HyperJSON.encode(parsed, in: arena)
    expect(containsASCII(jsonBytes.span, "\"requestId\":\"1234567890123456\""), "Proto3 JSON 64-bit string")
    expect(containsASCII(jsonBytes.span, "\"rawDigest\":\"ASNFZ4mrze8=\""), "Proto3 JSON Base64SIMD")
    expect(containsASCII(jsonBytes.span, "\"coldTraceTag\":\"trace-cold-500\""), "Proto3 JSON camelCase")

    let roundTripWire = try! HyperJSON.decodeToWire(jsonBytes.span, table: table)
    arena.reset()
    let reparsed = try! HyperParser.parse(bytes: roundTripWire.span, table: table, arena: &arena)
    expect(reparsed.uint64(field: 1, in: arena) == 1_234_567_890_123_456 && reparsed.int32(field: 4, in: arena) == -77, "JSON->Wire round-trip")

    var bigBatch: [UInt8] = []
    for _ in 0..<24 { bigBatch += wire }
    let envZlib = ProtoEnvelope.pack(bigBatch, compression: .zlib)
    let envRaw = ProtoEnvelope.pack(bigBatch, compression: .rawDeflate)
    let envBrotli = ProtoEnvelope.pack(bigBatch, compression: .brotli)
    let envDict = ProtoEnvelope.pack(wire, compression: .brotli, dictionary: wire)
    expect(envZlib.count < bigBatch.count / 4 && envBrotli.count < bigBatch.count / 5, "ByteCodecs compression ratios")
    expect(try! ProtoEnvelope.unpack(envZlib.span).payload == bigBatch, "Envelope zlib")
    expect(try! ProtoEnvelope.unpack(envRaw.span).payload == bigBatch, "Envelope rawDeflate")
    expect(try! ProtoEnvelope.unpack(envBrotli.span).payload == bigBatch, "Envelope Brotli")
    expect(try! ProtoEnvelope.unpack(envDict.span, dictionary: wire).payload == wire, "Envelope Brotli shared dictionary")

    let ts = try! ProtoTimestamp(seconds: 1_798_502_400, nanos: 250_000_000)
    expect(ts.rfc3339String == "2026-12-29T00:00:00.250Z", "ProtoTimestamp RFC 3339")
    let dur = try! ProtoDuration(seconds: 3, nanos: 500_000_000)
    let packedAny = try! ProtoAny.pack(ts, typeURL: "type.googleapis.com/google.protobuf.Timestamp")
    expect((try! packedAny.unpack(ProtoTimestamp.self, expectedTypeURL: "type.googleapis.com/google.protobuf.Timestamp")) == ts, "ProtoAny")
    let mask = ProtoFieldMask(paths: ["user.display_name", "user.avatar_url"])
    let packStream = try! encodeDelimitedStream {
        ts
        dur
        mask
        ProtoEmpty()
    }
    expect((try! ProtoEnvelope.indexDelimitedStream(packStream.span)).count == 4, "Monomorphized encodeDelimitedStream")

    print("PASS: Table-Driven VM + SlabArena + PGO + Proto3 JSON + ByteCodecs (raw=\(bigBatch.count)B, zlib=\(envZlib.count)B, brotli=\(envBrotli.count)B) + WKT")
}

// MARK: - 5. Multi-Core Parallel + Executors (WorkerCheckout) + Real Throughput Benchmarks

func testParallelAndBenchmarks() async {
    Executors.install()

    let count = 4000
    var messages: [TelemetryEvent] = []
    messages.reserveCapacity(count)
    for i in 0..<count {
        var ev = TelemetryEvent()
        ev.eventID = UInt64(10_000 + i)
        ev.service = "worker-node-\(i % 16)"
        ev.status = TelemetryStatus(rawValue: Int32(i % 3))
        ev.metric = SpanMetric(name: "rpc.call", durationNanos: Int64(i * 100), latencyDelta: Int32((i % 20) - 10), samples: [1, 2, 3, 4, UInt32(i)])
        ev.score = Double(i) * 0.5
        ev.isSampled = (i & 1) == 0
        messages.append(ev)
    }

    let encSec = await measureSecondsAsync {
        _ = try! await ProtoBatch.encodeDelimited(messages)
    }
    let stream = try! await ProtoBatch.encodeDelimited(messages)

    let decSec = await measureSecondsAsync {
        let dec = try! await ProtoBatch.decodeDelimited(TelemetryEvent.self, from: stream)
        expect(dec.count == count && dec[0] == messages[0] && dec[count - 1] == messages[count - 1], "Parallel decode")
    }

    let eventSchema = MessageSchema("masthain.v1.TelemetryEvent") {
        FieldDescriptor(number: 1, name: "event_id", kind: .uint64)
        FieldDescriptor(number: 2, name: "service", kind: .string)
        FieldDescriptor(number: 3, name: "status", kind: .enumOpen)
        FieldDescriptor(number: 4, name: "metric", kind: .message)
        FieldDescriptor(number: 5, name: "payload", kind: .bytes)
        FieldDescriptor(number: 6, name: "score", kind: .double)
        FieldDescriptor(number: 7, name: "is_sampled", kind: .bool)
    }
    let eventTable = try! CompiledTable.compile(eventSchema)

    var validatedFields = 0
    let valSec = await measureSecondsAsync {
        validatedFields = try! await ProtoBatch.validateDelimited(stream: stream, table: eventTable)
    }
    expect(validatedFields >= count * 4, "Parallel HyperParser broker validation")

    let ids = try! await ProtoBatch.projectScalarField(stream: stream, table: eventTable, fieldNumber: 1)
    expect(ids.count == count && ids[0] == 10_000 && ids[count - 1] == UInt64(10_000 + count - 1), "Columnar scalar projection")

    var raw1M = [UInt8](repeating: 0, count: 1_048_576)
    for i in 0..<raw1M.count { raw1M[i] = UInt8(truncatingIfNeeded: i &* 17 &+ 3) }
    var b64Buf = [UInt8](repeating: 0, count: Base64SIMD.encodedLength(for: raw1M.count))
    // Warm up once, then measure steady-state NEON encodeInto (zero allocation) & decode throughput!
    do { var ms = b64Buf.mutableSpan; Base64SIMD.encodeInto(raw1M.span, destination: &ms) }
    let b64EncSec = measureSeconds {
        for _ in 0..<4 {
            var ms = b64Buf.mutableSpan
            Base64SIMD.encodeInto(raw1M.span, destination: &ms)
        }
    }
    _ = try! Base64SIMD.decode(b64Buf.span)
    let b64DecSec = measureSeconds {
        for _ in 0..<4 { _ = try! Base64SIMD.decode(b64Buf.span) }
    }

    var bigVarints: [UInt32] = []
    bigVarints.reserveCapacity(262_144)
    for i in 0..<262_144 { bigVarints.append(UInt32(200 + (i & 0x1FFF))) }
    var vWriter = ReverseWireWriter(initialCapacity: 600_000)
    vWriter.writePackedUInt32(bigVarints.span, fieldNumber: 1)
    let vBytes = vWriter.finish()
    var vReader = WireReader(vBytes.span)
    _ = try! vReader.nextTag()
    let vSlice = try! vReader.readBytesSpan()
    var vOut: [UInt32] = []
    let vSec = measureSeconds {
        vOut.removeAll(keepingCapacity: true)
        try! Varint.decodePackedUInt32(vSlice, into: &vOut)
    }
    expect(vOut.count == 262_144 && vOut[0] == bigVarints[0] && vOut[262_143] == bigVarints[262_143], "256K 2-byte NEON packed varints decoded")

    // Also benchmark 1-byte NEON packed varints (vmovl_u8 -> vmovl_u16) and 64-byte SIMDKit countBytes & isAllASCII!
    let smallVarints = [UInt8](repeating: 42, count: 524_288)
    var v1Out: [UInt32] = []
    let v1Sec = measureSeconds {
        v1Out.removeAll(keepingCapacity: true)
        try! Varint.decodePackedUInt32(smallVarints.span, into: &v1Out)
    }
    expect(v1Out.count == 524_288 && v1Out[0] == 42 && v1Out[524_287] == 42, "512K 1-byte NEON packed varints decoded")

    var counted = 0
    let countSec = measureSeconds {
        for _ in 0..<8 { counted &+= smallVarints.span.bytes.countBytes { $0 .< 0x80 } }
    }
    expect(counted == 524_288 * 8, "SIMDKit 64-byte countBytes exact")

    var asciiOK = true
    let asciiSec = measureSeconds {
        for _ in 0..<8 { asciiOK = asciiOK && smallVarints.span.bytes.isAllASCII() }
    }
    expect(asciiOK, "SIMDKit 64-byte isAllASCII exact")

    func mbps(_ bytes: Int, _ sec: Double) -> Int {
        sec > 0 ? Int((Double(bytes) / (1024.0 * 1024.0)) / sec) : 0
    }

    print("PASS: ProtoParallel + Executors WorkerCheckout (\(count) msgs, \(stream.count) B across \(Parallel.cores) cores)")
    print("BENCH [Pure Embedded Swift]:")
    print("  Parallel ReverseEncode:    \(mbps(stream.count, encSec)) MB/s")
    print("  Parallel TypedDecode:      \(mbps(stream.count, decSec)) MB/s")
    print("  Parallel HyperVM Validate: \(mbps(stream.count, valSec)) MB/s (\(validatedFields) fields)")
    print("  NEON Base64SIMD Encode:    \(mbps(raw1M.count * 4, b64EncSec)) MB/s")
    print("  NEON Base64SIMD Decode:    \(mbps(b64Buf.count * 4, b64DecSec)) MB/s")
    print("  NEON 1-Byte PackedVarint:  \(mbps(smallVarints.count, v1Sec)) MB/s (524,288 ints)")
    print("  NEON 2-Byte PackedVarint:  \(mbps(vSlice.count, vSec)) MB/s (262,144 ints)")
    print("  SIMDKit 64B countBytes:    \(mbps(smallVarints.count * 8, countSec)) MB/s")
    print("  SIMDKit 64B isAllASCII:    \(mbps(smallVarints.count * 8, asciiSec)) MB/s")
}

private final class DoneSignal: Sendable {
    let flag = Atomic<Bool>(false)
}

@main struct ProtoTestsRunner {
    static func main() {
        testVarintsAndZigZag()
        testBase64SIMD()
        testTypedMessagesReverseAndUnknowns()
        testTableVMAndJSONAndEnvelopes()

        // Embedded Swift 6.5 has no asynchronous `main`, and elsewhere `main` is on the main actor, where a task could never run while this waits.
        let done = DoneSignal()
        Task { @concurrent in
            await testParallelAndBenchmarks()
            done.flag.store(true, ordering: .releasing)
        }
        while !done.flag.load(ordering: .acquiring) {}
        print("SWIFT-PROTO PURE EMBEDDED SWIFT VERIFICATION: ALL PASSED!")
    }
}
