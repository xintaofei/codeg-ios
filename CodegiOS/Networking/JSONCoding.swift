import Foundation

/// Shared JSON coders configured for codeg's split casing convention:
/// requests are camelCase (default encoder, no key conversion) and responses
/// are snake_case (`.convertFromSnakeCase`). Dates are lenient RFC3339.
///
/// Casing rules for anything that must round-trip (pinned by
/// `CodecConventionTests`):
/// - `.convertFromSnakeCase` rewrites the keys of *keyed containers* only —
///   struct `CodingKeys`, at any depth. The keys of a `[String: T]` (env,
///   headers, `config_values`, a `JSONValue` object) come through verbatim,
///   because Foundation exempts String-keyed dictionaries from key strategies.
///   A blob modelled as a *struct* is therefore not safe to round-trip through
///   `decoder`; model it as `JSONValue` / `[String: T]`, or decode it with
///   `rawDecoder`.
/// - `rawDecoder` converts nothing: for responses whose nested objects are
///   camelCase (or mixed) and must be read by their wire names.
/// - New wire enums keep the raw string for values they don't know
///   (`.other(wire:)` / `unknown(String)`) instead of folding them into a
///   default, so a newer server's value is shown and written back as is.
enum CodegJSON {
    static let decoder: JSONDecoder = makeDecoder(keys: .convertFromSnakeCase)

    /// Decoder that keeps every key exactly as the server wrote it.
    static let rawDecoder: JSONDecoder = makeDecoder(keys: .useDefaultKeys)

    private static func makeDecoder(keys: JSONDecoder.KeyDecodingStrategy) -> JSONDecoder {
        let d = JSONDecoder()
        d.keyDecodingStrategy = keys
        d.dateDecodingStrategy = .custom { decoder in
            let container = try decoder.singleValueContainer()
            let raw = try container.decode(String.self)
            if let date = ISO8601.parse(raw) { return date }
            throw DecodingError.dataCorruptedError(
                in: container,
                debugDescription: "Unparseable RFC3339 date: \(raw)"
            )
        }
        return d
    }

    static let encoder: JSONEncoder = {
        let e = JSONEncoder()
        // Requests use camelCase keys — keep Swift property names verbatim.
        e.dateEncodingStrategy = .iso8601
        return e
    }()
}

// MARK: - Raw JSON values

extension JSONValue {
    /// Wrap a `JSONSerialization` object graph (keys preserved verbatim).
    /// Booleans are told from numbers by `CFBoolean`, since both arrive as
    /// `NSNumber`.
    init(jsonObject value: Any) {
        switch value {
        case is NSNull:
            self = .null
        case let string as String:
            self = .string(string)
        case let number as NSNumber:
            if CFGetTypeID(number) == CFBooleanGetTypeID() {
                self = .bool(number.boolValue)
            } else {
                self = .number(number.doubleValue)
            }
        case let array as [Any]:
            self = .array(array.map(JSONValue.init(jsonObject:)))
        case let object as [String: Any]:
            self = .object(object.mapValues(JSONValue.init(jsonObject:)))
        default:
            self = .null
        }
    }

    /// Decode a whole JSON document with no key conversion.
    static func decodeRaw(from data: Data) throws -> JSONValue {
        try CodegJSON.rawDecoder.decode(JSONValue.self, from: data)
    }

    /// Compact JSON text with sorted keys — the form to compare two blobs by.
    var canonicalString: String {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        guard let data = try? encoder.encode(self) else { return "null" }
        return String(decoding: data, as: UTF8.self)
    }
}

/// Tolerant RFC3339 / ISO8601 parsing. chrono on the server may emit fractional
/// seconds with arbitrary precision (or none); we accept all three shapes and
/// drop sub-second precision as a last resort (immaterial for display/sort).
enum ISO8601 {
    private static let withFractional: ISO8601DateFormatter = {
        let f = ISO8601DateFormatter()
        f.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return f
    }()

    private static let plain: ISO8601DateFormatter = {
        let f = ISO8601DateFormatter()
        f.formatOptions = [.withInternetDateTime]
        return f
    }()

    /// Serializes access to the shared formatters. They are decoded from both the
    /// HTTP and WebSocket paths concurrently; ISO8601DateFormatter is not declared
    /// Sendable, so we guard it rather than rely on undocumented thread-safety.
    private static let lock = NSLock()

    static func parse(_ string: String) -> Date? {
        lock.lock()
        defer { lock.unlock() }
        if let d = plain.date(from: string) { return d }
        if let d = withFractional.date(from: string) { return d }
        // Strip any fractional-seconds component and retry (handles 6/9-digit
        // precision that ISO8601DateFormatter rejects).
        let stripped = string.replacingOccurrences(
            of: #"\.\d+"#,
            with: "",
            options: .regularExpression
        )
        return plain.date(from: stripped)
    }
}
