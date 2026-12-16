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
    case noAuthKeyFound

    var errorDescription: String? {
        switch self {
        case .fileAccessDenied:
            return "Không có quyền đọc file đã chọn từ Tệp/Filza."
        case .cannotOpenSQLite(let msg):
            return "Không mở được SQLite database: \(msg)"
        case .noAuthKeyFound:
            return "Không tìm thấy chuỗi encryptKey/authKey (32 ký tự hex) trong file này. Hãy kiểm tra đúng file manifest.sqlite trong MHWCahe/<user_id>/VirtualDevice_registerList/."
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

    /// Reads Mi Fitness iOS `manifest.sqlite` (or other sqlite/plist exports) and extracts 32-hex `encryptKey` / `authKey`.
    static func extractFromImportedFile(at securityScopedURL: URL) throws -> [ExtractedKeyCandidate] {
        let hasAccess = securityScopedURL.startAccessingSecurityScopedResource()
        defer {
            if hasAccess {
                securityScopedURL.stopAccessingSecurityScopedResource()
            }
        }

        // Copy to app temp dir so SQLite can open cleanly without sandbox file-coordination locks.
        let tempURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("imported_\(UUID().uuidString)_\(securityScopedURL.lastPathComponent)")
        defer {
            try? FileManager.default.removeItem(at: tempURL)
        }

        do {
            let fileData = try Data(contentsOf: securityScopedURL)
            try fileData.write(to: tempURL, options: .atomic)
        } catch {
            throw AuthKeyExtractionError.fileAccessDenied
        }

        var candidates: [ExtractedKeyCandidate] = []

        // 1. Try direct PropertyList / JSON / text scan first (in case user picked a .plist or .json)
        if let rawData = try? Data(contentsOf: tempURL) {
            candidates.append(contentsOf: scanDataBlob(rawData, sourceLabel: securityScopedURL.lastPathComponent))
        }

        // 2. Try SQLite inspection (handles `manifest.sqlite` with binary plist blobs in `registerList_*`)
        if let sqliteResults = try? scanSQLiteDatabase(at: tempURL) {
            candidates.append(contentsOf: sqliteResults)
        }

        // Deduplicate by authKeyHex while preserving order
        var seen = Set<String>()
        let unique = candidates.filter { item in
            let inserted = seen.insert(item.authKeyHex).inserted
            return inserted
        }

        guard !unique.isEmpty else {
            throw AuthKeyExtractionError.noAuthKeyFound
        }
        return unique
    }

    private static func scanSQLiteDatabase(at url: URL) throws -> [ExtractedKeyCandidate] {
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
            while sqlite3_step(stmt) == SQLITE_ROW {
                var rowHints: [String] = []
                var rowBlobs: [(String, Data)] = []

                for col in 0..<colCount {
                    let colName = sqlite3_column_name(stmt, col).map { String(cString: $0) } ?? "col\(col)"
                    let colType = sqlite3_column_type(stmt, col)
                    switch colType {
                    case SQLITE_TEXT:
                        if let cText = sqlite3_column_text(stmt, col) {
                            let text = String(cString: cText)
                            if colName.lowercased().contains("key") || colName.lowercased().contains("token"),
                               isValidAuthKey(text) {
                                found.append(
                                    ExtractedKeyCandidate(
                                        authKeyHex: normalizeHexKey(text),
                                        sourceLabel: "SQLite \(table).\(colName)",
                                        contextHint: rowHints.joined(separator: " • ")
                                    )
                                )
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
            }
        }
        return found
    }

    private static func scanDataBlob(
        _ data: Data,
        sourceLabel: String,
        fallbackHint: String = ""
    ) -> [ExtractedKeyCandidate] {
        var results: [ExtractedKeyCandidate] = []

        // Try Binary/XML PropertyList (Mi Fitness iOS stores `registerList_*` blobs as bplist)
        if let plist = try? PropertyListSerialization.propertyList(from: data, options: [], format: nil) {
            walkObject(plist, path: sourceLabel, contextHint: fallbackHint, results: &results)
        }

        // Try JSON
        if let json = try? JSONSerialization.jsonObject(with: data, options: []) {
            walkObject(json, path: sourceLabel, contextHint: fallbackHint, results: &results)
        }

        // Fallback regex scan for `encryptKey` / `authKey` near a 32-hex string
        if let ascii = String(data: data, encoding: .utf8) ?? String(data: data, encoding: .isoLatin1) {
            let pattern = #"(?:encryptKey|encrypt_key|authKey|auth_key)[^0-9a-fA-F]{0,20}([0-9a-fA-F]{32})"#
            if let regex = try? NSRegularExpression(pattern: pattern, options: .caseInsensitive) {
                let range = NSRange(ascii.startIndex..<ascii.endIndex, in: ascii)
                for match in regex.matches(in: ascii, options: [], range: range) {
                    if match.numberOfRanges >= 2, let r = Range(match.range(at: 1), in: ascii) {
                        results.append(
                            ExtractedKeyCandidate(
                                authKeyHex: String(ascii[r]).lowercased(),
                                sourceLabel: sourceLabel,
                                contextHint: fallbackHint.isEmpty ? "Khớp regex encryptKey" : fallbackHint
                            )
                        )
                    }
                }
            }
        }

        return results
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

            for (key, value) in dict {
                let lowerKey = key.lowercased()
                if lowerKey.contains("encryptkey") || lowerKey.contains("encrypt_key") || lowerKey.contains("authkey") || lowerKey.contains("auth_key") {
                    if let str = value as? String, isValidAuthKey(str) {
                        results.append(
                            ExtractedKeyCandidate(
                                authKeyHex: normalizeHexKey(str),
                                sourceLabel: "\(path) -> \(key)",
                                contextHint: localHint
                            )
                        )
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
            for (idx, item) in array.enumerated() {
                walkObject(item, path: "\(path)[\(idx)]", contextHint: contextHint, results: &results)
            }
        } else if let data = obj as? Data, data.count >= 16 {
            // Nested binary plist / JSON inside plist Data blob
            if let nestedPlist = try? PropertyListSerialization.propertyList(from: data, options: [], format: nil) {
                walkObject(nestedPlist, path: "\(path)(bplist)", contextHint: contextHint, results: &results)
            }
        }
    }
}
