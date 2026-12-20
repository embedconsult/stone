import Foundation

/// Read-only SQL against a repo's `.fossil` file through
/// `stone_fossil_query` -- Fossil's own bundled SQLite, never a second SQLite
/// library in the process (ticket f0c612c027; see MaintainerRequestScanner's
/// doc for why that matters).
/// The NUL-terminated reply uses raw 1F between cells and raw 1E after
/// every row (hex). NULL is empty. App BLOBs are padded standard base64.
/// UTF-8 text escapes 1D -> 1D 64, 1E -> 1D 65, 1F -> 1D 66, 00 -> 1D 30.
/// Other bytes pass through. Unknown or incomplete escapes are faults.
enum FossilQuery {
    /// Empty on any failure, including a missing file or table.
    static func rows(_ fossilPath: String, _ sql: String) -> [[String]] {
        ownRows(fossilPath, sql) ?? []
    }

    /// As `rows`, but nil when the read failed, for a caller that must not
    /// take a failure for "nothing here". Stone's own read: unlike `read`,
    /// it sees private and shunned artifacts, as the conversation scan does.
    static func ownRows(_ fossilPath: String, _ sql: String) -> [[String]]? {
        var outPtr: UnsafeMutablePointer<CChar>?
        let rc = fossilPath.withCString { pathC in
            sql.withCString { sqlC in
                stone_fossil_query(pathC, sqlC, &outPtr)
            }
        }
        defer { if let outPtr { free(outPtr) } }
        guard rc == 0, let outPtr else { return nil }
        guard let rows = decode(String(cString: outPtr)) else {
            // Callers read nil as "nothing here", so say it was a fault (§5).
            let file = URL(fileURLWithPath: fossilPath).lastPathComponent
            HangLog.appFault("query reply malformed \(file)",
                             "Stone couldn't decode a query reply from \(file); the bridge's encoding broke.")
            return nil
        }
        return rows
    }

    /// Each separator commits even an empty cell, so a row of one empty
    /// cell survives wherever it falls. Nil for an unknown or cut escape,
    /// or for bytes after the last row terminator.
    private static func decode(_ text: String) -> [[String]]? {
        var rows: [[String]] = []
        var row: [String] = []
        var cell: [UInt8] = []
        var bytes = text.utf8.makeIterator()
        while let byte = bytes.next() {
            switch byte {
            case 0x1D:
                guard let code = bytes.next() else { return nil }
                switch code {
                case 0x64: cell.append(0x1D)
                case 0x65: cell.append(0x1E)
                case 0x66: cell.append(0x1F)
                case 0x30: cell.append(0)
                default: return nil
                }
            case 0x1E, 0x1F:
                row.append(String(decoding: cell, as: UTF8.self))
                cell.removeAll(keepingCapacity: true)
                if byte == 0x1E {
                    rows.append(row)
                    row = []
                }
            default: cell.append(byte)
            }
        }
        // The bridge ends every row with 1E, so bytes after the last one
        // mean the reply was cut or garbled: a fault, not a row.
        guard row.isEmpty && cell.isEmpty else { return nil }
        return rows
    }

    /// As `rows`, but a failure is an error, not "nothing here": `.failure`
    /// holds the bridge's "Error: ..." line (SQLite's message). For an app's
    /// query import, which answers it as {"error": ...} (swk-ai
    /// tools/wasm/stone-query-error.md at f1e7a7aa84). `args` are bound by
    /// SQLite to the query's parameters, one each.
    static func read(_ fossilPath: String, _ sql: String, args: [String] = []) -> Result<[[String]], QueryError> {
        var outPtr: UnsafeMutablePointer<CChar>?
        var whyPtr: UnsafeMutablePointer<CChar>?
        let held = args.map { strdup($0) }
        defer { held.forEach { free($0) } }
        let pointers: [UnsafePointer<CChar>?] = held.map { $0.map { UnsafePointer($0) } }
        let rc = fossilPath.withCString { pathC in
            sql.withCString { sqlC in
                pointers.withUnsafeBufferPointer { argv in
                    stone_fossil_query_why(pathC, sqlC, argv.baseAddress, Int32(args.count), &outPtr, &whyPtr)
                }
            }
        }
        defer {
            if let outPtr { free(outPtr) }
            if let whyPtr { free(whyPtr) }
        }
        guard rc == 0, let outPtr else {
            return .failure(QueryError(message: whyPtr.map { String(cString: $0) } ?? "Error: the query failed"))
        }
        guard let rows = decode(String(cString: outPtr)) else {
            return .failure(QueryError(message: "Error: the query's reply was malformed"))
        }
        return .success(rows)
    }

    struct QueryError: Error { let message: String }

    /// One console card's answer, as JSON text, from `stone_fossil_card`
    /// over `repos`; nil when the definition isn't a card or a repository
    /// can't be read. The meaning is all in the bridge, which Linux checks
    /// against OCX's shared examples (scripts/linux-cards-driver.c).
    static func card(_ repos: [String], project: String, name: String, definition: String,
                     viewer: String, now: String) -> String? {
        guard !repos.isEmpty else { return nil }
        let cStrings: [UnsafeMutablePointer<CChar>?] = repos.map { strdup($0) }
        defer { cStrings.forEach { free($0) } }
        var outPtr: UnsafeMutablePointer<CChar>?
        let rc = cStrings.withUnsafeBufferPointer { buf -> Int32 in
            let base = UnsafeRawPointer(buf.baseAddress!).assumingMemoryBound(to: UnsafePointer<CChar>?.self)
            return stone_fossil_card(base, Int32(repos.count), project, name, definition, viewer, now, &outPtr)
        }
        defer { if let outPtr { free(outPtr) } }
        guard rc == 0, let outPtr else { return nil }
        return String(cString: outPtr)
    }

    /// Column names of `table`, empty when the table doesn't exist.
    static func columns(_ fossilPath: String, table: String) -> Set<String> {
        Set(rows(fossilPath, "PRAGMA table_info(\(table))").compactMap { $0.count > 1 ? $0[1] : nil })
    }

    /// `value` as a single-quoted SQL literal. The bridge offers no bound
    /// parameters, so anything interpolated goes through here.
    static func quote(_ value: String) -> String {
        "'" + value.replacingOccurrences(of: "'", with: "''") + "'"
    }
}
