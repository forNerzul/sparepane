import Foundation

/// Wire protocol (S5). All integers big-endian.
enum Proto {
    static let magic: [UInt8] = Array("TDSP".utf8)
    static let version: UInt16 = 2

    static let typeConfig: UInt8 = 1
    static let typeFrame: UInt8 = 2
    static let typeTouch: UInt8 = 10
    static let typeRequestKeyframe: UInt8 = 11
    static let flagKeyframe: UInt8 = 1

    static func hello(width: UInt16, height: UInt16) -> Data {
        var d = Data(magic)
        d.append(u16: version); d.append(u16: width); d.append(u16: height)
        return d
    }

    /// Fixed part of the client hello: magic, u16 version, u16 width, u16 height, u8 token length.
    static let clientHelloHeadSize = 11
    static let maxTokenLength = 64

    enum HelloError: String, Error { case badMagic = "bad magic", badVersion = "unsupported version", badTokenLength = "bad token length" }

    /// Parses the fixed part of the client hello (S5); returns (width, height, tokenLength) or the rejection reason.
    static func parseClientHelloHead(_ b: [UInt8]) -> Result<(UInt16, UInt16, Int), HelloError> {
        guard b.count == clientHelloHeadSize, Array(b[0..<4]) == magic else { return .failure(.badMagic) }
        guard (UInt16(b[4]) << 8 | UInt16(b[5])) == version else { return .failure(.badVersion) }
        let n = Int(b[10])
        guard n >= 1, n <= maxTokenLength else { return .failure(.badTokenLength) }
        return .success((UInt16(b[6]) << 8 | UInt16(b[7]), UInt16(b[8]) << 8 | UInt16(b[9]), n))
    }

    /// Constant-time token comparison: always touches `maxTokenLength` bytes, folds the length difference in.
    static func tokenMatches(_ given: [UInt8], expected: [UInt8]) -> Bool {
        var diff = given.count ^ expected.count
        for i in 0..<maxTokenLength {
            let g: UInt8 = i < given.count ? given[i] : 0
            let e: UInt8 = i < expected.count ? expected[i] : 0
            diff |= Int(g ^ e)
        }
        return diff == 0
    }

    static func packet(type: UInt8, flags: UInt8, ptsMicros: UInt64, payload: Data) -> Data {
        var d = Data(capacity: 14 + payload.count)
        d.append(type); d.append(flags)
        d.append(u64: ptsMicros)
        d.append(u32: UInt32(payload.count))
        d.append(payload)
        return d
    }
}

struct TouchEvent {
    enum Action: UInt8 { case down = 0, move = 1, up = 2, cancel = 3 }
    var action: Action
    var pointerIndex: UInt8
    var pointerCount: UInt8
    var x: UInt16
    var y: UInt16
}

extension Data {
    mutating func append(u16 v: UInt16) { append(contentsOf: [UInt8(v >> 8), UInt8(v & 0xff)]) }
    mutating func append(u32 v: UInt32) { for s in [24, 16, 8, 0] { append(UInt8((v >> UInt32(s)) & 0xff)) } }
    mutating func append(u64 v: UInt64) { for s in stride(from: 56, through: 0, by: -8) { append(UInt8((v >> UInt64(s)) & 0xff)) } }
}
