import Foundation
import CoreFoundation

/// A syntax-checked JSON number. The original token survives read/modify/write.
public struct JSONNumber: Sendable, Equatable {
    public let literal: String
    fileprivate init(_ literal: String) { self.literal = literal }

    /// Ordinary consumers can use a Double only when writing it back preserves
    /// the decimal value and integer identity. Unconsumed numbers stay opaque.
    public var exactDouble: Double? {
        guard let value = Double(literal), value.isFinite,
              value.rounded(.towardZero) != value || abs(value) <= 9_007_199_254_740_991,
              let decimal = Self.decimal(literal), decimal == Self.decimal(String(value)) else { return nil }
        return value
    }

    private static func decimal(_ token: String) -> String? {
        let negative = token.hasPrefix("-")
        let parts = token.drop(while: { $0 == "-" }).split(whereSeparator: { $0 == "e" || $0 == "E" })
        let mantissa = parts[0]
        let fraction = mantissa.firstIndex(of: ".").map {
            mantissa.distance(from: mantissa.index(after: $0), to: mantissa.endIndex)
        } ?? 0
        var digits = mantissa.filter { $0 != "." }.drop(while: { $0 == "0" })
        if digits.isEmpty { return negative ? "-0" : "0" }
        guard let exponent = parts.count == 2 ? Int(parts[1]) : 0 else { return nil }
        var (shift, overflow) = exponent.subtractingReportingOverflow(fraction)
        guard !overflow else { return nil }
        while digits.last == "0" {
            digits = digits.dropLast()
            (shift, overflow) = shift.addingReportingOverflow(1)
            guard !overflow else { return nil }
        }
        return (negative ? "-" : "") + String(digits) + "e" + String(shift)
    }
}

/// Builder protocol for single-pass decoding directly into caller-owned value trees.
public protocol JSONValueBuilder {
    associatedtype Value
    associatedtype ObjectBuilder
    static func makeNull() -> Value
    static func makeBool(_ value: Bool) -> Value
    static func makeNumber(_ number: JSONNumber) -> Value
    static func makeString(_ value: String) -> Value
    static func makeArray(_ values: [Value]) -> Value
    static func makeObjectBuilder() -> ObjectBuilder
    static func setObjectField(_ key: String, value: Value, in builder: inout ObjectBuilder)
    static func finishObject(_ builder: ObjectBuilder) -> Value
}

/// Dictionary JSON for external documents. Repeated members always use the
/// last value; callers own byte budgets and validate only the fields they use.
public enum JSONObject {
    public enum Error: Swift.Error { case invalidJSON }

    /// Exact object members in insertion order; updating a key keeps its place.
    /// Swift String dictionary equality normalizes keys.
    public struct Fields: Sequence {
        public typealias Element = (key: String, value: Any)
        private var members: [Data: Any] = [:]
        private var order: [Data] = []
        public init() {}
        public subscript(_ key: String) -> Any? {
            get { members[Data(key.utf8)] }
            set {
                let key = Data(key.utf8)
                if let newValue {
                    if members.updateValue(newValue, forKey: key) == nil { order.append(key) }
                } else if members.removeValue(forKey: key) != nil {
                    order.removeAll { $0 == key }
                }
            }
        }
        public var count: Int { members.count }
        public func makeIterator() -> AnyIterator<Element> {
            var iterator = order.makeIterator()
            return AnyIterator {
                guard let key = iterator.next() else { return nil }
                return (String(decoding: key, as: UTF8.self), self.members[key]!)
            }
        }
    }

    private enum AnyValueBuilder: JSONValueBuilder {
        static func makeNull() -> Any { NSNull() }
        static func makeBool(_ value: Bool) -> Any { NSNumber(value: value) }
        static func makeNumber(_ number: JSONNumber) -> Any { number }
        static func makeString(_ value: String) -> Any { value }
        static func makeArray(_ values: [Any]) -> Any { values }
        static func makeObjectBuilder() -> Fields { Fields() }
        static func setObjectField(_ key: String, value: Any, in builder: inout Fields) {
            builder[key] = value
        }
        static func finishObject(_ builder: Fields) -> Any { builder }
    }

