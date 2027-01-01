import Foundation
import MeowJSON

public enum RuntimeJSONError: Error, Sendable, Equatable { case invalidJSON }

/// One JSON syntax owner; business consumers select their required fields.
/// Unconsumed numbers and UTF-8 member identities survive forwarding exactly.
public enum RuntimeJSON {
    private enum ValueBuilder: JSONValueBuilder {
        static func makeNull() -> RuntimeValue { .null }
        static func makeBool(_ value: Bool) -> RuntimeValue { .bool(value) }
        static func makeNumber(_ number: JSONNumber) -> RuntimeValue {
            number.exactDouble.map(RuntimeValue.number) ?? .exactNumber(number)
        }
        static func makeString(_ value: String) -> RuntimeValue { .string(value) }
        static func makeArray(_ values: [RuntimeValue]) -> RuntimeValue { .array(values) }
        static func makeObjectBuilder() -> RuntimeObject { RuntimeObject() }
        static func setObjectField(_ key: String, value: RuntimeValue, in builder: inout RuntimeObject) {
            builder[key] = value
        }
        static func finishObject(_ builder: RuntimeObject) -> RuntimeValue { .object(builder) }
    }

    public static func decode(_ data: Data) throws -> RuntimeValue { try parse(data, maximumDepth: 64) }

    private static func parse(_ data: Data, maximumDepth: Int) throws -> RuntimeValue {
        do {
            return try JSONObject.parse(data, maximumDepth: maximumDepth, builder: ValueBuilder.self)
        } catch {
            throw RuntimeJSONError.invalidJSON
        }
    }

    public static func encode(_ value: RuntimeValue) throws -> Data {
        var bytes = Data()
        func write(_ value: RuntimeValue, depth: Int) throws {
            guard depth <= 64 else { throw RuntimeJSONError.invalidJSON }
            switch value {
            case .null:
                bytes.append(contentsOf: "null".utf8)
            case .bool(let flag):
                bytes.append(contentsOf: (flag ? "true" : "false").utf8)
            case .number(let number):
                do { try JSONObject.appendFiniteDouble(number, to: &bytes) }
                catch { throw RuntimeJSONError.invalidJSON }
            case .exactNumber(let number):
                bytes.append(contentsOf: number.literal.utf8)
            case .string(let text):
                JSONObject.appendEscapedString(text, to: &bytes)
            case .array(let values):
                bytes.append(0x5B)
                for (index, child) in values.enumerated() {
                    if index > 0 { bytes.append(0x2C) }
                    try write(child, depth: depth + 1)
                }
                bytes.append(0x5D)
            case .object(let fields):
                bytes.append(0x7B)
                let sorted = fields.sorted(by: { $0.key.utf8.lexicographicallyPrecedes($1.key.utf8) })
                for (index, field) in sorted.enumerated() {
                    if index > 0 { bytes.append(0x2C) }
                    JSONObject.appendEscapedString(field.key, to: &bytes)
                    bytes.append(0x3A)
                    try write(field.value, depth: depth + 1)
                }
                bytes.append(0x7D)
            }
        }
        try write(value, depth: 0)
        return bytes
    }

    static func envelope(_ data: Data) throws -> RuntimeValue { try parse(data, maximumDepth: 65) }
}
