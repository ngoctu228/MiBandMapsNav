import Foundation
import CryptoKit
import CommonCrypto
import Security

enum XiaomiVelaCrypto {
    static func hmacSHA256(key: Data, data: Data) -> Data {
        let symKey = SymmetricKey(data: key)
        let tag = HMAC<SHA256>.authenticationCode(for: data, using: symKey)
        return Data(tag)
    }

    static func hkdfSHA256(ikm: Data, salt: Data, info: Data, outputByteCount: Int) -> Data {
        let inputKey = SymmetricKey(data: ikm)
        let derived = HKDF<SHA256>.deriveKey(
            inputKeyMaterial: inputKey,
            salt: salt,
            info: info,
            outputByteCount: outputByteCount
        )
        return derived.withUnsafeBytes { Data($0) }
    }

    static func randomBytes(count: Int) -> Data {
        var bytes = [UInt8](repeating: 0, count: count)
        let status = SecRandomCopyBytes(kSecRandomDefault, count, &bytes)
        if status == errSecSuccess {
            return Data(bytes)
        }
        return Data((0..<count).map { _ in UInt8.random(in: 0...255) })
    }

    /// AES-128-ECB single block encryption (building block for RFC 3610 AES-CCM).
    static func aes128ECBEncryptBlock(key: Data, block: Data) -> Data? {
        guard key.count == kCCKeySizeAES128, block.count == kCCBlockSizeAES128 else { return nil }
        var outBytes = [UInt8](repeating: 0, count: kCCBlockSizeAES128)
        var outLength: size_t = 0

        let status = key.withUnsafeBytes { keyPtr in
            block.withUnsafeBytes { blockPtr in
                CCCrypt(
                    CCOperation(kCCEncrypt),
                    CCAlgorithm(kCCAlgorithmAES),
                    CCOptions(kCCOptionECBMode),
                    keyPtr.baseAddress,
                    kCCKeySizeAES128,
                    nil,
                    blockPtr.baseAddress,
                    kCCBlockSizeAES128,
                    &outBytes,
                    outBytes.count,
                    &outLength
                )
            }
        }
        guard status == kCCSuccess, outLength == kCCBlockSizeAES128 else { return nil }
        return Data(outBytes)
    }

    /// RFC 3610 AES-128-CCM encryption (nonce length 7..13 bytes, tagLength 4..16 even).
    static func aes128CCMEncrypt(
        key: Data,
        nonce: Data,
        plaintext: Data,
        aad: Data = Data(),
        tagLength: Int = 4
    ) -> (ciphertext: Data, tag: Data)? {
        guard key.count == 16,
              (7...13).contains(nonce.count),
              (4...16).contains(tagLength),
              tagLength % 2 == 0 else {
            return nil
        }

        let l = 15 - nonce.count
        guard plaintext.count < (1 << (8 * min(l, 4))) else { return nil }

        // 1. Compute CBC-MAC over B0 || AAD || Plaintext
        var b0 = Data(count: 16)
        let adataFlag: UInt8 = aad.isEmpty ? 0 : 0x40
        let mPrime = UInt8((tagLength - 2) / 2)
        let lPrime = UInt8(l - 1)
        b0[0] = adataFlag | (mPrime << 3) | lPrime
        b0.replaceSubrange(1..<(1 + nonce.count), with: nonce)

        var q = plaintext.count
        for i in stride(from: 15, through: 1 + nonce.count, by: -1) {
            b0[i] = UInt8(q & 0xFF)
            q >>= 8
        }

        var macInput = Data()
        macInput.append(b0)

        if !aad.isEmpty {
            if aad.count < 0xFF00 {
                macInput.append(UInt8((aad.count >> 8) & 0xFF))
                macInput.append(UInt8(aad.count & 0xFF))
            } else {
                macInput.append(contentsOf: [0xFF, 0xFE])
                let c = UInt32(aad.count)
                macInput.append(UInt8((c >> 24) & 0xFF))
                macInput.append(UInt8((c >> 16) & 0xFF))
                macInput.append(UInt8((c >> 8) & 0xFF))
                macInput.append(UInt8(c & 0xFF))
            }
            macInput.append(aad)
            let rem = macInput.count % 16
            if rem != 0 {
                macInput.append(Data(count: 16 - rem))
            }
        }

        macInput.append(plaintext)
        let ptRem = macInput.count % 16
        if ptRem != 0 {
            macInput.append(Data(count: 16 - ptRem))
        }

        var x = Data(count: 16)
        for offset in stride(from: 0, to: macInput.count, by: 16) {
            let block = macInput[offset..<(offset + 16)]
            for i in 0..<16 {
                x[i] ^= block[block.startIndex + i]
            }
            guard let encryptedX = aes128ECBEncryptBlock(key: key, block: x) else { return nil }
            x = encryptedX
        }
        let t = Data(x.prefix(tagLength))

        // 2. CTR encryption of T and Plaintext
        func ctrBlock(counter: Int) -> Data {
            var a = Data(count: 16)
            a[0] = lPrime
            a.replaceSubrange(1..<(1 + nonce.count), with: nonce)
            var val = counter
            for i in stride(from: 15, through: 1 + nonce.count, by: -1) {
                a[i] = UInt8(val & 0xFF)
                val >>= 8
            }
            return a
        }

        guard let s0 = aes128ECBEncryptBlock(key: key, block: ctrBlock(counter: 0)) else { return nil }
        var tag = Data(count: tagLength)
        for i in 0..<tagLength {
            tag[i] = t[i] ^ s0[i]
        }

        var ciphertext = Data(count: plaintext.count)
        var counter = 1
        for offset in stride(from: 0, to: plaintext.count, by: 16) {
            guard let s = aes128ECBEncryptBlock(key: key, block: ctrBlock(counter: counter)) else { return nil }
            let end = min(offset + 16, plaintext.count)
            for i in offset..<end {
                ciphertext[i] = plaintext[i] ^ s[i - offset]
            }
            counter += 1
        }

        return (ciphertext, tag)
    }

