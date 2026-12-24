import Foundation

/// Minimal CBOR (RFC 8949) for CTAP2: integers, byte/text strings, arrays, maps, booleans, null.
/// Encoding is CTAP2-canonical: shortest integer forms, definite lengths, and map keys sorted
/// by their encoded bytes (shorter first, then bytewise), as the CTAP2 spec requires.
indirect enum CBOR: Equatable {
    case unsigned(UInt64)
    case negative(UInt64)   // value is -1 - n
    case bytes(Data)
    case text(String)
    case array([CBOR])
    case map([(CBOR, CBOR)])
    case bool(Bool)
    case null

    static func == (lhs: CBOR, rhs: CBOR) -> Bool { lhs.encoded() == rhs.encoded() }

    static func int(_ value: Int) -> CBOR {
        value >= 0 ? .unsigned(UInt64(value)) : .negative(UInt64(-1 - value))
    }

    // MARK: Accessors

    var intValue: Int? {
        switch self {
        case .unsigned(let n): Int(exactly: n)
        case .negative(let n): Int(exactly: n).map { -1 - $0 }
        default: nil
        }
    }

    var dataValue: Data? { if case .bytes(let d) = self { d } else { nil } }
    var stringValue: String? { if case .text(let s) = self { s } else { nil } }
    var boolValue: Bool? { if case .bool(let b) = self { b } else { nil } }
    var arrayValue: [CBOR]? { if case .array(let a) = self { a } else { nil } }
    var mapValue: [(CBOR, CBOR)]? { if case .map(let m) = self { m } else { nil } }

    subscript(key: CBOR) -> CBOR? {
        mapValue?.first { $0.0 == key }?.1
    }

    subscript(key: Int) -> CBOR? { self[.int(key)] }
    subscript(key: String) -> CBOR? { self[.text(key)] }

    // MARK: Encoding

    func encoded() -> Data {
        var out = Data()
        encode(into: &out)
        return out
    }

    private static func head(_ major: UInt8, _ value: UInt64, into out: inout Data) {
        let m = major << 5
        switch value {
        case 0..<24: out.append(m | UInt8(value))
        case 24...0xFF: out.append(m | 24); out.append(UInt8(value))
        case 0x100...0xFFFF:
            out.append(m | 25)
            out.append(contentsOf: withUnsafeBytes(of: UInt16(value).bigEndian, Array.init))
        case 0x10000...0xFFFF_FFFF:
            out.append(m | 26)
            out.append(contentsOf: withUnsafeBytes(of: UInt32(value).bigEndian, Array.init))
        default:
            out.append(m | 27)
            out.append(contentsOf: withUnsafeBytes(of: value.bigEndian, Array.init))
        }
    }

    private func encode(into out: inout Data) {
        switch self {
        case .unsigned(let n): Self.head(0, n, into: &out)
        case .negative(let n): Self.head(1, n, into: &out)
        case .bytes(let d): Self.head(2, UInt64(d.count), into: &out); out.append(d)
        case .text(let s):
            let utf8 = Data(s.utf8)
            Self.head(3, UInt64(utf8.count), into: &out); out.append(utf8)
        case .array(let items):
            Self.head(4, UInt64(items.count), into: &out)
            for item in items { item.encode(into: &out) }
        case .map(let pairs):
            Self.head(5, UInt64(pairs.count), into: &out)
            let sorted = pairs
                .map { ($0.0.encoded(), $0.1) }
                .sorted { a, b in a.0.count != b.0.count ? a.0.count < b.0.count : a.0.lexicographicallyPrecedes(b.0) }
            for (key, value) in sorted {
                out.append(key)
                value.encode(into: &out)
            }
        case .bool(let b): out.append(b ? 0xF5 : 0xF4)
        case .null: out.append(0xF6)
        }
    }

    // MARK: Decoding

    enum DecodeError: Error { case truncated, unsupported(UInt8), invalidUTF8, trailingBytes }

    static func decode(_ data: Data) throws -> CBOR {
        var reader = Reader(bytes: [UInt8](data))
        let value = try reader.read(depth: 0)
        guard reader.offset == reader.bytes.count else { throw DecodeError.trailingBytes }
        return value
    }

    /// Decodes one item from the front and returns it with the number of bytes it used
    /// (authenticator data embeds a COSE key followed by extension data).
    static func decodePrefix(_ data: Data) throws -> (CBOR, Int) {
        var reader = Reader(bytes: [UInt8](data))
        let value = try reader.read(depth: 0)
        return (value, reader.offset)
    }

    private struct Reader {
        let bytes: [UInt8]
        var offset = 0

        mutating func byte() throws -> UInt8 {
            guard offset < bytes.count else { throw DecodeError.truncated }
            defer { offset += 1 }
            return bytes[offset]
        }

        mutating func take(_ count: Int) throws -> [UInt8] {
            guard count >= 0, count <= bytes.count - offset else { throw DecodeError.truncated }
            defer { offset += count }
            return Array(bytes[offset ..< offset + count])
        }

        mutating func argument(_ info: UInt8) throws -> UInt64 {
            switch info {
            case 0..<24: return UInt64(info)
            case 24: return UInt64(try byte())
            case 25: return try take(2).reduce(0) { $0 << 8 | UInt64($1) }
            case 26: return try take(4).reduce(0) { $0 << 8 | UInt64($1) }
            case 27: return try take(8).reduce(0) { $0 << 8 | UInt64($1) }
            default: throw DecodeError.unsupported(info)
            }
        }

        /// A length or item count, checked against what is left (each item takes at least
        /// `minimumItemSize` bytes) before it is converted or anything is allocated for it:
        /// the input comes from authenticators and phones.
        mutating func length(_ info: UInt8, minimumItemSize: Int = 1) throws -> Int {
            let value = try argument(info)
            let remaining = UInt64(bytes.count - offset)
            guard value <= remaining / UInt64(minimumItemSize) else { throw DecodeError.truncated }
            return Int(value)
        }

        mutating func read(depth: Int) throws -> CBOR {
            guard depth < 32 else { throw DecodeError.unsupported(0xFF) }
            let initial = try byte()
            let major = initial >> 5, info = initial & 0x1F
            switch major {
            case 0: return .unsigned(try argument(info))
            case 1: return .negative(try argument(info))
            case 2: return .bytes(Data(try take(try length(info))))
            case 3:
                guard let s = String(bytes: try take(try length(info)), encoding: .utf8) else {
                    throw DecodeError.invalidUTF8
                }
                return .text(s)
            case 4:
                let count = try length(info)
                return .array(try (0..<count).map { _ in try read(depth: depth + 1) })
            case 5:
                let count = try length(info, minimumItemSize: 2)
                return .map(try (0..<count).map { _ in (try read(depth: depth + 1), try read(depth: depth + 1)) })
            case 7:
                switch info {
                case 20: return .bool(false)
                case 21: return .bool(true)
                case 22, 23: return .null
                default: throw DecodeError.unsupported(initial)
                }
            default:
                throw DecodeError.unsupported(initial)   // tags (6) and floats are not used by CTAP2
            }
        }
    }
}
