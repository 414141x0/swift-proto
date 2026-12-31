import ProtoRuntime
import ProtoWire
import Testing

@Suite struct JSONTests {
    let table = try! CompiledTable.compile(MessageSchema("Test") {
        FieldDescriptor(number: 1, name: "a_float", kind: .float)
        FieldDescriptor(number: 2, name: "a_double", kind: .double)
        FieldDescriptor(number: 3, name: "text", kind: .string)
        FieldDescriptor(number: 4, name: "small", kind: .uint32)
        FieldDescriptor(number: 5, name: "large", kind: .sint64)
        FieldDescriptor(number: 6, name: "inside", kind: .message, isRepeated: true, fields: [FieldDescriptor(number: 1, name: "x", kind: .int32), FieldDescriptor(number: 2, name: "deep", kind: .message, fields: [FieldDescriptor(number: 1, name: "on", kind: .bool)])])
        FieldDescriptor(number: 7, name: "unknown_inside", kind: .message)
    })
    func back(_ json: String) throws(ProtoError) -> String {
        var arena = SlabArena()
        let wire = try HyperJSON.decodeToWire(json.utf8Span.span, table: table), message = try HyperParser.parse(bytes: wire.span, table: table, arena: &arena)
        return String(decoding: try HyperJSON.encode(message, in: arena), as: UTF8.self)
    }

