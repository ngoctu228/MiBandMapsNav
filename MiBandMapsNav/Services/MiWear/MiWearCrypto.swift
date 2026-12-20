import Foundation
import CryptoKit
import CommonCrypto

public struct MiWearSessionKeys: Equatable, Sendable {
    public let decKey: Data      // Watch -> Phone (16B)
    public let encKey: Data      // Phone -> Watch (16B)
    public let decNonce: Data    // Watch -> Phone prefix (4B)
    public let encNonce: Data    // Phone -> Watch prefix (4B)
}

/// Post-auth cipher modes across Xiaomi Vela / MiWear wearable lineages (Band 8 Pro / 9 / 10 / 11).
public enum MiWearPostAuthCipherMode: String, CaseIterable, Sendable {
    case ccmCounter0      = "MiWear-CCM(ctr=0)"
    case velaV5CTR        = "VelaV5-CTR(IV=key)"
    case miWearCTRNonceBE = "MiWear-CTR(IV=nonce+BE)"
    case miWearCTRNonceLE = "MiWear-CTR(IV=nonce+LE)"
    case ccmSequenceLE    = "MiWear-CCM(ctr=seq)"
    case ccmCounter1      = "MiWear-CCM(ctr=1)"
    case ccmCounter0BE    = "MiWear-CCM(ctr=0,BE)"
    case ccmTag8LE        = "MiWear-CCM(tag=8)"
    case miWearCTRZeroIV  = "MiWear-CTR(IV=0)"
    case plain            = "Plain(op=1)"

    public var opcode: UInt8 {
        self == .plain ? 1 : 2
    }

    public var isEncrypted: Bool {
        self != .plain
    }

    public var isCCM: Bool {
        switch self {
        case .ccmSequenceLE, .ccmCounter0, .ccmCounter1, .ccmCounter0BE, .ccmTag8LE:
            return true
        default:
            return false
        }
    }
}

public enum MiWearCrypto {
    // MARK: - CRC-16/ARC (poly 0xA001 reflected, init 0x0000, xorout 0x0000)
    public static func crc16ARC(_ data: Data) -> UInt16 {
        let bytes = [UInt8](data)
        var crc: UInt16 = 0x0000
        for b in bytes {
            crc ^= UInt16(b)
            for _ in 0..<8 {
                if (crc & 0x0001) != 0 {
                    crc = (crc >> 1) ^ 0xA001
                } else {
                    crc >>= 1
                }
            }
        }
        return crc
    }

    // MARK: - CRC-32 IEEE
    private static let crc32Table: [UInt32] = {
        (0..<256).map { i -> UInt32 in
            var c = UInt32(i)
            for _ in 0..<8 {
                c = (c & 1) != 0 ? (0xEDB88320 ^ (c >> 1)) : (c >> 1)
            }
            return c
        }
    }()

    public static func crc32IEEE(_ data: Data) -> UInt32 {
        let bytes = [UInt8](data)
        var crc: UInt32 = 0xFFFFFFFF
        for b in bytes {
            let idx = Int((crc ^ UInt32(b)) & 0xFF)
            crc = crc32Table[idx] ^ (crc >> 8)
        }
        return crc ^ 0xFFFFFFFF
    }

    // MARK: - Digests & HMAC
    public static func md5(_ data: Data) -> Data {
        Data(Insecure.MD5.hash(data: data))
    }

    public static func sha256(_ data: Data) -> Data {
        Data(SHA256.hash(data: data))
    }

    public static func hmacSHA256(key: Data, message: Data) -> Data {
        let symKey = SymmetricKey(data: key)
        let mac = HMAC<SHA256>.authenticationCode(for: message, using: symKey)
        return Data(mac)
    }

    public static func randomBytes(_ count: Int) -> Data {
        var bytes = [UInt8](repeating: 0, count: count)
        let status = SecRandomCopyBytes(kSecRandomDefault, count, &bytes)
        if status != errSecSuccess {
            for i in 0..<count {
                bytes[i] = UInt8.random(in: 0...255)
            }
        }
        return Data(bytes)
    }