    static func aes128CCMDecrypt(
        key: Data,
        nonce: Data,
        ciphertext: Data,
        tag: Data,
        aad: Data = Data()
    ) -> Data? {
        guard key.count == 16,
              (7...13).contains(nonce.count),
              (4...16).contains(tag.count),
              tag.count % 2 == 0 else {
            return nil
        }

        let l = 15 - nonce.count
        let lPrime = UInt8(l - 1)

        func ctrBlock(counter: Int) -> Data {
            var a = Data(count: 16)
            a[0] = lPrime
            a.replaceSubrange(1..<(1 + nonce.count), with: nonce)
            var val = counter
            for i in stride(from: 15, through: 1 + nonce.count, by: -1) {
                a[i] = UInt8(val & 0xFF)
                val >>= 8
            }
            return a
        }

        var plaintext = Data(count: ciphertext.count)
        var counter = 1
        for offset in stride(from: 0, to: ciphertext.count, by: 16) {
            guard let s = aes128ECBEncryptBlock(key: key, block: ctrBlock(counter: counter)) else { return nil }
            let end = min(offset + 16, ciphertext.count)
            for i in offset..<end {
                plaintext[i] = ciphertext[i] ^ s[i - offset]
            }
            counter += 1
        }

        guard let reencrypted = aes128CCMEncrypt(
            key: key,
            nonce: nonce,
            plaintext: plaintext,
            aad: aad,
            tagLength: tag.count
        ), reencrypted.tag == tag else {
            return nil
        }
        return plaintext
    }
}

/// Minimal zero-dependency Protobuf wire-format encoder/inspector for R&D packet crafting.
enum ProtobufWireCodec {
    static func encodeVarint(_ value: UInt64) -> Data {
        var v = value
        var out = Data()
        while v >= 0x80 {
            out.append(UInt8((v & 0x7F) | 0x80))
            v >>= 7
        }
        out.append(UInt8(v))
        return out
    }

    static func encodeVarintField(fieldNumber: Int, value: UInt64) -> Data {
        var data = encodeVarint(UInt64((fieldNumber << 3) | 0))
        data.append(encodeVarint(value))
        return data
    }

    static func encodeBytesField(fieldNumber: Int, bytes: Data) -> Data {
        var data = encodeVarint(UInt64((fieldNumber << 3) | 2))
        data.append(encodeVarint(UInt64(bytes.count)))
        data.append(bytes)
        return data
    }

    static func inspectFields(in data: Data) -> [String] {
        var lines: [String] = []
        var offset = 0
        while offset < data.count {
            guard let (tag, nextOffset) = readVarint(data: data, offset: offset) else {
                lines.append("Malformed varint at byte \(offset)")
                break
            }
            offset = nextOffset
            let fieldNumber = Int(tag >> 3)
            let wireType = Int(tag & 0x07)

            switch wireType {
            case 0:
                guard let (val, afterVal) = readVarint(data: data, offset: offset) else {
                    lines.append("Truncated varint for field #\(fieldNumber)")
                    return lines
                }
                offset = afterVal
                lines.append("#\(fieldNumber) [varint]: \(val)")
            case 2:
                guard let (len, afterLen) = readVarint(data: data, offset: offset) else {
                    lines.append("Truncated length for field #\(fieldNumber)")
                    return lines
                }
                offset = afterLen
                let byteLen = Int(len)
                guard offset + byteLen <= data.count else {
                    lines.append("Truncated bytes for field #\(fieldNumber) (need \(byteLen))")
                    return lines
                }
                let slice = data[offset..<(offset + byteLen)]
                offset += byteLen
                let hex = slice.map { String(format: "%02x", $0) }.joined()
                lines.append("#\(fieldNumber) [bytes(\(byteLen))]: \(hex)")
            case 5:
                guard offset + 4 <= data.count else { return lines }
                let hex = data[offset..<(offset + 4)].map { String(format: "%02x", $0) }.joined()
                offset += 4
                lines.append("#\(fieldNumber) [fixed32]: 0x\(hex)")
            case 1:
                guard offset + 8 <= data.count else { return lines }
                let hex = data[offset..<(offset + 8)].map { String(format: "%02x", $0) }.joined()
                offset += 8
                lines.append("#\(fieldNumber) [fixed64]: 0x\(hex)")
            default:
                lines.append("Unsupported wireType \(wireType) at field #\(fieldNumber)")
                return lines
            }
        }
        return lines
    }

    private static func readVarint(data: Data, offset: Int) -> (UInt64, Int)? {
        var idx = offset
        var result: UInt64 = 0
        var shift: UInt64 = 0
        while idx < data.count && shift < 64 {
            let byte = data[idx]
            idx += 1
            result |= UInt64(byte & 0x7F) << shift
            if (byte & 0x80) == 0 {
                return (result, idx)
            }
            shift += 7
        }
        return nil
    }
}