    @Test func `values come back as they were`() throws {
        for json in [#"{"aDouble":1e+300}"#, #"{"aDouble":5e-324}"#, #"{"aFloat":0.1,"aDouble":0.1}"#, #"{"aDouble":"-Infinity"}"#, #"{"aFloat":"NaN"}"#, #"{"text":"\"\\\n\u0001é😀","small":4294967295,"large":"-9223372036854775808"}"#,
                     #"{"inside":[{"x":-1,"deep":{"on":true}},{}]}"#, "{}"] {
            let other = try back(json)
            #expect(other == json)
        }
    }
    @Test func `other ways to write them are understood`() throws {
        for (json, same) in [(#" { "a_double" : 1E5 , "nobody":[{"x":[1,"]"]}], "small":"12","text":"\u0041\ud83d\ude00\/" } "#, #"{"aDouble":100000.0,"text":"A😀/","small":12}"#), (#"{"large":-1.5e1,"small":null}"#, #"{"large":"-15"}"#)] {
            let other = try back(json)
            #expect(other == same)
        }
    }
    @Test func `what isn't right is refused`() {
        for json in ["", "{", "{}x", #"{"small":1,}"#, #"{"small":-1}"#, #"{"small":4294967296}"#, #"{"small":1.5}"#, #"{"small":01}"#, #"{"small":0x1}"#, #"{"small":"1 "}"#, #"{"small":1,"small":2}"#, #"{"aFloat":1e39}"#, #"{"aDouble":1e999}"#, #"{"aDouble":nan}"#,
                     #"{"text":"\ud83d"}"#, #"{"text":"\x"}"#, "{\"text\":\"\n\"}", #"{"text":1}"#, #"{"nobody":[1 2]}"#, #"{"nobody":tru}"#, #"{"unknownInside":{}}"#, #"{"inside":{}}"#, #"{"inside":[[]]}"#, #"{"inside":[null]}"#, #"{"aFloat":"nan"}"#, #"{"aDouble":" 1"}"#, #"{"aDouble":true}"#, "[]", "1", "null", #"{"nobody":"# + String(repeating: "[", count: 100_000)] {
            #expect(throws: ProtoError.self, "\(json.prefix(60))") { _ = try back(json) }
        }
    }
    @Test func `whole numbers are never rounded`() throws {
        for number in ["9007199254740993.0", "9007199254740993", "\"9007199254740993\"", "9.007199254740993e15", "90071992547409930e-1"] {
            let same = try back(#"{"large":"# + number + "}")
            #expect(same == #"{"large":"9007199254740993"}"#)
        }
        #expect(throws: ProtoError.self) { _ = try back(#"{"large":9007199254740993.5}"#) }
    }
    @Test func `any message comes back`() throws {
        var random = SystemRandomNumberGenerator()
        for _ in 0..<5000 {
            var writer = ReverseWireWriter(initialCapacity: 64)
            writer.writeSInt64(Int64(bitPattern: random.next()), fieldNumber: 5)
            writer.writeVarint(UInt64(random.next() as UInt32), fieldNumber: 4)
            writer.writeString(String(String.UnicodeScalarView((0..<Int.random(in: 1...20)).compactMap { _ in Unicode.Scalar(UInt32.random(in: 1...0x400)) })), fieldNumber: 3)
            let d = Double(bitPattern: random.next()), f = Float(bitPattern: random.next())
            writer.writeDouble(d.isFinite ? d : 1, fieldNumber: 2)
            writer.writeFloat(f.isFinite ? f : 1, fieldNumber: 1)
            let wire = writer.finish()
            var arena = SlabArena()
            let json = try HyperJSON.encode(try HyperParser.parse(bytes: wire.span, table: table, arena: &arena), in: arena)
            // It turns the order around, so twice gives the same.
            let once = try HyperJSON.decodeToWire(json.span, table: table)
            var second = SlabArena()
            let again = try HyperJSON.encode(try HyperParser.parse(bytes: once.span, table: table, arena: &second), in: second)
            #expect(json == again)
            #expect(once.count == wire.count && Set(once) == Set(wire))
        }
    }
    @Test func `text that isn't UTF-8 can't be JSON`() throws {
        // From the wire anything can come, but no message comes of this.
        let wire: [UInt8] = [26, 2, 0x61, 0xFF]
        #expect(throws: ProtoError.invalidUTF8) { var arena = SlabArena(); _ = try HyperParser.parse(bytes: wire.span, table: table, arena: &arena) }
        #expect(throws: ProtoError.self) { _ = try HyperJSON.decodeToWire(([UInt8](#"{"text":""#.utf8) + [0xFF, 0x22, 0x7D]).span, table: table) }
    }
    @Test func `checking looks into packed lists`() throws {
        let table = try CompiledTable.compile(MessageSchema("Lists") { FieldDescriptor(number: 1, name: "a", kind: .uint32, isRepeated: true); FieldDescriptor(number: 2, name: "b", kind: .float, isRepeated: true) })
        let right = try HyperParser.validate(bytes: ([10, 2, 0x80, 1, 18, 4, 0, 0, 0, 0] as [UInt8]).span, table: table)
        #expect(right == 2)
        for wire: [UInt8] in [[10, 1, 0x80], [18, 3, 0, 0, 0]] {
            #expect(throws: ProtoError.self) { _ = try HyperParser.validate(bytes: wire.span, table: table) }
        }
    }
    @Test func `a time is one that can be written`() throws {
        #expect(throws: ProtoError.self) { _ = try ProtoTimestamp(seconds: .min) }
        let first = try ProtoTimestamp(seconds: -62_135_596_800).rfc3339String, last = try ProtoTimestamp(seconds: 253_402_300_799, nanos: 999_999_999).rfc3339String
        #expect(first == "0001-01-01T00:00:00Z")
        #expect(last == "9999-12-31T23:59:59.999999999Z")
        // Seconds from the wire can be anything.
        let wire: [UInt8] = [8] + [UInt8](repeating: 0xFF, count: 9) + [1, 16] + [UInt8](repeating: 0xFF, count: 9) + [1]
        let strange = try? ProtoTimestamp(serializedBytes: wire)
        #expect(strange?.rfc3339String == nil)
    }
    @Test func `an envelope can't become larger than it says`() throws {
        let zeros = [UInt8](repeating: 0, count: 1_000_000)
        for kind in [ProtoCompression.none, .zlib, .rawDeflate, .brotli] {
            let packed = ProtoEnvelope.pack(zeros, compression: kind), whole = try ProtoEnvelope.unpack(packed.span).payload
            #expect(whole == zeros)
            #expect(throws: ProtoError.compressionFailed) { _ = try ProtoEnvelope.unpack(packed.span, maxUncompressedBytes: 999_999) }
            // The size begins at byte 5. Now it says that there is a little less.
            var lying = packed
            lying[5] -= 1
            #expect(throws: ProtoError.compressionFailed) { _ = try ProtoEnvelope.unpack(lying.span) }
        }
    }
}
