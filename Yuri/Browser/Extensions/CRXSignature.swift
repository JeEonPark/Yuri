import CryptoKit
import Foundation
import Security

/// Is a downloaded package really the extension that was asked for?
///
/// An extension's ID is the hash of its public key, and a CRX (version 3) is signed with that
/// key. Checked as Chrome does, so the package can't be another one, or changed on the way,
/// whoever sent it. The ID also decides which apps on the Mac an extension may talk to
/// (see NativeMessaging), so it has to be true.
enum CRXSignature {
    static func isValid(_ crx: Data, id: String) -> Bool {
        let bytes = [UInt8](crx)
        guard bytes.count > 12, bytes.starts(with: Array("Cr24".utf8)), uint32(bytes, 4) == 3 else { return false }
        let headerSize = uint32(bytes, 8)
        guard headerSize < bytes.count - 12,
              let header = fields(bytes[12 ..< 12 + headerSize]),
              // SignedData: the ID as 16 bytes.
              let signed = header.first(where: { $0.number == 10000 })?.value,
              let crxID = fields(signed)?.first(where: { $0.number == 1 })?.value, text(crxID) == id else { return false }

        var message = Data("CRX3 SignedData\0".utf8)
        withUnsafeBytes(of: UInt32(signed.count).littleEndian) { message.append(contentsOf: $0) }
        message.append(contentsOf: signed)
        message.append(contentsOf: bytes[(12 + headerSize)...])

        // The RSA proof made with the extension's own key.
        for proof in header where proof.number == 2 {
            guard let parts = fields(proof.value),
                  let key = parts.first(where: { $0.number == 1 })?.value,
                  let signature = parts.first(where: { $0.number == 2 })?.value,
                  text(SHA256.hash(data: Data(key)).prefix(16)) == id else { continue }
            let attributes = [kSecAttrKeyType: kSecAttrKeyTypeRSA, kSecAttrKeyClass: kSecAttrKeyClassPublic] as CFDictionary
            guard let publicKey = SecKeyCreateWithData(Data(key) as CFData, attributes, nil) else { return false }
            return SecKeyVerifySignature(publicKey, .rsaSignatureMessagePKCS1v15SHA256, message as CFData, Data(signature) as CFData, nil)
        }
        return false
    }

    /// Sixteen bytes as an extension ID: each half byte is a letter from a to p.
    private static func text(_ bytes: some Sequence<UInt8>) -> String {
        String(decoding: bytes.flatMap { [97 + ($0 >> 4), 97 + ($0 & 15)] }, as: UTF8.self)
    }

    private static func uint32(_ bytes: [UInt8], _ offset: Int) -> Int {
        (0..<4).reduce(0) { $0 | Int(bytes[offset + $1]) << (8 * $1) }
    }

    /// The fields of a protocol buffer message that holds only byte strings, as a CRX header does.
    private static func fields(_ data: ArraySlice<UInt8>) -> [(number: Int, value: ArraySlice<UInt8>)]? {
        var rest = data
        func varint() -> Int? {
            var value = 0
            for shift in stride(from: 0, to: 35, by: 7) {
                guard let byte = rest.popFirst() else { return nil }
                value |= Int(byte & 127) << shift
                if byte < 128 { return value }
            }
            return nil
        }
        var result: [(number: Int, value: ArraySlice<UInt8>)] = []
        while !rest.isEmpty {
            guard let tag = varint(), tag & 7 == 2, let length = varint(), length <= rest.count else { return nil }
            result.append((tag >> 3, rest.prefix(length)))
            rest = rest.dropFirst(length)
        }
        return result
    }
}