    // MARK: - HKDF-SHA256 ("miwear-auth", L=64)
    public static func deriveSessionKeys(authKey: Data, phoneNonce: Data, watchNonce: Data) -> MiWearSessionKeys {
        var salt = Data()
        salt.append(phoneNonce)
        salt.append(watchNonce)

        let prk = hmacSHA256(key: salt, message: authKey)
        let info = Data("miwear-auth".utf8)

        var m1 = Data()
        m1.append(info)
        m1.append(0x01)
        let t1 = hmacSHA256(key: prk, message: m1)

        var m2 = Data()
        m2.append(t1)
        m2.append(info)
        m2.append(0x02)
        let t2 = hmacSHA256(key: prk, message: m2)

        var okm = Data()
        okm.append(t1)
        okm.append(t2)

        return MiWearSessionKeys(
            decKey: Data(okm[0..<16]),
            encKey: Data(okm[16..<32]),
            decNonce: Data(okm[32..<36]),
            encNonce: Data(okm[36..<40])
        )
    }

    // MARK: - AES-128-ECB single block helper
    private static func aes128ECBBlock(_ block: [UInt8], key: [UInt8]) -> [UInt8] {
        var out = [UInt8](repeating: 0, count: 16)
        var outLen: size_t = 0
        let status = CCCrypt(
            CCOperation(kCCEncrypt),
            CCAlgorithm(kCCAlgorithmAES),
            CCOptions(kCCOptionECBMode),
            key, 16,
            nil,
            block, 16,
            &out, 16,
            &outLen
        )
        precondition(status == kCCSuccess && outLen == 16, "AES-128-ECB failed")
        return out
    }

    // MARK: - AES-128-CTR
    public static func aes128CTR(data: Data, key: Data, iv: Data) -> Data {
        guard !data.isEmpty else { return Data() }
        let inputBytes = [UInt8](data)
        let keyBytes = [UInt8](key)
        let ivBytes = [UInt8](iv)
        precondition(keyBytes.count == 16 && ivBytes.count == 16, "AES-128-CTR requires 16B key and IV")

        var cryptorRef: CCCryptorRef?
        let createStatus = CCCryptorCreateWithMode(
            CCOperation(kCCEncrypt),
            CCMode(kCCModeCTR),
            CCAlgorithm(kCCAlgorithmAES),
            CCPadding(ccNoPadding),
            ivBytes,
            keyBytes,
            16,
            nil,
            0,
            0,
            CCModeOptions(kCCModeOptionCTR_BE),
            &cryptorRef
        )
        guard createStatus == kCCSuccess, let cryptor = cryptorRef else {
            return Data()
        }
        defer { CCCryptorRelease(cryptor) }

        var output = [UInt8](repeating: 0, count: inputBytes.count)
        var moved: size_t = 0
        let updateStatus = CCCryptorUpdate(cryptor, inputBytes, inputBytes.count, &output, output.count, &moved)
        guard updateStatus == kCCSuccess else {
            return Data()
        }
        return Data(output.prefix(moved))
    }

    public static func buildCTRNonceIV(prefix4: Data, counter: UInt32, bigEndian: Bool) -> Data {
        var iv = [UInt8](repeating: 0, count: 16)
        let p = [UInt8](prefix4)
        for i in 0..<min(4, p.count) {
            iv[i] = p[i]
        }
        if bigEndian {
            iv[12] = UInt8((counter >> 24) & 0xFF)
            iv[13] = UInt8((counter >> 16) & 0xFF)
            iv[14] = UInt8((counter >> 8) & 0xFF)
            iv[15] = UInt8(counter & 0xFF)
        } else {
            iv[8]  = UInt8(counter & 0xFF)
            iv[9]  = UInt8((counter >> 8) & 0xFF)
            iv[10] = UInt8((counter >> 16) & 0xFF)
            iv[11] = UInt8((counter >> 24) & 0xFF)
        }
        return Data(iv)
    }

