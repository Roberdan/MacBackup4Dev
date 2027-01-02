import CoreFoundation
import Foundation

/// Any JSON, as a site published it. Reading what is not there gives `.null`, never an error.
enum WebsiteJSONValue: Codable, Equatable {
    case null, bool(Bool), int(Int64), number(Double), string(String)
    case array([WebsiteJSONValue]), object([String: WebsiteJSONValue])

    /// Nil when it is not valid JSON.
    init?(_ data: Data) {
        guard let value = try? JSONSerialization.jsonObject(with: data, options: .fragmentsAllowed) else { return nil }
        self.init(any: value)
    }

    private init(any value: Any) {
        switch value {
        case let text as String: self = .string(text)
        case let number as NSNumber:
            if CFGetTypeID(number) == CFBooleanGetTypeID() { self = .bool(number.boolValue) }
            else if !CFNumberIsFloatType(number), let whole = Int64(number.stringValue) { self = .int(whole) }
            else { self = .number(number.doubleValue) }
        case let list as [Any]: self = .array(list.map { .init(any: $0) })
        case let object as [String: Any]: self = .object(object.mapValues { .init(any: $0) })
        default: self = .null
        }
    }

    init(from decoder: Decoder) throws {
        let value = try decoder.singleValueContainer()
        if value.decodeNil() { self = .null }
        else if let object = try? value.decode([String: WebsiteJSONValue].self) { self = .object(object) }
        else if let text = try? value.decode(String.self) { self = .string(text) }
        else if let list = try? value.decode([WebsiteJSONValue].self) { self = .array(list) }
        else if let bool = try? value.decode(Bool.self) { self = .bool(bool) }
        else if let whole = try? value.decode(Int64.self) { self = .int(whole) }
        else { self = .number(try value.decode(Double.self)) }
    }

    func encode(to encoder: Encoder) throws {
        var value = encoder.singleValueContainer()
        switch self {
        case .null: try value.encodeNil()
        case .bool(let bool): try value.encode(bool)
        case .int(let whole): try value.encode(whole)
        case .number(let number): try value.encode(number)
        case .string(let text): try value.encode(text)
        case .array(let list): try value.encode(list)
        case .object(let object): try value.encode(object)
        }
    }

    subscript(_ key: String) -> WebsiteJSONValue {
        if case .object(let object) = self { return object[key] ?? .null }
        return .null
    }

    var isNull: Bool { self == .null }
    var string: String? { if case .string(let text) = self { return text } else { return nil } }
    var bool: Bool? { if case .bool(let bool) = self { return bool } else { return nil } }
    var array: [WebsiteJSONValue]? { if case .array(let list) = self { return list } else { return nil } }
    var strings: [String]? { array.map { $0.compactMap(\.string) } }
    var number: Double? {
        switch self {
        case .int(let whole): return Double(whole)
        case .number(let number): return number
        default: return nil
        }
    }

    /// Without the values of these names, at any depth.
    func removing(_ names: Set<String>) -> WebsiteJSONValue {
        switch self {
        case .array(let list): return .array(list.map { $0.removing(names) })
        case .object(let object):
            return .object(object.filter { !names.contains($0.key.lowercased()) }.mapValues { $0.removing(names) })
        default: return self
        }
    }

    /// The object assigned to `name` in a script: `name = {…};`.
    init?(assignedTo name: String, in script: String) {
        guard let found = script.range(of: name) else { return nil }
        let rest = script[found.upperBound...].drop(while: \.isWhitespace)
        guard rest.first == "=" else { return nil }
        let bytes = Array(rest.dropFirst().drop(while: \.isWhitespace).utf8)
        guard bytes.first == UInt8(ascii: "{") else { return nil }
        var depth = 0, isInString = false, index = 0
        while index < bytes.count {
            switch bytes[index] {
            case UInt8(ascii: "\\") where isInString: index += 1
            case UInt8(ascii: "\""): isInString.toggle()
            case UInt8(ascii: "{") where !isInString: depth += 1
            case UInt8(ascii: "}") where !isInString:
                depth -= 1
                if depth == 0 {
                    self.init(Data(bytes[...index]))
                    return
                }
            default: break
            }
            index += 1
        }
        return nil
    }
}
