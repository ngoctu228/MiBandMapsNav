import Foundation
import Compression

public struct RpkManifestMetadata: Equatable, Sendable {
    public let packageName: String
    public let name: String
    public let versionName: String
    public let versionCode: UInt32
    public let hasCertificate: Bool
}

public enum MiWearInstallSupport {
    public static let defaultMaxFragmentPayload = 880

    public static func describe(_ packet: MiWearParsedPacket) -> String {
        let fields = packet.fields.map { f -> String in
            if let v = f.varint { return "\(f.number)=\(v)" }
            if let v = f.fixed32 { return "\(f.number)=0x\(String(v, radix: 16))" }
            if let v = f.fixed64 { return "\(f.number)=0x\(String(v, radix: 16))" }
            if let b = f.bytes { return "\(f.number)=\(b.count)B:\(MiWearCrypto.hexString(b.prefix(12)))" }
            return "\(f.number)=?"
        }.joined(separator: ", ")
        return "type=\(packet.type), sub=\(packet.subtype), fields=[\(fields)]"
    }

    public static func buildMassDataBlock(fileData: Data, md5sum: Data? = nil, resumeOffset: Int = 0) -> Data {
        let fullMD5 = md5sum ?? MiWearCrypto.md5(fileData)
        let slice = resumeOffset > 0 && resumeOffset < fileData.count
            ? Data(fileData.dropFirst(resumeOffset))
            : fileData
        let payloadLen = UInt32(slice.count)

        var block = Data(capacity: 2 + 16 + 4 + slice.count + 4)
        block.append(0x00)
        block.append(0x40)
        block.append(fullMD5)
        block.append(UInt8(payloadLen & 0xFF))
        block.append(UInt8((payloadLen >> 8) & 0xFF))
        block.append(UInt8((payloadLen >> 16) & 0xFF))
        block.append(UInt8((payloadLen >> 24) & 0xFF))
        block.append(slice)

        let crc = MiWearCrypto.crc32IEEE(block)
        block.append(UInt8(crc & 0xFF))
        block.append(UInt8((crc >> 8) & 0xFF))
        block.append(UInt8((crc >> 16) & 0xFF))
        block.append(UInt8((crc >> 24) & 0xFF))
        return block
    }

    public static func fragmentMassBlock(
        _ massBlock: Data,
        maxFragmentSize: Int = defaultMaxFragmentPayload
    ) -> [Data] {
        let bytes = [UInt8](massBlock)
        guard !bytes.isEmpty else { return [] }
        let step = max(64, maxFragmentSize)
        let totalFragments = (bytes.count + step - 1) / step
        let totalU16 = UInt16(totalFragments)

        var fragments: [Data] = []
        fragments.reserveCapacity(totalFragments)

        for i in 0..<totalFragments {
            let start = i * step
            let end = min(start + step, bytes.count)
            let index1Based = UInt16(i + 1)

            var frag = Data(capacity: 4 + (end - start))
            frag.append(UInt8(totalU16 & 0xFF))
            frag.append(UInt8((totalU16 >> 8) & 0xFF))
            frag.append(UInt8(index1Based & 0xFF))
            frag.append(UInt8((index1Based >> 8) & 0xFF))
            frag.append(contentsOf: bytes[start..<end])
            fragments.append(frag)
        }
        return fragments
    }

    public static func parseRpkMetadata(from rpkData: Data) -> RpkManifestMetadata? {
        let entries = extractZipEntries(from: rpkData) { name in
            let lower = name.lowercased()
            return lower == "manifest.json" || lower == "meta-inf/cert"
        }
        guard let manifestBytes = entries["manifest.json"] ?? entries["MANIFEST.JSON"],
              let json = try? JSONSerialization.jsonObject(with: manifestBytes) as? [String: Any],
              let pkg = json["package"] as? String else {
            return nil
        }

        let name = (json["name"] as? String) ?? pkg
        let versionName = (json["versionName"] as? String) ?? "1.0.0"
        let versionCode: UInt32
        if let v = json["versionCode"] as? NSNumber {
            versionCode = v.uint32Value
        } else if let s = json["versionCode"] as? String, let v = UInt32(s) {
            versionCode = v
        } else {
            versionCode = 1
        }
        let hasCert = entries.keys.contains(where: { $0.uppercased() == "META-INF/CERT" })
        return RpkManifestMetadata(
            packageName: pkg,
            name: name,
            versionName: versionName,
            versionCode: versionCode,
            hasCertificate: hasCert
        )
    }

