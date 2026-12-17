import Foundation
import SQLite3

struct ExtractedKeyCandidate: Identifiable, Equatable {
    let id = UUID()
    let authKeyHex: String
    let sourceLabel: String
    let contextHint: String
}

enum AuthKeyExtractionError: LocalizedError {
    case fileAccessDenied
    case cannotOpenSQLite(String)
    case noAuthKeyFound(String)

    var errorDescription: String? {
        switch self {
        case .fileAccessDenied:
            return "Không có quyền đọc file đã chọn từ Tệp/Filza."
        case .cannotOpenSQLite(let msg):
            return "Không mở được SQLite database: \(msg)"
        case .noAuthKeyFound(let diagnostic):
            return "Không tìm thấy encryptKey trong file này.\n\(diagnostic)"
        }
    }
}

enum AuthKeyExtractor {
    static func normalizeHexKey(_ input: String) -> String {
        input
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .replacingOccurrences(of: "0x", with: "", options: .caseInsensitive)
            .replacingOccurrences(of: " ", with: "")
            .replacingOccurrences(of: ":", with: "")
            .replacingOccurrences(of: "-", with: "")
            .lowercased()
    }

    static func isValidAuthKey(_ hex: String) -> Bool {
        let normalized = normalizeHexKey(hex)
        guard normalized.count == 32 else { return false }
        return normalized.range(of: #"^[0-9a-f]{32}$"#, options: .regularExpression) != nil
    }

    static func hexStringToData(_ hex: String) -> Data? {
        let normalized = normalizeHexKey(hex)
        guard normalized.count % 2 == 0, !normalized.isEmpty else { return nil }
        var data = Data(capacity: normalized.count / 2)
        var index = normalized.startIndex
        while index < normalized.endIndex {
            let nextIndex = normalized.index(index, offsetBy: 2)
            let byteString = normalized[index..<nextIndex]
            guard let byte = UInt8(byteString, radix: 16) else { return nil }
            data.append(byte)
            index = nextIndex
        }
        return data
    }

    static func dataToHexString(_ data: Data, spaced: Bool = false) -> String {
        data.map { String(format: "%02x", $0) }.joined(separator: spaced ? " " : "")
    }

    /// Reads Mi Fitness iOS `manifest.sqlite` or YYCache `data/*` blob files and extracts 32-hex `encryptKey` / `authKey`.
    static func extractFromImportedFile(at securityScopedURL: URL) throws -> [ExtractedKeyCandidate] {
        let hasAccess = securityScopedURL.startAccessingSecurityScopedResource()
        defer {
            if hasAccess {
                securityScopedURL.stopAccessingSecurityScopedResource()
            }
        }

        let tempURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("imported_\(UUID().uuidString)_\(securityScopedURL.lastPathComponent)")
        defer {
            try? FileManager.default.removeItem(at: tempURL)
        }

        let fileData: Data
        do {
            fileData = try Data(contentsOf: securityScopedURL)
            try fileData.write(to: tempURL, options: .atomic)
        } catch {
            throw AuthKeyExtractionError.fileAccessDenied
        }

        var candidates: [ExtractedKeyCandidate] = []
        var diagnostics: [String] = []

        // 1. Scan raw file directly (handles YYCache `data/<filename>` blobs, .plist, .json, .sqlite-wal)
        candidates.append(contentsOf: scanDataBlob(fileData, sourceLabel: securityScopedURL.lastPathComponent))
        candidates.append(contentsOf: carveEmbeddedBinaryPlists(in: fileData, sourceLabel: securityScopedURL.lastPathComponent))

        // 2. Scan SQLite tables + blobs + YYCache `filename` references
        if let sqliteScan = try? scanSQLiteDatabase(at: tempURL) {
            candidates.append(contentsOf: sqliteScan.candidates)
            diagnostics.append(contentsOf: sqliteScan.diagnostics)
        }

        // Deduplicate by authKeyHex while preserving order
        var seen = Set<String>()
        let unique = candidates.filter { seen.insert($0.authKeyHex).inserted }

        guard !unique.isEmpty else {
            let diagSummary = diagnostics.isEmpty
                ? "Kích thước file: \(fileData.count) bytes. Nếu đây là file SQLite dùng YYCache, hãy kiểm tra thư mục con data/ cùng cấp hoặc manifest.sqlite-wal trong Filza."
                : diagnostics.joined(separator: "\n")
            throw AuthKeyExtractionError.noAuthKeyFound(diagSummary)
        }
        return unique
    }

    private static func scanSQLiteDatabase(at url: URL) throws -> (candidates: [ExtractedKeyCandidate], diagnostics: [String]) {
        var db: OpaquePointer?
        let openResult = sqlite3_open_v2(url.path, &db, SQLITE_OPEN_READONLY, nil)
        guard openResult == SQLITE_OK, let db else {
            let message = db.map { String(cString: sqlite3_errmsg($0)) } ?? "sqlite3_open_v2 failed"
            if let db { sqlite3_close(db) }
            throw AuthKeyExtractionError.cannotOpenSQLite(message)
        }
        defer { sqlite3_close(db) }

        var tableNames: [String] = []
        var tablesStmt: OpaquePointer?
        if sqlite3_prepare_v2(db, "SELECT name FROM sqlite_master WHERE type='table'", -1, &tablesStmt, nil) == SQLITE_OK {
            while sqlite3_step(tablesStmt) == SQLITE_ROW {
                if let cName = sqlite3_column_text(tablesStmt, 0) {
                    tableNames.append(String(cString: cName))
                }
            }
        }
        sqlite3_finalize(tablesStmt)

        var found: [ExtractedKeyCandidate] = []
        var diagnostics: [String] = ["Bảng SQLite: \(tableNames.joined(separator: ", "))"]
        var externalFileRefs: [String] = []

        for table in tableNames {
            let escaped = table.replacingOccurrences(of: "\"", with: "\"\"")
            let query = "SELECT * FROM \"\(escaped)\""
            var stmt: OpaquePointer?
            guard sqlite3_prepare_v2(db, query, -1, &stmt, nil) == SQLITE_OK else {
                sqlite3_finalize(stmt)
                continue
            }
            defer { sqlite3_finalize(stmt) }

            let colCount = sqlite3_column_count(stmt)
            var rowCount = 0
            while sqlite3_step(stmt) == SQLITE_ROW {
                rowCount += 1
                var rowHints: [String] = []
                var rowBlobs: [(String, Data)] = []

                for col in 0..<colCount {
                    let colName = sqlite3_column_name(stmt, col).map { String(cString: $0) } ?? "col\(col)"
                    let colType = sqlite3_column_type(stmt, col)
                    switch colType {
                    case SQLITE_TEXT:
                        if let cText = sqlite3_column_text(stmt, col) {
                            let text = String(cString: cText)
                            let lowerCol = colName.lowercased()
                            if (lowerCol.contains("key") || lowerCol.contains("token")) && isValidAuthKey(text) {
                                found.append(
                                    ExtractedKeyCandidate(
                                        authKeyHex: normalizeHexKey(text),
                                        sourceLabel: "SQLite \(table).\(colName)",
                                        contextHint: rowHints.joined(separator: " • ")
                                    )
                                )
                            } else if lowerCol == "filename" && !text.isEmpty {
                                externalFileRefs.append(text)
                            } else if let data = text.data(using: .utf8) {
                                rowBlobs.append(("\(table).\(colName)", data))
                            }
                            if text.count < 80 {
                                rowHints.append("\(colName)=\(text)")
                            }
                        }
                    case SQLITE_BLOB:
                        let byteCount = Int(sqlite3_column_bytes(stmt, col))
                        if byteCount > 0, let bytes = sqlite3_column_blob(stmt, col) {
                            let data = Data(bytes: bytes, count: byteCount)
                            rowBlobs.append(("\(table).\(colName)", data))
                        }
                    default:
                        break
                    }
                }

                for (label, blob) in rowBlobs {
                    let items = scanDataBlob(blob, sourceLabel: label, fallbackHint: rowHints.joined(separator: " • "))
                    found.append(contentsOf: items)
                }

                if rowCount <= 5 && !rowHints.isEmpty {
                    diagnostics.append("Row \(rowCount): \(rowHints.joined(separator: ", "))")
                }
            }
            diagnostics.append("Tổng dòng (\(table)): \(rowCount)")
        }

        if !externalFileRefs.isEmpty {
            diagnostics.append("YYCache trỏ tới file ngoài trong thư mục data/: \(externalFileRefs.prefix(5).joined(separator: ", ")) — hãy chọn file này trong Filza!")
        }

        return (found, diagnostics)
    }

    private static func carveEmbeddedBinaryPlists(in data: Data, sourceLabel: String) -> [ExtractedKeyCandidate] {
        let magic = Data([0x62, 0x70, 0x6C, 0x69, 0x73, 0x74, 0x30, 0x30]) // "bplist00"
        var results: [ExtractedKeyCandidate] = []
        var searchStart = data.startIndex

        while searchStart < data.endIndex,
              let range = data.range(of: magic, options: [], in: searchStart..<data.endIndex) {
            let maxEnd = min(data.endIndex, range.lowerBound + 131_072)
            // Try page-aligned end (4096-byte WAL frames) and trimmed null padding
            var slice = Data(data[range.lowerBound..<maxEnd])
            while slice.last == 0x00 && slice.count > 40 {
                slice.removeLast()
            }
            if let plist = try? PropertyListSerialization.propertyList(from: slice, options: [], format: nil) {
                walkObject(plist, path: "\(sourceLabel)(wal-bplist)", contextHint: "", results: &results)
            }
            searchStart = range.upperBound
        }
        return results
    }

    private static func scanDataBlob(
        _ data: Data,
        sourceLabel: String,
        fallbackHint: String = ""
    ) -> [ExtractedKeyCandidate] {
        var results: [ExtractedKeyCandidate] = []

        // 1. Binary/XML PropertyList (including NSKeyedArchiver `$objects`)
        if let plist = try? PropertyListSerialization.propertyList(from: data, options: [], format: nil) {
            walkObject(plist, path: sourceLabel, contextHint: fallbackHint, results: &results)
        }

        // 2. JSON
        if let json = try? JSONSerialization.jsonObject(with: data, options: []) {
            walkObject(json, path: sourceLabel, contextHint: fallbackHint, results: &results)
        }

        // 3. Raw UTF-8 / Latin1 text regex scan (catches NSKeyedArchiver strings & JSON fragments)
        for encoding in [String.Encoding.utf8, String.Encoding.isoLatin1] {
            guard let text = String(data: data, encoding: encoding) else { continue }

            // Explicit key-value patterns (`encryptKey`, `authKey`, `token`)
            let keyedPattern = #"(?:encryptKey|encrypt_key|authKey|auth_key|secretKey|token)[^0-9a-fA-F]{0,24}([0-9a-fA-F]{32})"#
            extractRegexMatches(pattern: keyedPattern, in: text, sourceLabel: sourceLabel, hint: fallbackHint, results: &results)

            // Also look for any standalone 32-hex token inside a plist/sqlite blob that isn't all zeros
            if results.isEmpty {
                let anyHex32Pattern = #"(?<![0-9a-fA-F])([0-9a-fA-F]{32})(?![0-9a-fA-F])"#
                extractRegexMatches(
                    pattern: anyHex32Pattern,
                    in: text,
                    sourceLabel: "\(sourceLabel) (32-hex)",
                    hint: fallbackHint.isEmpty ? "Chuỗi 32-hex phát hiện trong blob" : fallbackHint,
                    results: &results
                )
            }
        }

        return results
    }

    private static func extractRegexMatches(
        pattern: String,
        in text: String,
        sourceLabel: String,
        hint: String,
        results: inout [ExtractedKeyCandidate]
    ) {
        guard let regex = try? NSRegularExpression(pattern: pattern, options: .caseInsensitive) else { return }
        let range = NSRange(text.startIndex..<text.endIndex, in: text)
        for match in regex.matches(in: text, options: [], range: range) {
            if match.numberOfRanges >= 2, let r = Range(match.range(at: 1), in: text) {
                let hex = String(text[r]).lowercased()
                if hex != String(repeating: "0", count: 32) && hex != String(repeating: "f", count: 32) {
                    results.append(
                        ExtractedKeyCandidate(
                            authKeyHex: hex,
                            sourceLabel: sourceLabel,
                            contextHint: hint
                        )
                    )
                }
            }
        }
    }

    private static func walkObject(
        _ obj: Any,
        path: String,
        contextHint: String,
        results: inout [ExtractedKeyCandidate]
    ) {
        if let dict = obj as? [String: Any] {
            let model = (dict["model"] as? String) ?? (dict["name"] as? String) ?? (dict["mac"] as? String)
            let localHint = [model, contextHint].compactMap { $0 }.filter { !$0.isEmpty }.joined(separator: " • ")

            // Handle NSMutableDictionary archived by NSKeyedArchiver (`NS.keys` + `NS.objects`)
            if let nsKeys = dict["NS.keys"] as? [Any],
               let nsObjects = dict["NS.objects"] as? [Any],
               nsKeys.count == nsObjects.count {
                for (k, v) in zip(nsKeys, nsObjects) {
                    if let keyName = String(describing: k) as String?,
                       let valStr = v as? String,
                       isValidAuthKey(valStr) {
                        results.append(
                            ExtractedKeyCandidate(
                                authKeyHex: normalizeHexKey(valStr),
                                sourceLabel: "\(path) -> \(keyName)",
                                contextHint: localHint
                            )
                        )
                    }
                }
            }

            for (key, value) in dict {
                let lowerKey = key.lowercased()
                if lowerKey.contains("encryptkey")
                    || lowerKey.contains("encrypt_key")
                    || lowerKey.contains("authkey")
                    || lowerKey.contains("auth_key")
                    || lowerKey == "token" {
                    if let str = value as? String {
                        if isValidAuthKey(str) {
                            results.append(
                                ExtractedKeyCandidate(
                                    authKeyHex: normalizeHexKey(str),
                                    sourceLabel: "\(path) -> \(key)",
                                    contextHint: localHint
                                )
                            )
                        } else if let decoded = Data(base64Encoded: str), decoded.count == 16 {
                            results.append(
                                ExtractedKeyCandidate(
                                    authKeyHex: dataToHexString(decoded),
                                    sourceLabel: "\(path) -> \(key) (Base64)",
                                    contextHint: localHint
                                )
                            )
                        }
                    } else if let rawData = value as? Data, rawData.count == 16 {
                        results.append(
                            ExtractedKeyCandidate(
                                authKeyHex: dataToHexString(rawData),
                                sourceLabel: "\(path) -> \(key)",
                                contextHint: localHint
                            )
                        )
                    }
                }
                walkObject(value, path: "\(path).\(key)", contextHint: localHint, results: &results)
            }
        } else if let array = obj as? [Any] {
            // Handle NSKeyedArchiver `$objects` arrays where strings like `"encryptKey"` or JSON sit sequentially
            for (idx, item) in array.enumerated() {
                if let str = item as? String {
                    if isValidAuthKey(str) {
                        let prevHint = (idx > 0 ? (array[idx - 1] as? String) : nil) ?? ""
                        results.append(
                            ExtractedKeyCandidate(
                                authKeyHex: normalizeHexKey(str),
                                sourceLabel: "\(path)[\(idx)]",
                                contextHint: [prevHint, contextHint].filter { !$0.isEmpty }.joined(separator: " • ")
                            )
                        )
                    } else if str.trimmingCharacters(in: .whitespaces).hasPrefix("{"),
                              let jsonData = str.data(using: .utf8),
                              let nestedJSON = try? JSONSerialization.jsonObject(with: jsonData) {
                        walkObject(nestedJSON, path: "\(path)[\(idx)](json)", contextHint: contextHint, results: &results)
                    }
                }
                walkObject(item, path: "\(path)[\(idx)]", contextHint: contextHint, results: &results)
            }
        } else if let data = obj as? Data, data.count >= 16 {
            if let nestedPlist = try? PropertyListSerialization.propertyList(from: data, options: [], format: nil) {
                walkObject(nestedPlist, path: "\(path)(bplist)", contextHint: contextHint, results: &results)
            } else if let nestedJSON = try? JSONSerialization.jsonObject(with: data, options: []) {
                walkObject(nestedJSON, path: "\(path)(json)", contextHint: contextHint, results: &results)
            }
        }
    }
}