    // MARK: - AES-128-CCM (RFC 3610)
    public static func buildCCMNonce(prefix4: Data, counter: UInt32, bigEndianCounter: Bool = false) -> [UInt8] {
        var nonce = [UInt8](repeating: 0, count: 12)
        let p = [UInt8](prefix4)
        for i in 0..<min(4, p.count) {
            nonce[i] = p[i]
        }
        if bigEndianCounter {
            nonce[8]  = UInt8((counter >> 24) & 0xFF)
            nonce[9]  = UInt8((counter >> 16) & 0xFF)
            nonce[10] = UInt8((counter >> 8) & 0xFF)
            nonce[11] = UInt8(counter & 0xFF)
        } else {
            nonce[8]  = UInt8(counter & 0xFF)
            nonce[9]  = UInt8((counter >> 8) & 0xFF)
            nonce[10] = UInt8((counter >> 16) & 0xFF)
            nonce[11] = UInt8((counter >> 24) & 0xFF)
        }
        return nonce
    }

    public static func aes128CCMEncrypt(
        plaintext: Data,
        key: Data,
        noncePrefix4: Data,
        counter: UInt32,
        tagLength: Int = 4,
        bigEndianCounter: Bool = false
    ) -> Data {
        let keyBytes = [UInt8](key)
        let ptBytes = [UInt8](plaintext)
        let nonce12 = buildCCMNonce(prefix4: noncePrefix4, counter: counter, bigEndianCounter: bigEndianCounter)
        let length = ptBytes.count
        let mPrime = UInt8((tagLength - 2) / 2)

        var b0 = [UInt8](repeating: 0, count: 16)
        b0[0] = (mPrime << 3) | 0x02
        for i in 0..<12 { b0[1 + i] = nonce12[i] }
        b0[13] = UInt8((length >> 16) & 0xFF)
        b0[14] = UInt8((length >> 8) & 0xFF)
        b0[15] = UInt8(length & 0xFF)

        var x = aes128ECBBlock(b0, key: keyBytes)
        var offset = 0
        while offset < length {
            var block = [UInt8](repeating: 0, count: 16)
            let chunk = min(16, length - offset)
            for i in 0..<chunk {
                block[i] = ptBytes[offset + i] ^ x[i]
            }
            for i in chunk..<16 {
                block[i] = x[i]
            }
            x = aes128ECBBlock(block, key: keyBytes)
            offset += 16
        }
        let rawTag = Array(x[0..<tagLength])

        var a0 = [UInt8](repeating: 0, count: 16)
        a0[0] = 0x02
        for i in 0..<12 { a0[1 + i] = nonce12[i] }
        let s0 = aes128ECBBlock(a0, key: keyBytes)
        var encTag = [UInt8](repeating: 0, count: tagLength)
        for i in 0..<tagLength { encTag[i] = rawTag[i] ^ s0[i] }

        var ciphertext = [UInt8](repeating: 0, count: length)
        var blockIdx: UInt32 = 1
        offset = 0
        while offset < length {
            var ai = [UInt8](repeating: 0, count: 16)
            ai[0] = 0x02
            for i in 0..<12 { ai[1 + i] = nonce12[i] }
            ai[13] = UInt8((blockIdx >> 16) & 0xFF)
            ai[14] = UInt8((blockIdx >> 8) & 0xFF)
            ai[15] = UInt8(blockIdx & 0xFF)
            let si = aes128ECBBlock(ai, key: keyBytes)
            let chunk = min(16, length - offset)
            for i in 0..<chunk {
                ciphertext[offset + i] = ptBytes[offset + i] ^ si[i]
            }
            offset += 16
            blockIdx += 1
        }

        var out = Data(ciphertext)
        out.append(contentsOf: encTag)
        return out
    }