    public static func extractZipEntries(
        from zipData: Data,
        filter: (String) -> Bool
    ) -> [String: Data] {
        let bytes = [UInt8](zipData)
        guard bytes.count >= 22 else { return [:] }

        var eocdOffset = -1
        let minSearch = max(0, bytes.count - 65557)
        for i in stride(from: bytes.count - 22, through: minSearch, by: -1) {
            if bytes[i] == 0x50 && bytes[i + 1] == 0x4B && bytes[i + 2] == 0x05 && bytes[i + 3] == 0x06 {
                eocdOffset = i
                break
            }
        }
        guard eocdOffset >= 0 else { return [:] }

        let totalEntries = Int(readU16LE(bytes, eocdOffset + 10))
        var cdOffset = Int(readU32LE(bytes, eocdOffset + 16))
        var results: [String: Data] = [:]

        for _ in 0..<totalEntries {
            guard cdOffset + 46 <= bytes.count,
                  bytes[cdOffset] == 0x50 && bytes[cdOffset + 1] == 0x4B &&
                  bytes[cdOffset + 2] == 0x01 && bytes[cdOffset + 3] == 0x02 else {
                break
            }

            let method = readU16LE(bytes, cdOffset + 10)
            let compSize = Int(readU32LE(bytes, cdOffset + 20))
            let uncompSize = Int(readU32LE(bytes, cdOffset + 24))
            let nameLen = Int(readU16LE(bytes, cdOffset + 28))
            let extraLen = Int(readU16LE(bytes, cdOffset + 30))
            let commentLen = Int(readU16LE(bytes, cdOffset + 32))
            let localHeaderOffset = Int(readU32LE(bytes, cdOffset + 42))

            let nameStart = cdOffset + 46
            guard nameStart + nameLen <= bytes.count else { break }
            let name = String(bytes: bytes[nameStart..<(nameStart + nameLen)], encoding: .utf8) ?? ""
            cdOffset = nameStart + nameLen + extraLen + commentLen

            guard filter(name) else { continue }
            guard localHeaderOffset + 30 <= bytes.count,
                  bytes[localHeaderOffset] == 0x50 && bytes[localHeaderOffset + 1] == 0x4B &&
                  bytes[localHeaderOffset + 2] == 0x03 && bytes[localHeaderOffset + 3] == 0x04 else {
                continue
            }

            let localNameLen = Int(readU16LE(bytes, localHeaderOffset + 26))
            let localExtraLen = Int(readU16LE(bytes, localHeaderOffset + 28))
            let dataStart = localHeaderOffset + 30 + localNameLen + localExtraLen
            guard dataStart + compSize <= bytes.count else { continue }
            let rawSlice = Data(bytes[dataStart..<(dataStart + compSize)])

            if method == 0 {
                results[name] = rawSlice
            } else if method == 8, let inflated = inflateRawDeflate(rawSlice, expectedSize: max(uncompSize, compSize * 4)) {
                results[name] = inflated
            }
        }
        return results
    }

    public static func inflateRawDeflate(_ compressed: Data, expectedSize: Int) -> Data? {
        guard !compressed.isEmpty else { return Data() }
        let capacity = max(expectedSize + 64, 4096)
        var dst = [UInt8](repeating: 0, count: capacity)
        let decodedSize = compressed.withUnsafeBytes { srcPtr -> Int in
            guard let base = srcPtr.baseAddress?.assumingMemoryBound(to: UInt8.self) else { return 0 }
            return compression_decode_buffer(
                &dst,
                capacity,
                base,
                compressed.count,
                nil,
                COMPRESSION_ZLIB
            )
        }
        guard decodedSize > 0 else { return nil }
        return Data(dst.prefix(decodedSize))
    }

    private static func readU16LE(_ b: [UInt8], _ o: Int) -> UInt16 {
        UInt16(b[o]) | (UInt16(b[o + 1]) << 8)
    }

    private static func readU32LE(_ b: [UInt8], _ o: Int) -> UInt32 {
        UInt32(b[o])
            | (UInt32(b[o + 1]) << 8)
            | (UInt32(b[o + 2]) << 16)
            | (UInt32(b[o + 3]) << 24)
    }
}
