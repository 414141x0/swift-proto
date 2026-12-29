// BatchCodec.swift — Multi-core parallel Protocol Buffers batch decoding, encoding,
// broker-grade schema validation, and columnar projection powered by `swift-parallel`,
// `swift-executors`, and per-worker zero-contention `WorkerCheckout` arenas.

public import Executors
public import Parallel
public import ProtoRuntime
public import ProtoWire

/// Multi-core Protocol Buffers batch processing built on `swift-parallel` and `swift-executors`.
///
/// Combines:
/// - **Linear frame indexing** (`ProtoEnvelope.indexDelimitedStream`)
/// - **Per-worker zero-contention `WorkerCheckout<SlabArena>` & `WorkerCheckout<ReverseWireWriter>`**
///   so workers recycle warm L1/L2 arenas with zero heap allocation per message
/// - **Dynamic range stealing** via `swift-parallel`'s `Range<Int>.concurrentMap`
public enum ProtoBatch {
    /// Per-worker cache-line-isolated reusable `SlabArena` desk.
    private static let workerArenas = WorkerCheckout { SlabArena(capacity: 32 * 1024) }

    /// Per-worker cache-line-isolated reusable `ReverseWireWriter` desk.
    private static let workerWriters = WorkerCheckout { ReverseWireWriter(initialCapacity: 4096) }

    /// Installs `swift-executors`'s work-stealing thread pool for Swift concurrency tasks,
    /// optionally capping the fast-core worker count.
    public static func installWorkStealingExecutor(workerLimit: Int? = nil) {
        Executors.install()
        if let workerLimit {
            Executors.limit = workerLimit
        }
    }

    /// Restores the default system task executor.
    public static func uninstallWorkStealingExecutor() {
        Executors.uninstall()
    }

    /// Current worker telemetry from `swift-executors` (completed jobs, steals, wakeups).
    public static var executorCounts: Executors.Counts {
        Executors.counts
    }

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