    /// Single-pass strict UTF-8 JSON parser writing directly into a typed builder.
    public static func parse<Builder: JSONValueBuilder>(
        _ data: Data,
        maximumDepth: Int = 511,
        builder: Builder.Type
    ) throws -> Builder.Value {
        try data.withUnsafeBytes { rawBuffer in
            let bytes = rawBuffer.bindMemory(to: UInt8.self)
            var parser = Parser<Builder>(bytes: bytes, maximumDepth: maximumDepth)
            if bytes.count >= 3, bytes[0] == 0xEF, bytes[1] == 0xBB, bytes[2] == 0xBF {
                parser.offset = 3
            }
            let value = try parser.value(depth: 0)
            parser.space()
            guard parser.offset == bytes.count else { throw Error.invalidJSON }
            return value
        }
    }

    /// Exact raw JSON, including scalar roots, numeric tokens and UTF-8 keys.
    public static func decodeValue(_ data: Data, maximumDepth: Int = 511) throws -> Any {
        try parse(data, maximumDepth: maximumDepth, builder: AnyValueBuilder.self)
    }

    /// A Foundation projection for DTO consumers. Retained documents must use
    /// decodeValue; a String dictionary cannot retain distinct UTF-8 spellings.
    public static func decode(_ data: Data) throws -> [String: Any] {
        guard let fields = try decodeValue(data) as? Fields else { throw Error.invalidJSON }
        func project(_ value: Any) -> Any {
            if let fields = value as? Fields {
                var result: [String: Any] = [:]
                for (key, value) in fields { result[key] = project(value) }
                return result
            }
            if let values = value as? [Any] { return values.map(project) }
            if let number = value as? JSONNumber {
                if let value = Int64(number.literal) { return NSNumber(value: value) }
                if let value = UInt64(number.literal) { return NSNumber(value: value) }
                if let value = number.exactDouble { return NSNumber(value: value) }
            }
            return value
        }
        return project(fields) as! [String: Any]
    }

    @inline(__always)
    private static func asciiHexLower(_ nibble: UInt8) -> UInt8 {
        nibble < 10 ? (0x30 + nibble) : (0x61 + nibble - 10)
    }

    private static func appendEscapedBuffer(_ buffer: UnsafeBufferPointer<UInt8>, to bytes: inout Data) {
        var spanStart = 0
        let count = buffer.count
        guard let base = buffer.baseAddress else { return }
        for index in 0..<count {
            let byte = buffer[index]
            if byte == 0x22 || byte == 0x5C || byte < 0x20 {
                if index > spanStart {
                    bytes.append(base + spanStart, count: index - spanStart)
                }
                switch byte {
                case 0x22: bytes.append(0x5C); bytes.append(0x22)
                case 0x5C: bytes.append(0x5C); bytes.append(0x5C)
                case 0x08: bytes.append(0x5C); bytes.append(0x62)
                case 0x09: bytes.append(0x5C); bytes.append(0x74)
                case 0x0A: bytes.append(0x5C); bytes.append(0x6E)
                case 0x0C: bytes.append(0x5C); bytes.append(0x66)
                case 0x0D: bytes.append(0x5C); bytes.append(0x72)
                default:
                    bytes.append(0x5C)
                    bytes.append(0x75)
                    bytes.append(0x30)
                    bytes.append(0x30)
                    bytes.append(asciiHexLower(byte >> 4))
                    bytes.append(asciiHexLower(byte & 0x0F))
                }
                spanStart = index + 1
            }
        }
        if count > spanStart {
            bytes.append(base + spanStart, count: count - spanStart)
        }
    }

    /// Appends a JSON-escaped UTF-8 string literal without escaping forward slashes.
    public static func appendEscapedString(_ text: String, to bytes: inout Data) {
        bytes.append(0x22)
        let utf8 = text.utf8
        if utf8.withContiguousStorageIfAvailable({ appendEscapedBuffer($0, to: &bytes) }) == nil {
            let copy = Array(utf8)
            copy.withUnsafeBufferPointer { appendEscapedBuffer($0, to: &bytes) }
        }
        bytes.append(0x22)
    }

