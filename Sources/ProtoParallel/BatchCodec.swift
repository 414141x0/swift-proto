// Streams of messages, on all cores.

import Executors
public import Parallel
public import ProtoRuntime
public import ProtoWire

/// Reads and writes streams of messages, each with its length in front, on all cores.
public enum ProtoBatch {
    /// One for each worker, so they don't need memory for each message.
    private static let workerWriters = WorkerCheckout { ReverseWireWriter(initialCapacity: 4096) }

    /// Decodes a length-delimited Protobuf stream (`varint(len) || payload`) into typed messages
    /// concurrently across `workers` CPU cores via `Parallel` (`Range<Int>.concurrentMap`).
    public static func decodeDelimited<M: ProtoMessage>(
        _ type: M.Type = M.self,
        from stream: [UInt8],
        workers: Int = Parallel.cores
    ) async throws(ProtoError) -> [M] {
        let ranges = try ProtoEnvelope.indexDelimitedStream(stream.span)
        guard !ranges.isEmpty else { return [] }
        return try await ranges.indices.concurrentMap(atLeast: 8, workers: workers) { (i) throws(ProtoError) -> M in
            let r = ranges[i]
            return try M(serializedBytes: stream.span.extracting(r.range))
        }
    }

    /// Encodes a batch of typed messages concurrently across CPU cores using per-worker
    /// `WorkerCheckout<ReverseWireWriter>` (zero per-message writer allocation!) and concatenates
    /// them into one length-delimited stream.
    public static func encodeDelimited<M: ProtoMessage>(
        _ messages: [M],
        workers: Int = Parallel.cores
    ) async throws(ProtoError) -> [UInt8] {
        guard !messages.isEmpty else { return [] }
        let writers = workerWriters
        let encoded = try await messages.indices.concurrentMap(atLeast: 8, workers: workers) { (i) throws(ProtoError) -> [UInt8] in
            try writers.withResource { writer throws(ProtoError) -> [UInt8] in
                writer.reset()
                let msg = messages[i]
                if !msg.unknownFields.isEmpty {
                    writer.prependRawBytes(msg.unknownFields.rawBytes.span)
                }
                try msg.encodeReverse(into: &writer)
                return writer.copyBytes()
            }
        }
        var totalBytes = 0
        for part in encoded {
            totalBytes &+= Varint.encodedSize(UInt64(part.count)) &+ part.count
        }
        var out: [UInt8] = []
        out.reserveCapacity(totalBytes)
        var lenBuf = InlineArray<10, UInt8>(repeating: 0)
        for part in encoded {
            let n = Varint.encodeToInline(UInt64(part.count), into: &lenBuf)
            for k in 0..<n { out.append(lenBuf[k]) }
            out += part
        }
        return out
    }

    /// Broker-grade parallel validation: validates every message in a length-delimited stream
    /// against a compiled ``CompiledTable`` across CPU cores via typed-throws `concurrentReduce`
    /// with zero heap allocations and zero cross-core ARC contention (`HyperParser.validate`).
    public static func validateDelimited(
        stream: [UInt8],
        table: CompiledTable,
        workers: Int = Parallel.cores
    ) async throws(ProtoError) -> Int {
        let ranges = try ProtoEnvelope.indexDelimitedStream(stream.span)
        guard !ranges.isEmpty else { return 0 }
        return try await ranges.indices.concurrentReduce(into: 0, atLeast: 64, workers: workers, { (acc, i) throws(ProtoError) in
            acc &+= try HyperParser.validate(bytes: stream.span.extracting(ranges[i].range), table: table)
        }, combine: { $0 &+= $1 })
    }

    /// Columnar projection: extracts one scalar field (`uint64`/`int64`/`int32`/`bool`/`double`/`fixed64`)
    /// from every message in a delimited stream concurrently across CPU cores with zero arena/ARC overhead.
    public static func projectScalarField(
        stream: [UInt8],
        table: CompiledTable,
        fieldNumber: UInt32,
        workers: Int = Parallel.cores
    ) async throws(ProtoError) -> [UInt64] {
        let ranges = try ProtoEnvelope.indexDelimitedStream(stream.span)
        guard !ranges.isEmpty else { return [] }
        let op = table.lookup(fieldNumber: fieldNumber)
        guard !op.isEmpty else { return [UInt64](repeating: 0, count: ranges.count) }
        let kind = op.kind
        return try await ranges.indices.concurrentMap(atLeast: 64, workers: workers) { (i) throws(ProtoError) -> UInt64 in
            try HyperParser.projectScalar(bytes: stream.span.extracting(ranges[i].range), targetField: fieldNumber, targetKind: kind)
        }
    }
}