    public static func aes128CCMDecrypt(
        ciphertextWithTag: Data,
        key: Data,
        noncePrefix4: Data,
        counter: UInt32,
        tagLength: Int = 4,
        bigEndianCounter: Bool = false
    ) -> Data? {
        let bytes = [UInt8](ciphertextWithTag)
        guard bytes.count >= tagLength else { return nil }
        let keyBytes = [UInt8](key)
        let nonce12 = buildCCMNonce(prefix4: noncePrefix4, counter: counter, bigEndianCounter: bigEndianCounter)
        let length = bytes.count - tagLength
        let ctBytes = Array(bytes[0..<length])
        let encTag = Array(bytes[length..<bytes.count])
        let mPrime = UInt8((tagLength - 2) / 2)

        var a0 = [UInt8](repeating: 0, count: 16)
        a0[0] = 0x02
        for i in 0..<12 { a0[1 + i] = nonce12[i] }
        let s0 = aes128ECBBlock(a0, key: keyBytes)
        var expectedTag = [UInt8](repeating: 0, count: tagLength)
        for i in 0..<tagLength { expectedTag[i] = encTag[i] ^ s0[i] }

        var plaintext = [UInt8](repeating: 0, count: length)
        var blockIdx: UInt32 = 1
        var offset = 0
        while offset < length {
            var ai = [UInt8](repeating: 0, count: 16)
            ai[0] = 0x02
            for i in 0..<12 { ai[1 + i] = nonce12[i] }
            ai[13] = UInt8((blockIdx >> 16) & 0xFF)
            ai[14] = UInt8((blockIdx >> 8) & 0xFF)
            ai[15] = UInt8(blockIdx & 0xFF)
            let si = aes128ECBBlock(ai, key: keyBytes)
            let chunk = min(16, length - offset)
            for i in 0..<chunk {
                plaintext[offset + i] = ctBytes[offset + i] ^ si[i]
            }
            offset += 16
            blockIdx += 1
        }

        var b0 = [UInt8](repeating: 0, count: 16)
        b0[0] = (mPrime << 3) | 0x02
        for i in 0..<12 { b0[1 + i] = nonce12[i] }
        b0[13] = UInt8((length >> 16) & 0xFF)
        b0[14] = UInt8((length >> 8) & 0xFF)
        b0[15] = UInt8(length & 0xFF)

        var x = aes128ECBBlock(b0, key: keyBytes)
        offset = 0
        while offset < length {
            var block = [UInt8](repeating: 0, count: 16)
            let chunk = min(16, length - offset)
            for i in 0..<chunk {
                block[i] = plaintext[offset + i] ^ x[i]
            }
            for i in chunk..<16 {
                block[i] = x[i]
            }
            x = aes128ECBBlock(block, key: keyBytes)
            offset += 16
        }

        var diff: UInt8 = 0
        for i in 0..<tagLength {
            diff |= (x[i] ^ expectedTag[i])
        }
        guard diff == 0 else { return nil }
        return Data(plaintext)
    }

    // MARK: - Unified Post-Auth Payload Encryption / Decryption
    public static func encryptPostAuth(
        _ plaintext: Data,
        keys: MiWearSessionKeys,
        mode: MiWearPostAuthCipherMode,
        counter: UInt32,
        frameSequence: UInt8
    ) -> Data {
        switch mode {
        case .velaV5CTR:
            return aes128CTR(data: plaintext, key: keys.encKey, iv: keys.encKey)
        case .miWearCTRNonceBE:
            let iv = buildCTRNonceIV(prefix4: keys.encNonce, counter: counter, bigEndian: true)
            return aes128CTR(data: plaintext, key: keys.encKey, iv: iv)
        case .miWearCTRNonceLE:
            let iv = buildCTRNonceIV(prefix4: keys.encNonce, counter: counter, bigEndian: false)
            return aes128CTR(data: plaintext, key: keys.encKey, iv: iv)
        case .miWearCTRZeroIV:
            return aes128CTR(data: plaintext, key: keys.encKey, iv: Data(repeating: 0, count: 16))
        case .ccmSequenceLE:
            return aes128CCMEncrypt(plaintext: plaintext, key: keys.encKey, noncePrefix4: keys.encNonce, counter: UInt32(frameSequence), tagLength: 4, bigEndianCounter: false)
        case .ccmCounter0:
            return aes128CCMEncrypt(plaintext: plaintext, key: keys.encKey, noncePrefix4: keys.encNonce, counter: 0, tagLength: 4, bigEndianCounter: false)
        case .ccmCounter1:
            return aes128CCMEncrypt(plaintext: plaintext, key: keys.encKey, noncePrefix4: keys.encNonce, counter: counter &+ 1, tagLength: 4, bigEndianCounter: false)
        case .ccmCounter0BE:
            return aes128CCMEncrypt(plaintext: plaintext, key: keys.encKey, noncePrefix4: keys.encNonce, counter: counter, tagLength: 4, bigEndianCounter: true)
        case .ccmTag8LE:
            return aes128CCMEncrypt(plaintext: plaintext, key: keys.encKey, noncePrefix4: keys.encNonce, counter: counter, tagLength: 8, bigEndianCounter: false)
        case .plain:
            return plaintext
        }
    }