    /// Appends a finite Double in JSON number syntax, preserving safe integers without `.0`.
    public static func appendFiniteDouble(_ value: Double, to bytes: inout Data) throws {
        guard value.isFinite else { throw Error.invalidJSON }
        if value == 0 {
            if value.sign == .minus { bytes.append(0x2D) }
            bytes.append(0x30)
        } else if value.rounded(.towardZero) == value, abs(value) <= 9_007_199_254_740_991 {
            bytes.append(contentsOf: String(Int64(value)).utf8)
        } else {
            bytes.append(contentsOf: String(value).utf8)
        }
    }

    /// Used when forwarding parsed metadata, including opaque number literals.
    /// Own-format dictionaries can continue to use Foundation's encoder.
    public static func encode(_ value: Any) throws -> Data {
        var bytes = Data()
        func write(_ value: Any, depth: Int) throws {
            // Preserve Foundation's nesting resource boundary for recursive I/O.
            guard depth < 512 else { throw Error.invalidJSON }
            if let object = value as? Fields {
                bytes.append(0x7B)
                for (index, field) in object.sorted(by: { $0.key.utf8.lexicographicallyPrecedes($1.key.utf8) }).enumerated() {
                    if index > 0 { bytes.append(0x2C) }
                    appendEscapedString(field.key, to: &bytes)
                    bytes.append(0x3A)
                    try write(field.value, depth: depth + 1)
                }
                bytes.append(0x7D)
            } else if let object = value as? [String: Any] {
                bytes.append(0x7B)
                for (index, key) in object.keys.sorted(by: { $0.utf8.lexicographicallyPrecedes($1.utf8) }).enumerated() {
                    if index > 0 { bytes.append(0x2C) }
                    appendEscapedString(key, to: &bytes)
                    bytes.append(0x3A)
                    try write(object[key]!, depth: depth + 1)
                }
                bytes.append(0x7D)
            } else if let array = value as? [Any] {
                bytes.append(0x5B)
                for (index, child) in array.enumerated() {
                    if index > 0 { bytes.append(0x2C) }
                    try write(child, depth: depth + 1)
                }
                bytes.append(0x5D)
            } else if let text = value as? String {
                appendEscapedString(text, to: &bytes)
            } else if let number = value as? JSONNumber {
                bytes.append(contentsOf: number.literal.utf8)
            } else if let number = value as? NSNumber {
                guard number.doubleValue.isFinite else { throw Error.invalidJSON }
                let text = CFGetTypeID(number) == CFBooleanGetTypeID()
                    ? (number.boolValue ? "true" : "false") : number.stringValue
                bytes.append(contentsOf: text.utf8)
            } else if value is NSNull {
                bytes.append(contentsOf: "null".utf8)
            } else { throw Error.invalidJSON }
        }
        try write(value, depth: 0)
        return bytes
    }

    private struct Parser<Builder: JSONValueBuilder> {
        let bytes: UnsafeBufferPointer<UInt8>
        let maximumDepth: Int
        var offset = 0

        mutating func space() {
            while offset < bytes.count {
                let b = bytes[offset]
                if b == 0x20 || b == 0x09 || b == 0x0A || b == 0x0D { offset += 1 }
                else { break }
            }
        }

        mutating func take(_ byte: UInt8) -> Bool {
            space()
            guard offset < bytes.count, bytes[offset] == byte else { return false }
            offset += 1
            return true
        }

