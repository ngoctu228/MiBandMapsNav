import Foundation
import SQLite3

public struct ExtractedBandCredential: Identifiable, Equatable, Codable, Sendable {
    public let id: String
    public let name: String
    public let authKeyHex: String
    public let macAddress: String
    public let model: String
    public let region: String
    public let source: String

    public init(
        id: String = UUID().uuidString,
        name: String,
        authKeyHex: String,
        macAddress: String = "",
        model: String = "",
        region: String = "GL",
        source: String = ""
    ) {
        self.id = id
        self.name = name
        self.authKeyHex = authKeyHex.lowercased()
        self.macAddress = macAddress.uppercased()
        self.model = model
        self.region = region
        self.source = source
    }
}

public struct MiFitnessScanReport: Sendable {
    public let credentials: [ExtractedBandCredential]
    public let filesScanned: Int
    public let sqliteOpened: Int
    public let rowsInspected: Int
    public let blobsDecoded: Int
    public let notes: [String]
}

public enum MiFitnessFolderParser {
    private static let keyNames = Set([
        "encryptkey", "encrypt_key", "authkey", "auth_key",
        "connectkey", "connect_key", "communicatekey", "communicate_key",
        "token", "blekey", "ble_key", "bindkey", "bind_key",
        "devicekey", "device_key", "aeskey", "aes_key", "secretkey"
    ])
    private static let macNames = Set(["mac", "macaddress", "mac_address", "btmac", "blemac", "address"])
    private static let modelNames = Set(["model", "devicemodel", "device_model", "productmodel", "product_model"])
    private static let nameNames = Set(["name", "devicename", "device_name", "alias", "nickname"])
    private static let maxBinaryFileBytes = 15 * 1024 * 1024

    private final class ScanStats {
        var filesScanned = 0
        var sqliteOpened = 0
        var rowsInspected = 0
        var blobsDecoded = 0
        var notes: [String] = []
    }

    public static func scanFolderAlreadyAccessedWithReport(at folderURL: URL) -> MiFitnessScanReport {
        let stats = ScanStats()
        let creds = scanFolderInternal(at: folderURL, stats: stats)
        return MiFitnessScanReport(
            credentials: creds,
            filesScanned: stats.filesScanned,
            sqliteOpened: stats.sqliteOpened,
            rowsInspected: stats.rowsInspected,
            blobsDecoded: stats.blobsDecoded,
            notes: stats.notes
        )
    }

    public static func scanAppDocumentsFolderWithReport() -> MiFitnessScanReport {
        guard let docsURL = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first else {
            return MiFitnessScanReport(credentials: [], filesScanned: 0, sqliteOpened: 0, rowsInspected: 0, blobsDecoded: 0, notes: ["No Documents dir"])
        }
        let stats = ScanStats()
        let creds = scanFolderInternal(at: docsURL, stats: stats)
        return MiFitnessScanReport(
            credentials: creds,
            filesScanned: stats.filesScanned,
            sqliteOpened: stats.sqliteOpened,
            rowsInspected: stats.rowsInspected,
            blobsDecoded: stats.blobsDecoded,
            notes: stats.notes
        )
    }

    public static func scanSingleFileWithReport(at fileURL: URL) -> MiFitnessScanReport {
        let accessed = fileURL.startAccessingSecurityScopedResource()
        defer { if accessed { fileURL.stopAccessingSecurityScopedResource() } }

        let stats = ScanStats()
        let ext = fileURL.pathExtension.lowercased()
        let creds: [ExtractedBandCredential]
        if ext == "zip" {
            if let zipData = try? Data(contentsOf: fileURL) {
                creds = scanZipDataInternal(zipData, stats: stats)
            } else {
                stats.notes.append("Không đọc được file ZIP")
                creds = []
            }
        } else {
            creds = deduplicate(parseFiles([fileURL], stats: stats))
        }
        return MiFitnessScanReport(
            credentials: creds,
            filesScanned: stats.filesScanned,
            sqliteOpened: stats.sqliteOpened,
            rowsInspected: stats.rowsInspected,
            blobsDecoded: stats.blobsDecoded,
            notes: stats.notes
        )
    }