    public static func decryptPostAuth(
        _ ciphertext: Data,
        keys: MiWearSessionKeys,
        mode: MiWearPostAuthCipherMode,
        counter: UInt32,
        frameSequence: UInt8
    ) -> Data? {
        switch mode {
        case .velaV5CTR:
            return aes128CTR(data: ciphertext, key: keys.decKey, iv: keys.decKey)
        case .miWearCTRNonceBE:
            let iv = buildCTRNonceIV(prefix4: keys.decNonce, counter: counter, bigEndian: true)
            return aes128CTR(data: ciphertext, key: keys.decKey, iv: iv)
        case .miWearCTRNonceLE:
            let iv = buildCTRNonceIV(prefix4: keys.decNonce, counter: counter, bigEndian: false)
            return aes128CTR(data: ciphertext, key: keys.decKey, iv: iv)
        case .miWearCTRZeroIV:
            return aes128CTR(data: ciphertext, key: keys.decKey, iv: Data(repeating: 0, count: 16))
        case .ccmSequenceLE:
            return aes128CCMDecrypt(ciphertextWithTag: ciphertext, key: keys.decKey, noncePrefix4: keys.decNonce, counter: UInt32(frameSequence), tagLength: 4, bigEndianCounter: false)
        case .ccmCounter0:
            return aes128CCMDecrypt(ciphertextWithTag: ciphertext, key: keys.decKey, noncePrefix4: keys.decNonce, counter: counter, tagLength: 4, bigEndianCounter: false)
        case .ccmCounter1:
            return aes128CCMDecrypt(ciphertextWithTag: ciphertext, key: keys.decKey, noncePrefix4: keys.decNonce, counter: counter &+ 1, tagLength: 4, bigEndianCounter: false)
        case .ccmCounter0BE:
            return aes128CCMDecrypt(ciphertextWithTag: ciphertext, key: keys.decKey, noncePrefix4: keys.decNonce, counter: counter, tagLength: 4, bigEndianCounter: true)
        case .ccmTag8LE:
            return aes128CCMDecrypt(ciphertextWithTag: ciphertext, key: keys.decKey, noncePrefix4: keys.decNonce, counter: counter, tagLength: 8, bigEndianCounter: false)
        case .plain:
            return ciphertext
        }
    }

    // MARK: - Hex Helpers
    public static func dataFromHex(_ hex: String) -> Data? {
        let clean = hex.trimmingCharacters(in: .whitespacesAndNewlines)
            .replacingOccurrences(of: ":", with: "")
            .replacingOccurrences(of: " ", with: "")
            .replacingOccurrences(of: "0x", with: "", options: .caseInsensitive)
        guard clean.count % 2 == 0, !clean.isEmpty else { return nil }
        var out = Data(capacity: clean.count / 2)
        var idx = clean.startIndex
        while idx < clean.endIndex {
            let next = clean.index(idx, offsetBy: 2)
            guard let byte = UInt8(clean[idx..<next], radix: 16) else { return nil }
            out.append(byte)
            idx = next
        }
        return out
    }

    public static func hexString(_ data: Data) -> String {
        data.map { String(format: "%02x", $0) }.joined()
    }
}