        @inline(__always)
        private func utf8SequenceLength(at index: Int) throws -> Int {
            let b0 = bytes[index]
            if b0 >= 0xC2 && b0 <= 0xDF {
                guard index + 1 < bytes.count, (bytes[index + 1] & 0xC0) == 0x80 else {
                    throw Error.invalidJSON
                }
                return 2
            }
            if b0 == 0xE0 {
                guard index + 2 < bytes.count,
                      bytes[index + 1] >= 0xA0 && bytes[index + 1] <= 0xBF,
                      (bytes[index + 2] & 0xC0) == 0x80 else {
                    throw Error.invalidJSON
                }
                return 3
            }
            if (b0 >= 0xE1 && b0 <= 0xEC) || (b0 >= 0xEE && b0 <= 0xEF) {
                guard index + 2 < bytes.count,
                      (bytes[index + 1] & 0xC0) == 0x80,
                      (bytes[index + 2] & 0xC0) == 0x80 else {
                    throw Error.invalidJSON
                }
                return 3
            }
            if b0 == 0xED {
                guard index + 2 < bytes.count,
                      bytes[index + 1] >= 0x80 && bytes[index + 1] <= 0x9F,
                      (bytes[index + 2] & 0xC0) == 0x80 else {
                    throw Error.invalidJSON
                }
                return 3
            }
            if b0 == 0xF0 {
                guard index + 3 < bytes.count,
                      bytes[index + 1] >= 0x90 && bytes[index + 1] <= 0xBF,
                      (bytes[index + 2] & 0xC0) == 0x80,
                      (bytes[index + 3] & 0xC0) == 0x80 else {
                    throw Error.invalidJSON
                }
                return 4
            }
            if b0 >= 0xF1 && b0 <= 0xF3 {
                guard index + 3 < bytes.count,
                      (bytes[index + 1] & 0xC0) == 0x80,
                      (bytes[index + 2] & 0xC0) == 0x80,
                      (bytes[index + 3] & 0xC0) == 0x80 else {
                    throw Error.invalidJSON
                }
                return 4
            }
            if b0 == 0xF4 {
                guard index + 3 < bytes.count,
                      bytes[index + 1] >= 0x80 && bytes[index + 1] <= 0x8F,
                      (bytes[index + 2] & 0xC0) == 0x80,
                      (bytes[index + 3] & 0xC0) == 0x80 else {
                    throw Error.invalidJSON
                }
                return 4
            }
            throw Error.invalidJSON
        }

        mutating func string() throws -> String {
            guard take(0x22) else { throw Error.invalidJSON }
            let contentStart = offset
            while offset < bytes.count {
                let byte = bytes[offset]
                if byte == 0x22 {
                    let end = offset
                    offset += 1
                    if contentStart == end { return "" }
                    return String(decoding: UnsafeBufferPointer(rebasing: bytes[contentStart..<end]), as: UTF8.self)
                }
                if byte == 0x5C {
                    return try escapedString(prefixStart: contentStart)
                }
                if byte < 0x20 { throw Error.invalidJSON }
                if byte < 0x80 {
                    offset += 1
                } else {
                    offset += try utf8SequenceLength(at: offset)
                }
            }
            throw Error.invalidJSON
        }

        private mutating func escapedString(prefixStart: Int) throws -> String {
            var out: [UInt8] = []
            out.reserveCapacity((offset - prefixStart) + 16)
            if offset > prefixStart {
                out.append(contentsOf: bytes[prefixStart..<offset])
            }
            while offset < bytes.count {
                let byte = bytes[offset]
                if byte == 0x22 {
                    offset += 1
                    return out.isEmpty ? "" : String(decoding: out, as: UTF8.self)
                }
                if byte == 0x5C {
                    offset += 1
                    guard offset < bytes.count else { throw Error.invalidJSON }
                    switch bytes[offset] {
                    case 0x22: out.append(0x22); offset += 1
                    case 0x5C: out.append(0x5C); offset += 1
                    case 0x2F: out.append(0x2F); offset += 1
                    case 0x62: out.append(0x08); offset += 1
                    case 0x66: out.append(0x0C); offset += 1
                    case 0x6E: out.append(0x0A); offset += 1
                    case 0x72: out.append(0x0D); offset += 1
                    case 0x74: out.append(0x09); offset += 1
                    case 0x75:
                        offset += 1
                        let firstUnit = try parseHex4()
                        let scalarValue: UInt32
                        if (0xD800...0xDBFF).contains(firstUnit) {
                            guard offset + 6 <= bytes.count,
                                  bytes[offset] == 0x5C,
                                  bytes[offset + 1] == 0x75 else {
                                throw Error.invalidJSON
                            }
                            offset += 2
                            let secondUnit = try parseHex4()
                            guard (0xDC00...0xDFFF).contains(secondUnit) else {
                                throw Error.invalidJSON
                            }
                            scalarValue = 0x10000 + ((UInt32(firstUnit - 0xD800) << 10) | UInt32(secondUnit - 0xDC00))
                        } else if (0xDC00...0xDFFF).contains(firstUnit) {
                            throw Error.invalidJSON
                        } else {
                            scalarValue = UInt32(firstUnit)
                        }
                        guard let scalar = Unicode.Scalar(scalarValue) else { throw Error.invalidJSON }
                        for u8 in scalar.utf8 { out.append(u8) }
                    default:
                        throw Error.invalidJSON
                    }
                } else if byte < 0x20 {
                    throw Error.invalidJSON
                } else if byte < 0x80 {
                    out.append(byte)
                    offset += 1
                } else {
                    let length = try utf8SequenceLength(at: offset)
                    out.append(contentsOf: bytes[offset..<(offset + length)])
                    offset += length
                }
            }
            throw Error.invalidJSON
        }

