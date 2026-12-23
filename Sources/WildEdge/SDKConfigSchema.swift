import Foundation

/// The portable JSON Schema subset exported by the WildEdge dashboard.
internal struct SDKConfigSchema {
    typealias Object = [String: Any]

    private let root: Object
    let defaults: Object

    init() {
        root = [:]
        defaults = [:]
    }

    init(data: Data) throws {
        guard let root = Self.object(from: data) else {
            throw SDKConfigError.invalidSchema("$: expected a JSON object")
        }
        try Self.check(root, path: "$", depth: 0)
        let fields = root["properties"] as? [String: Object] ?? [:]
        let defaults = fields.compactMapValues { $0["default"] }
        do {
            try Self.validate(defaults, against: root, path: "$")
        } catch {
            throw SDKConfigError.invalidSchema(error.localizedDescription)
        }
        self.root = root
        self.defaults = defaults
    }

    func settings(from data: Data) throws -> Object {
        try Self.checkResponseDepth(data)
        guard let settings = Self.object(from: data)?["config"] as? Object else {
            throw SDKConfigError.invalidResponse
        }
        let merged = Self.fillMissing(settings, from: defaults)
        try Self.validate(merged, against: root, path: "$")
        return merged
    }

    // Bound stack use before Foundation decodes the JSON, including unknown fields.
    // The wire format is UTF-8. Reject raw NULs so UTF-16/32 cannot bypass the scan.
    private static func checkResponseDepth(_ data: Data) throws {
        var depth = 0
        var inString = false
        var escaped = false
        for byte in data {
            if byte == 0 { throw SDKConfigError.invalidResponse }
            if escaped {
                escaped = false
            } else if inString && byte == 0x5C { // backslash
                escaped = true
            } else if byte == 0x22 { // double quote
                inString.toggle()
            } else if !inString {
                switch byte {
                case 0x7B, 0x5B: // { [
                    depth += 1
                    if depth > 64 { throw SDKConfigError.responseTooDeep }
                case 0x7D, 0x5D: // } ]
                    depth -= 1
                    if depth < 0 { throw SDKConfigError.invalidResponse }
                default: break
                }
            }
        }
    }

    private static func object(from data: Data) -> Object? {
        guard let object = try? JSONSerialization.jsonObject(with: data) as? Object,
              JSONSerialization.isValidJSONObject(object) else { return nil }
        return object
    }

    private static func fillMissing(_ values: Object, from defaults: Object) -> Object {
        values.merging(defaults) { value, fallback in
            guard let object = value as? Object, let nested = fallback as? Object else { return value }
            return fillMissing(object, from: nested)
        }
    }

    // NSNumber bridges both 0/1 and false/true to Bool in Swift. JSON distinguishes them.
    private static func matches(_ value: Any, type: String) -> Bool {
        switch type {
        case "object": return value is Object
        case "array": return value is [Any]
        case "string": return value is String
        case "null": return value is NSNull
        case "boolean", "number", "integer":
            guard let number = value as? NSNumber else { return false }
            let boolean = CFGetTypeID(number) == CFBooleanGetTypeID()
            if type == "boolean" { return boolean }
            guard !boolean, number.doubleValue.isFinite else { return false }
            return type == "number" || number.doubleValue.rounded() == number.doubleValue
        default: return false
        }
    }

    private static func check(_ field: Object, path: String, depth: Int) throws {
        func invalid(_ reason: String) -> SDKConfigError { .invalidSchema("\(path): \(reason)") }

        if depth == 0 && field.isEmpty { return }
        guard depth <= 16 else { throw invalid("schema exceeds 16 levels") }
        guard let type = field["type"] as? String,
              ["object", "array", "string", "number", "integer", "boolean", "null"].contains(type)
        else { throw invalid("expected a single JSON type") }
        if depth == 0 && type != "object" { throw invalid("expected an object schema") }

        for (key, value) in field {
            let valid: Bool
            switch (type, key) {
            case (_, "type"): continue
            case (_, "title"), (_, "description"): valid = value is String
            case (_, "default") where depth == 1: continue
            case (_, "$schema") where depth == 0:
                valid = value as? String == "https://json-schema.org/draft/2020-12/schema"
            case (_, "x-wildedge") where depth == 0: valid = value is Object
            case ("object", "properties"):
                guard let properties = value as? [String: Object], properties["__proto__"] == nil else {
                    throw invalid("invalid properties")
                }
                for (name, child) in properties {
                    try check(child, path: "\(path).\(name)", depth: depth + 1)
                }
                continue
            case ("object", "required"):
                guard let names = value as? [String] else { throw invalid("invalid required") }
                valid = Set(names).count == names.count
            case ("object", "additionalProperties"): valid = matches(value, type: "boolean")
            case ("array", "items"):
                guard let child = value as? Object else { throw invalid("invalid items") }
                try check(child, path: "\(path)[]", depth: depth + 1)
                continue
            case ("string", "enum"): valid = (value as? [String])?.isEmpty == false
            case ("string", "minLength"), ("string", "maxLength"):
                valid = matches(value, type: "integer") && (value as? NSNumber)?.compare(0) != .orderedAscending
            case ("number", "minimum"), ("number", "maximum"),
                 ("integer", "minimum"), ("integer", "maximum"):
                valid = matches(value, type: "number")
            default: throw invalid("unsupported keyword \(key)")
            }
            if !valid { throw invalid("invalid \(key)") }
        }
    }

    private static func validate(_ value: Any, against field: Object, path: String) throws {
        guard let type = field["type"] as? String else { return } // Empty root schema.
        guard matches(value, type: type) else {
            throw SDKConfigError.validation("\(path): expected \(type)")
        }

        switch value {
        case let object as Object:
            let properties = field["properties"] as? [String: Object] ?? [:]
            for name in field["required"] as? [String] ?? [] where object[name] == nil {
                throw SDKConfigError.validation("\(path).\(name): required field missing")
            }
            for (name, child) in object {
                if let rule = properties[name] {
                    try validate(child, against: rule, path: "\(path).\(name)")
                } else if field["additionalProperties"] as? Bool == false {
                    throw SDKConfigError.validation("\(path).\(name): additional property forbidden")
                }
            }
        case let array as [Any]:
            if let rule = field["items"] as? Object {
                for (index, item) in array.enumerated() {
                    try validate(item, against: rule, path: "\(path)[\(index)]")
                }
            }
        case let string as String:
            if let allowed = field["enum"] as? [String], !allowed.contains(string) {
                throw SDKConfigError.validation("\(path): value outside enum")
            }
            let length = NSNumber(value: string.unicodeScalars.count)
            if let min = field["minLength"] as? NSNumber, length.compare(min) == .orderedAscending {
                throw SDKConfigError.validation("\(path): shorter than minLength")
            }
            if let max = field["maxLength"] as? NSNumber, length.compare(max) == .orderedDescending {
                throw SDKConfigError.validation("\(path): longer than maxLength")
            }
        case let number as NSNumber:
            if let min = field["minimum"] as? NSNumber, number.compare(min) == .orderedAscending {
                throw SDKConfigError.validation("\(path): below minimum")
            }
            if let max = field["maximum"] as? NSNumber, number.compare(max) == .orderedDescending {
                throw SDKConfigError.validation("\(path): above maximum")
            }
        default: break
        }
    }
}