    private static func scanZipDataInternal(_ zipData: Data, stats: ScanStats) -> [ExtractedBandCredential] {
        let entries = MiWearInstallSupport.extractZipEntries(from: zipData) { name in
            let lower = name.lowercased()
            return !(name.hasSuffix("/") || lower.contains("__macosx") || lower.hasSuffix(".ds_store"))
        }
        stats.notes.append("ZIP có \(entries.count) file")
        guard !entries.isEmpty else { return [] }

        let fm = FileManager.default
        let tempDir = fm.temporaryDirectory.appendingPathComponent("mibandnav_zip_\(UUID().uuidString)")
        try? fm.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: tempDir) }

        for (relativePath, data) in entries {
            let safeRel = relativePath
                .trimmingCharacters(in: CharacterSet(charactersIn: "/"))
                .replacingOccurrences(of: "..", with: "_")
            guard !safeRel.isEmpty else { continue }
            let destURL = tempDir.appendingPathComponent(safeRel)
            try? fm.createDirectory(at: destURL.deletingLastPathComponent(), withIntermediateDirectories: true)
            try? data.write(to: destURL)
        }
        return scanFolderInternal(at: tempDir, stats: stats)
    }

    private static func scanFolderInternal(at folderURL: URL, stats: ScanStats) -> [ExtractedBandCredential] {
        let fm = FileManager.default
        guard let enumerator = fm.enumerator(
            at: folderURL,
            includingPropertiesForKeys: [.isRegularFileKey, .fileSizeKey],
            options: [.skipsHiddenFiles]
        ) else {
            stats.notes.append("Không duyệt được thư mục \(folderURL.lastPathComponent)")
            return []
        }

        var phase1Files: [URL] = []
        var phase2Files: [URL] = []
        var phase3FallbackFiles: [URL] = []

        for case let fileURL as URL in enumerator {
            let vals = try? fileURL.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey])
            guard vals?.isRegularFile == true else { continue }
            let fileSize = vals?.fileSize ?? 0
            if fileSize <= 0 || fileSize > maxBinaryFileBytes { continue }

            let fileName = fileURL.lastPathComponent.lowercased()
            if fileName == ".ds_store" { continue }
            if fileName.hasSuffix("-wal") || fileName.hasSuffix("-shm") || fileName.hasSuffix("-journal") {
                continue
            }

            let pathLower = fileURL.path.lowercased()
            let ext = fileURL.pathExtension.lowercased()

            if ext == "zip" {
                phase1Files.append(fileURL)
            } else if fileName == "manifest.sqlite" ||
                      pathLower.contains("virtualdevice") ||
                      pathLower.contains("mhwcahe") ||
                      pathLower.contains("deviceconfig") {
                if ext.isEmpty || ext == "sqlite" || ext == "db" || ext == "plist" || ext == "json" || ext == "dat" || ext == "bin" {
                    phase1Files.append(fileURL)
                }
            } else if pathLower.contains("database") || pathLower.contains("miwdatalog") {
                if ext.isEmpty || ext == "sqlite" || ext == "db" || ext == "log" || ext == "txt" || ext == "json" || ext == "plist" {
                    phase2Files.append(fileURL)
                }
            } else if ext == "sqlite" || ext == "db" || ext == "plist" || ext == "json" || ext.isEmpty {
                phase3FallbackFiles.append(fileURL)
            }
        }

        phase1Files.sort { a, b in
            let score: (URL) -> Int = { u in
                let p = u.path.lowercased()
                var s = 0
                if p.contains("virtualdevice") { s += 100 }
                if u.lastPathComponent.lowercased() == "manifest.sqlite" { s += 50 }
                if p.contains("registerlist") { s += 30 }
                if p.contains("mhwcahe") { s += 10 }
                return s
            }
            return score(a) > score(b)
        }

        var found = parseFiles(phase1Files, stats: stats)
        if found.isEmpty { found = parseFiles(phase2Files, stats: stats) }
        if found.isEmpty { found = parseFiles(phase3FallbackFiles, stats: stats) }
        return deduplicate(found)
    }

    private static func parseFiles(_ urls: [URL], stats: ScanStats) -> [ExtractedBandCredential] {
        var found: [ExtractedBandCredential] = []
        for url in urls {
            stats.filesScanned += 1
            let ext = url.pathExtension.lowercased()
            if ext == "zip" {
                if let zipData = try? Data(contentsOf: url) {
                    found.append(contentsOf: scanZipDataInternal(zipData, stats: stats))
                }
            } else if ext == "sqlite" || ext == "db" || isSQLiteFileHeader(url) {
                found.append(contentsOf: parseSQLiteSafely(at: url, stats: stats))
            } else if ext == "log" || ext == "txt" {
                found.append(contentsOf: parseTextLogTail(at: url))
            } else if let data = try? Data(contentsOf: url) {
                stats.blobsDecoded += 1
                found.append(contentsOf: parseBlob(
                    data,
                    regionHint: guessRegion(from: url.path),
                    sourceLabel: url.lastPathComponent,
                    depth: 0
                ))
            }
        }
        return found
    }

    private static func isSQLiteFileHeader(_ url: URL) -> Bool {
        guard let handle = try? FileHandle(forReadingFrom: url) else { return false }
        defer { try? handle.close() }
        guard let head = try? handle.read(upToCount: 16), head.count >= 15 else { return false }
        return String(data: head, encoding: .ascii)?.hasPrefix("SQLite format 3") == true
    }

    private static func parseSQLiteSafely(at url: URL, stats: ScanStats) -> [ExtractedBandCredential] {
        let fm = FileManager.default
        let tempDir = fm.temporaryDirectory.appendingPathComponent("mibandnav_sql_\(UUID().uuidString)")
        try? fm.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: tempDir) }

        let destDB = tempDir.appendingPathComponent(url.lastPathComponent)
        do {
            try fm.copyItem(at: url, to: destDB)
            for suffix in ["-wal", "-shm", "-journal"] {
                let sidecar = URL(fileURLWithPath: url.path + suffix)
                if fm.fileExists(atPath: sidecar.path) {
                    try? fm.copyItem(at: sidecar, to: URL(fileURLWithPath: destDB.path + suffix))
                }
            }
            let relLabel = url.deletingLastPathComponent().lastPathComponent + "/" + url.lastPathComponent
            return parseSQLiteAtTempURL(destDB, sourceLabel: relLabel, stats: stats)
        } catch {
            stats.notes.append("Lỗi copy \(url.lastPathComponent): \(error.localizedDescription)")
            return []
        }
    }

    private static func parseSQLiteAtTempURL(
        _ dbURL: URL,
        sourceLabel: String,
        stats: ScanStats
    ) -> [ExtractedBandCredential] {
        var db: OpaquePointer?
        var rc = sqlite3_open_v2(dbURL.path, &db, SQLITE_OPEN_READWRITE, nil)
        if rc != SQLITE_OK {
            if let db { sqlite3_close(db) }
            db = nil
            rc = sqlite3_open_v2(dbURL.path, &db, SQLITE_OPEN_READONLY, nil)
        }
        guard rc == SQLITE_OK, let db else {
            stats.notes.append("Không mở được SQLite \(sourceLabel) (rc=\(rc))")
            return []
        }
        defer { sqlite3_close(db) }
        stats.sqliteOpened += 1

        var tables: [String] = []
        var stmt: OpaquePointer?
        if sqlite3_prepare_v2(db, "SELECT name FROM sqlite_master WHERE type='table'", -1, &stmt, nil) == SQLITE_OK {
            while sqlite3_step(stmt) == SQLITE_ROW {
                if let cStr = sqlite3_column_text(stmt, 0) {
                    tables.append(String(cString: cStr))
                }
            }
        }
        sqlite3_finalize(stmt)

        var results: [ExtractedBandCredential] = []
        for table in tables {
            let escaped = table.replacingOccurrences(of: "\"", with: "\"\"")
            var qStmt: OpaquePointer?
            guard sqlite3_prepare_v2(db, "SELECT * FROM \"\(escaped)\" LIMIT 500", -1, &qStmt, nil) == SQLITE_OK else {
                continue
            }
            defer { sqlite3_finalize(qStmt) }

            let colCount = sqlite3_column_count(qStmt)
            while sqlite3_step(qStmt) == SQLITE_ROW {
                stats.rowsInspected += 1
                var rowRegion = guessRegion(from: sourceLabel)
                var rowBlobs: [Data] = []
                var rowTexts: [String] = []

                for c in 0..<colCount {
                    let colType = sqlite3_column_type(qStmt, c)
                    if colType == SQLITE_TEXT, let ptr = sqlite3_column_text(qStmt, c) {
                        let str = String(cString: ptr)
                        if guessRegion(from: str) == "GL" { rowRegion = "GL" }
                        rowTexts.append(str)
                    } else if colType == SQLITE_BLOB, let ptr = sqlite3_column_blob(qStmt, c) {
                        let len = Int(sqlite3_column_bytes(qStmt, c))
                        if len > 0 {
                            rowBlobs.append(Data(bytes: ptr, count: len))
                        }
                    }
                }

                for blob in rowBlobs {
                    stats.blobsDecoded += 1
                    results.append(contentsOf: parseBlob(
                        blob,
                        regionHint: rowRegion,
                        sourceLabel: "\(sourceLabel)/\(table)",
                        depth: 0
                    ))
                }
                for text in rowTexts where text.count >= 24 {
                    if let d = text.data(using: .utf8) {
                        results.append(contentsOf: parseBlob(
                            d,
                            regionHint: rowRegion,
                            sourceLabel: "\(sourceLabel)/\(table)",
                            depth: 0
                        ))
                    }
                }
            }
        }
        return results
    }

    public static func parseBlob(
        _ data: Data,
        regionHint: String = "GL",
        sourceLabel: String = "",
        depth: Int = 0
    ) -> [ExtractedBandCredential] {
        guard depth < 6, !data.isEmpty else { return [] }
        var found: [ExtractedBandCredential] = []

        if let plist = try? PropertyListSerialization.propertyList(from: data, options: [], format: nil) {
            found.append(contentsOf: extractFromPlistOrObject(plist, regionHint: regionHint, sourceLabel: sourceLabel, depth: depth + 1))
        }

        if found.isEmpty {
            let marker = Data("bplist00".utf8)
            var searchStart = data.startIndex
            var scanned = 0
            while scanned < 12, let range = data.range(of: marker, in: searchStart..<data.endIndex) {
                scanned += 1
                let sub = Data(data[range.lowerBound..<data.endIndex])
                if let plist = try? PropertyListSerialization.propertyList(from: sub, options: [], format: nil) {
                    found.append(contentsOf: extractFromPlistOrObject(plist, regionHint: regionHint, sourceLabel: sourceLabel, depth: depth + 1))
                }
                searchStart = range.upperBound
            }
        }

        if found.isEmpty, let jsonObj = try? JSONSerialization.jsonObject(with: data) {
            found.append(contentsOf: extractFromPlistOrObject(jsonObj, regionHint: regionHint, sourceLabel: sourceLabel, depth: depth + 1))
        }

        if found.isEmpty, data.count <= 512 * 1024,
           let text = String(data: data, encoding: .utf8) ?? String(data: data, encoding: .isoLatin1) {
            found.append(contentsOf: extractByRegex(from: text, regionHint: regionHint, sourceLabel: sourceLabel))
        }

        return found
    }

    private static func extractFromKeyedArchiver(
        objects: [Any],
        regionHint: String,
        sourceLabel: String,
        depth: Int
    ) -> [ExtractedBandCredential] {
        func resolveSingle(_ value: Any?) -> Any? {
            guard let v = value else { return nil }
            if let d = v as? [String: Any], let n = d["CF$UID"] as? NSNumber {
                let idx = n.intValue
                return (idx >= 0 && idx < objects.count) ? objects[idx] : nil
            }
            let desc = String(describing: v)
            if desc.contains("CFKeyedArchiverUID") || desc.contains("CF$UID"),
               let r = desc.range(of: #"value\s*=\s*(\d+)"#, options: .regularExpression) {
                let digits = desc[r].filter(\.isNumber)
                if let idx = Int(digits), idx >= 0, idx < objects.count {
                    return objects[idx]
                }
            }
            return v
        }

        var out: [ExtractedBandCredential] = []

        for item in objects {
            if let subData = item as? Data, subData.count > 16 {
                out.append(contentsOf: parseBlob(subData, regionHint: regionHint, sourceLabel: sourceLabel, depth: depth + 1))
                continue
            }
            guard let dict = item as? [String: Any] else { continue }

            if let keys = dict["NS.keys"] as? [Any], let vals = dict["NS.objects"] as? [Any] {
                var resolvedMap: [String: Any] = [:]
                for i in 0..<min(keys.count, vals.count) {
                    if let k = resolveSingle(keys[i]) as? String, let v = resolveSingle(vals[i]) {
                        resolvedMap[k] = v
                    }
                }
                out.append(contentsOf: extractFromPlistOrObject(resolvedMap, regionHint: regionHint, sourceLabel: sourceLabel, depth: depth + 1))
                continue
            }

            var resolvedDict: [String: Any] = [:]
            for (k, v) in dict {
                if let rv = resolveSingle(v) {
                    if let innerDict = rv as? [String: Any], let nsStr = innerDict["NS.string"] as? String {
                        resolvedDict[k] = nsStr
                    } else if let innerDict = rv as? [String: Any], let nsData = innerDict["NS.data"] as? Data {
                        resolvedDict[k] = nsData
                    } else {
                        resolvedDict[k] = rv
                    }
                }
            }

            if let nsData = resolvedDict["NS.data"] as? Data, nsData.count > 16 {
                out.append(contentsOf: parseBlob(nsData, regionHint: regionHint, sourceLabel: sourceLabel, depth: depth + 1))
            }

            if let cred = extractCredentialFromDict(resolvedDict, regionHint: regionHint, sourceLabel: sourceLabel) {
                out.append(cred)
            }
        }
        return out
    }

    private static func extractFromPlistOrObject(
        _ obj: Any,
        regionHint: String,
        sourceLabel: String,
        depth: Int
    ) -> [ExtractedBandCredential] {
        guard depth < 10 else { return [] }
        var out: [ExtractedBandCredential] = []

        if let data = obj as? Data {
            if data.count > 16 {
                out.append(contentsOf: parseBlob(data, regionHint: regionHint, sourceLabel: sourceLabel, depth: depth))
            }
            return out
        }

        if let arr = obj as? [Any] {
            for item in arr {
                out.append(contentsOf: extractFromPlistOrObject(item, regionHint: regionHint, sourceLabel: sourceLabel, depth: depth + 1))
            }
            return out
        }

        if let str = obj as? String {
            let trimmed = str.trimmingCharacters(in: .whitespacesAndNewlines)
            if trimmed.hasPrefix("{") || trimmed.hasPrefix("[") {
                if let d = trimmed.data(using: .utf8), let json = try? JSONSerialization.jsonObject(with: d) {
                    out.append(contentsOf: extractFromPlistOrObject(json, regionHint: regionHint, sourceLabel: sourceLabel, depth: depth + 1))
                }
            }
            if out.isEmpty && trimmed.count >= 22 {
                out.append(contentsOf: extractByRegex(from: trimmed, regionHint: regionHint, sourceLabel: sourceLabel))
            }
            return out
        }

        guard let dict = obj as? [String: Any] else { return [] }

        if let objects = dict["$objects"] as? [Any] {
            return extractFromKeyedArchiver(objects: objects, regionHint: regionHint, sourceLabel: sourceLabel, depth: depth)
        }

        if let cred = extractCredentialFromDict(dict, regionHint: regionHint, sourceLabel: sourceLabel) {
            out.append(cred)
        }

        for (k, v) in dict {
            let childRegion = guessRegion(from: k) == "GL" ? "GL" : regionHint
            out.append(contentsOf: extractFromPlistOrObject(v, regionHint: childRegion, sourceLabel: sourceLabel, depth: depth + 1))
        }
        return out
    }

    private static func extractCredentialFromDict(
        _ dict: [String: Any],
        regionHint: String,
        sourceLabel: String
    ) -> ExtractedBandCredential? {
        var authHex: String?
        var mac = ""
        var model = ""
        var name = ""
        var localRegion = regionHint

        for (k, v) in dict {
            let kl = k.lowercased()
            if guessRegion(from: k) == "GL" { localRegion = "GL" }

            if keyNames.contains(kl), let hex = normalizeAuthKeyHex(from: v) {
                authHex = hex
            } else if macNames.contains(kl), let s = v as? String {
                mac = s
            } else if modelNames.contains(kl), let s = v as? String {
                model = s
            } else if nameNames.contains(kl), let s = v as? String {
                name = s
            }

            if let s = v as? String, guessRegion(from: s) == "GL",
               (kl.contains("region") || kl.contains("server") || kl.contains("country")) {
                localRegion = "GL"
            }
        }

        guard let hex = authHex else { return nil }
        let displayName = !name.isEmpty ? name : (!model.isEmpty ? model : "Xiaomi Band")
        return ExtractedBandCredential(
            name: displayName,
            authKeyHex: hex,
            macAddress: mac,
            model: model,
            region: localRegion,
            source: sourceLabel
        )
    }

    private static func parseTextLogTail(at url: URL) -> [ExtractedBandCredential] {
        guard let handle = try? FileHandle(forReadingFrom: url) else { return [] }
        defer { try? handle.close() }

        let maxBytes: UInt64 = 512 * 1024
        let size = (try? handle.seekToEnd()) ?? 0
        if size > maxBytes {
            try? handle.seek(toOffset: size - maxBytes)
        } else {
            try? handle.seek(toOffset: 0)
        }
        guard let data = try? handle.readToEnd(),
              let text = String(data: data, encoding: .utf8) ?? String(data: data, encoding: .isoLatin1) else {
            return []
        }
        return extractByRegex(from: text, regionHint: guessRegion(from: url.path), sourceLabel: url.lastPathComponent)
    }

    private static func extractByRegex(from text: String, regionHint: String, sourceLabel: String) -> [ExtractedBandCredential] {
        let keyGroup = #"(?:encryptKey|encrypt_key|authKey|auth_key|connectKey|connect_key|communicateKey|communicate_key|bindKey|bind_key|bleKey|ble_key|token)"#
        let pattern = "(?i)\(keyGroup)" + #"["'\s:=\\]+([0-9a-fA-F]{32}|[A-Za-z0-9+/]{22}==)"#
        guard let regex = try? NSRegularExpression(pattern: pattern),
              let macRegex = try? NSRegularExpression(pattern: #"([0-9A-Fa-f]{2}(?::[0-9A-Fa-f]{2}){5})"#),
              let modelRegex = try? NSRegularExpression(pattern: #"(miwear\.watch\.[a-zA-Z0-9._-]+|lchz\.watch\.[a-zA-Z0-9._-]+|hmpace\.[a-zA-Z0-9._-]+)"#) else {
            return []
        }

        let ns = text as NSString
        let matches = regex.matches(in: text, range: NSRange(location: 0, length: ns.length))
        var out: [ExtractedBandCredential] = []

        for m in matches where m.numberOfRanges >= 2 {
            let rawToken = ns.substring(with: m.range(at: 1))
            guard let hex = normalizeAuthKeyHex(from: rawToken) else { continue }
            let winStart = max(0, m.range.location - 250)
            let winEnd = min(ns.length, m.range.location + m.range.length + 250)
            let windowRange = NSRange(location: winStart, length: winEnd - winStart)

            let mac = macRegex.firstMatch(in: text, range: windowRange).map { ns.substring(with: $0.range(at: 1)) } ?? ""
            let model = modelRegex.firstMatch(in: text, range: windowRange).map { ns.substring(with: $0.range(at: 1)) } ?? ""
            out.append(ExtractedBandCredential(
                name: model.isEmpty ? "Xiaomi Band" : model,
                authKeyHex: hex,
                macAddress: mac,
                model: model,
                region: regionHint,
                source: sourceLabel
            ))
        }
        return out
    }

    private static func normalizeAuthKeyHex(from value: Any) -> String? {
        if let d = value as? Data, d.count == 16 {
            return MiWearCrypto.hexString(d)
        }
        guard let s = value as? String else { return nil }
        let trimmed = s.trimmingCharacters(in: .whitespacesAndNewlines)
        if isHex32(trimmed) {
            return trimmed.lowercased()
        }
        if trimmed.count >= 22 && trimmed.count <= 28,
           let decoded = Data(base64Encoded: trimmed, options: .ignoreUnknownCharacters),
           decoded.count == 16 {
            return MiWearCrypto.hexString(decoded)
        }
        return nil
    }

    private static func isHex32(_ s: String) -> Bool {
        let t = s.trimmingCharacters(in: .whitespacesAndNewlines)
        guard t.count == 32 else { return false }
        return t.unicodeScalars.allSatisfy {
            ($0.value >= 48 && $0.value <= 57) || ($0.value >= 65 && $0.value <= 70) || ($0.value >= 97 && $0.value <= 102)
        }
    }

    private static func guessRegion(from text: String) -> String {
        let l = text.lowercased()
        if l.contains("registerlist_cn") || l.contains("_cn") { return "CN" }
        if l.contains("_de") || l.contains("_sg") || l.contains("_us") || l.contains("global") || l.contains("m67gl") { return "GL" }
        return "GL"
    }

    private static func deduplicate(_ list: [ExtractedBandCredential]) -> [ExtractedBandCredential] {
        var bestByKey: [String: ExtractedBandCredential] = [:]
        for item in list {
            if let existing = bestByKey[item.authKeyHex] {
                let newScore = (item.macAddress.isEmpty ? 0 : 1) + (item.model.isEmpty ? 0 : 1)
                let oldScore = (existing.macAddress.isEmpty ? 0 : 1) + (existing.model.isEmpty ? 0 : 1)
                if newScore > oldScore {
                    bestByKey[item.authKeyHex] = item
                }
            } else {
                bestByKey[item.authKeyHex] = item
            }
        }
        return Array(bestByKey.values).sorted { $0.name < $1.name }
    }
}