        private mutating func parseHex4() throws -> UInt16 {
            guard offset + 4 <= bytes.count else { throw Error.invalidJSON }
            var result: UInt16 = 0
            for _ in 0..<4 {
                let byte = bytes[offset]
                offset += 1
                let digit: UInt16
                if byte >= 0x30 && byte <= 0x39 {
                    digit = UInt16(byte - 0x30)
                } else if byte >= 0x41 && byte <= 0x46 {
                    digit = UInt16(byte - 0x41 + 10)
                } else if byte >= 0x61 && byte <= 0x66 {
                    digit = UInt16(byte - 0x61 + 10)
                } else {
                    throw Error.invalidJSON
                }
                result = (result << 4) | digit
            }
            return result
        }

        mutating func value(depth: Int) throws -> Builder.Value {
            space()
            // As in Foundation, bound recursive stack use, not key names or
            // node counts. The caller already bounds the whole byte buffer.
            guard depth <= maximumDepth, offset < bytes.count else { throw Error.invalidJSON }
            switch bytes[offset] {
            case 0x22: return Builder.makeString(try string())
            case 0x7B:
                offset += 1
                var object = Builder.makeObjectBuilder()
                if take(0x7D) { return Builder.finishObject(object) }
                repeat {
                    let key = try string()
                    guard take(0x3A) else { throw Error.invalidJSON }
                    let memberValue = try value(depth: depth + 1)
                    Builder.setObjectField(key, value: memberValue, in: &object)
                } while take(0x2C)
                guard take(0x7D) else { throw Error.invalidJSON }
                return Builder.finishObject(object)
            case 0x5B:
                offset += 1
                var array: [Builder.Value] = []
                if take(0x5D) { return Builder.makeArray(array) }
                repeat { array.append(try value(depth: depth + 1)) } while take(0x2C)
                guard take(0x5D) else { throw Error.invalidJSON }
                return Builder.makeArray(array)
            case 0x6E:
                guard offset + 4 <= bytes.count,
                      bytes[offset + 1] == 0x75, bytes[offset + 2] == 0x6C, bytes[offset + 3] == 0x6C else {
                    throw Error.invalidJSON
                }
                offset += 4
                return Builder.makeNull()
            case 0x74:
                guard offset + 4 <= bytes.count,
                      bytes[offset + 1] == 0x72, bytes[offset + 2] == 0x75, bytes[offset + 3] == 0x65 else {
                    throw Error.invalidJSON
                }
                offset += 4
                return Builder.makeBool(true)
            case 0x66:
                guard offset + 5 <= bytes.count,
                      bytes[offset + 1] == 0x61, bytes[offset + 2] == 0x6C, bytes[offset + 3] == 0x73, bytes[offset + 4] == 0x65 else {
                    throw Error.invalidJSON
                }
                offset += 5
                return Builder.makeBool(false)
            default:
                return Builder.makeNumber(try number())
            }
        }

        mutating func digits() -> Int {
            let start = offset
            while offset < bytes.count, bytes[offset] >= 0x30 && bytes[offset] <= 0x39 { offset += 1 }
            return offset - start
        }

        mutating func number() throws -> JSONNumber {
            let start = offset
            if bytes[offset] == 0x2D { offset += 1 }
            guard offset < bytes.count else { throw Error.invalidJSON }
            if bytes[offset] == 0x30 { offset += 1 }
            else {
                guard bytes[offset] >= 0x31 && bytes[offset] <= 0x39, digits() > 0 else { throw Error.invalidJSON }
            }
            if offset < bytes.count, bytes[offset] == 0x2E {
                offset += 1
                guard digits() > 0 else { throw Error.invalidJSON }
            }
            if offset < bytes.count, bytes[offset] == 0x65 || bytes[offset] == 0x45 {
                offset += 1
                if offset < bytes.count, bytes[offset] == 0x2B || bytes[offset] == 0x2D { offset += 1 }
                guard digits() > 0 else { throw Error.invalidJSON }
            }
            return JSONNumber(String(decoding: UnsafeBufferPointer(rebasing: bytes[start..<offset]), as: UTF8.self))
        }
    }
}

public extension JSONObject.Fields {
    func fields(_ key: String) -> JSONObject.Fields? { self[key] as? JSONObject.Fields }
    func string(_ key: String) -> String? { self[key] as? String }
    func bool(_ key: String) -> Bool? {
        guard let number = self[key] as? NSNumber, CFGetTypeID(number) == CFBooleanGetTypeID() else { return nil }
        return number.boolValue
    }
    func double(_ key: String) -> Double? { (self[key] as? JSONNumber)?.exactDouble }
    func int(_ key: String) -> Int? {
        guard let value = double(key), value.rounded(.towardZero) == value else { return nil }
        return Int(exactly: value)
    }
    func int64(_ key: String) -> Int64? {
        guard let value = double(key), abs(value) <= 9_007_199_254_740_991 else { return nil }
        return Int64(exactly: value)
    }
    func stringArray(_ key: String) -> [String]? { (self[key] as? [Any])?.compactMap { $0 as? String } }
    func stringDictionary(_ key: String) -> [String: String] {
        guard let fields = fields(key) else { return [:] }
        return Dictionary(uniqueKeysWithValues: fields.compactMap { key, value in
            guard let string = value as? String else { return nil }
            return (key, string)
        })
    }
}

public extension JSONObject {
    static func normalizeSubset(_ items: [String], allowed: [String], appendMissing: Bool) -> [String] {
        var result: [String] = []
        for item in items where allowed.contains(item) && !result.contains(item) { result.append(item) }
        if appendMissing { result.append(contentsOf: allowed.filter { !result.contains($0) }) }
        return result
    }
}

public extension JSONObject {
    static func dict(_ raw: Any?) -> JSONObject.Fields? { raw as? JSONObject.Fields }
    static func str(_ raw: Any?) -> String? { raw as? String }
    static func bool(_ raw: Any?) -> Bool? {
        guard let num = raw as? NSNumber, CFGetTypeID(num) == CFBooleanGetTypeID() else { return nil }
        return num.boolValue
    }
    static func int(_ raw: Any?) -> Int? {
        guard let value = double(raw), value.rounded(.towardZero) == value else { return nil }
        return Int(exactly: value)
    }
    static func int64(_ raw: Any?) -> Int64? {
        guard let value = double(raw), abs(value) <= 9_007_199_254_740_991 else { return nil }
        return Int64(exactly: value)
    }
    static func double(_ raw: Any?) -> Double? {
        (raw as? JSONNumber)?.exactDouble
    }
    static func strArray(_ raw: Any?) -> [String]? {
        guard let arr = raw as? [Any] else { return nil }
        return arr.compactMap { $0 as? String }
    }
    static func strDict(_ raw: Any?) -> [String: String] {
        guard let obj = raw as? JSONObject.Fields else { return [:] }
        var out: [String: String] = [:]
        for (k, v) in obj {
            if let s = v as? String { out[k] = s }
        }
        return out
    }
}
