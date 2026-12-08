import Compression
import Foundation

/// What the internet has, compared with the data installed in the app.
struct UpdateCheck: Sendable, Equatable {
    let rulesURL: URL
    let rulesFile: String
    let oracleURL: URL
    let oracleUpdated: String
    let oracleSize: Int
    let rulingsURL: URL
    let rulingsUpdated: String
    let rulingsSize: Int

    let installedRulesFile: String
    let installedCardsUpdated: String

    var rulesChanged: Bool { rulesFile != installedRulesFile }
    var cardsChanged: Bool { oracleUpdated > installedCardsUpdated }
    var hasUpdate: Bool { rulesChanged || cardsChanged }
    var downloadSize: Int { oracleSize + rulingsSize + 1_000_000 }
}

enum UpdateError: LocalizedError {
    case badResponse(String)
    case noRulesLink
    case decompression
    case validation(String)

    var errorDescription: String? {
        switch self {
        case .badResponse(let what): "Could not download \(what). Check your internet connection and try again."
        case .noRulesLink: "Could not find the Comprehensive Rules download on the Wizards of the Coast website."
        case .decompression: "The downloaded card data was damaged. Try again."
        case .validation(let why): "The downloaded data looks incomplete (\(why)). Your current data was kept."
        }
    }
}

/// Downloads the latest Comprehensive Rules and Scryfall card data and builds a new database
/// on the device. Mirrors Tools/build_rules_db.py: keep the two in step.
///
/// This is the only part of Lifey that uses the network, and only when the user asks.
actor DataUpdater {
    static let rulesPage = URL(string: "https://magic.wizards.com/en/rules")!
    static let scryfallBulk = URL(string: "https://api.scryfall.com/bulk-data")!

    private let session: URLSession = {
        let config = URLSessionConfiguration.ephemeral
        config.httpAdditionalHeaders = ["User-Agent": "Lifey/1.2", "Accept": "*/*"]
        config.timeoutIntervalForRequest = 60
        config.timeoutIntervalForResource = 15 * 60
        return URLSession(configuration: config)
    }()

    // MARK: Check

    func check() async throws -> UpdateCheck {
        async let rules = latestRulesURL()
        async let bulk = scryfallBulk()
        let installed = (try? await ReferenceStore.shared.meta()) ?? [:]
        let (rulesURL, bulkItems) = try await (rules, bulk)

        guard let oracle = bulkItems["oracle_cards"], let rulings = bulkItems["rulings"] else {
            throw UpdateError.badResponse("the card list from Scryfall")
        }
        return UpdateCheck(
            rulesURL: rulesURL,
            rulesFile: rulesURL.lastPathComponent.removingPercentEncoding ?? rulesURL.lastPathComponent,
            oracleURL: oracle.url, oracleUpdated: String(oracle.updated.prefix(10)), oracleSize: oracle.size,
            rulingsURL: rulings.url, rulingsUpdated: String(rulings.updated.prefix(10)), rulingsSize: rulings.size,
            installedRulesFile: installed["rules_source"] ?? "",
            installedCardsUpdated: installed["cards_updated"] ?? "")
    }

    private func fetch(_ url: URL, accept: String? = nil, what: String) async throws -> Data {
        var request = URLRequest(url: url)
        if let accept { request.setValue(accept, forHTTPHeaderField: "Accept") }
        let (data, response) = try await session.data(for: request)
        guard (response as? HTTPURLResponse)?.statusCode == 200 else { throw UpdateError.badResponse(what) }
        return data
    }

    private func latestRulesURL() async throws -> URL {
        let html = String(decoding: try await fetch(Self.rulesPage, what: "the rules page"), as: UTF8.self)
        let links = html.matches(of: /https:\/\/media\.wizards\.com[^"']*?\.txt/).map { String($0.output) }
        // File names carry the date (YYYYMMDD), so the newest sorts last.
        guard let newest = Set(links).sorted().last,
              let url = URL(string: newest.replacingOccurrences(of: " ", with: "%20")) else {
            throw UpdateError.noRulesLink
        }
        return url
    }

    private struct BulkItem { let url: URL; let updated: String; let size: Int }

    private func scryfallBulk() async throws -> [String: BulkItem] {
        let data = try await fetch(Self.scryfallBulk, accept: "application/json", what: "the card list from Scryfall")
        guard let json = try JSONSerialization.jsonObject(with: data) as? [String: Any],
              let items = json["data"] as? [[String: Any]] else {
            throw UpdateError.badResponse("the card list from Scryfall")
        }
        var out: [String: BulkItem] = [:]
        for item in items {
            guard let type = item["type"] as? String,
                  let link = (item["jsonl_download_uri"] ?? item["download_uri"]) as? String,
                  let url = URL(string: link) else { continue }
            out[type] = BulkItem(
                url: url, updated: item["updated_at"] as? String ?? "",
                size: (item["compressed_size"] ?? item["size"]) as? Int ?? 0)
        }
        return out
    }

    // MARK: Update

    enum Stage: Sendable, Equatable {
        case downloading(String)
        case building(String)
        case installing
    }

    /// Downloads, builds and installs new data. The current data stays in use until the
    /// new database is complete and checked.
    func update(_ check: UpdateCheck, progress: @Sendable (Stage) async -> Void) async throws {
        let work = FileManager.default.temporaryDirectory.appending(path: "lifey-rules-update-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: work, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: work) }

        await progress(.downloading("Comprehensive Rules"))
        let rulesFile = try await download(check.rulesURL, to: work, what: "the Comprehensive Rules")
        await progress(.downloading("card text (\(Self.megabytes(check.oracleSize)))"))
        let oracleFile = try await download(check.oracleURL, to: work, what: "card data")
        await progress(.downloading("rulings (\(Self.megabytes(check.rulingsSize)))"))
        let rulingsFile = try await download(check.rulingsURL, to: work, what: "rulings")
        try Task.checkCancellation()

        let dbURL = work.appending(path: "rules.sqlite")
        let builder = try DatabaseBuilder(url: dbURL)

        await progress(.building("rules"))
        let rulesText = try String(contentsOf: rulesFile, encoding: .utf8)
        let parsed = try RulesParser.parse(rulesText)
        try builder.insertRules(parsed)
        try Task.checkCancellation()

        await progress(.building("cards"))
        try GzipLines.read(oracleFile) { line in try builder.insertCard(json: line) }
        try Task.checkCancellation()

        await progress(.building("rulings"))
        try GzipLines.read(rulingsFile) { line in try builder.insertRuling(json: line) }

        await progress(.building("search index"))
        let counts = try builder.finish(meta: [
            "rules_effective": parsed.effective,
            "rules_source": check.rulesFile,
            "cards_updated": check.oracleUpdated,
            "rulings_updated": check.rulingsUpdated,
        ])
        guard counts.rules > 1_000 else { throw UpdateError.validation("only \(counts.rules) rules") }
        guard counts.cards > 20_000 else { throw UpdateError.validation("only \(counts.cards) cards") }
        guard counts.rulings > 10_000 else { throw UpdateError.validation("only \(counts.rulings) rulings") }
        try Task.checkCancellation()

        await progress(.installing)
        await ReferenceStore.shared.reload()
        if DataLocation.hasDownloaded {
            _ = try FileManager.default.replaceItemAt(DataLocation.downloaded, withItemAt: dbURL)
        } else {
            try FileManager.default.moveItem(at: dbURL, to: DataLocation.downloaded)
        }
        // Not worth backing up to iCloud: it can always be downloaded again.
        var target = DataLocation.downloaded
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        try? target.setResourceValues(values)
        await ReferenceStore.shared.reload()
    }

    /// Deletes downloaded data so the app goes back to the data it shipped with.
    func revertToBundled() async throws {
        await ReferenceStore.shared.reload()
        if DataLocation.hasDownloaded { try FileManager.default.removeItem(at: DataLocation.downloaded) }
        await ReferenceStore.shared.reload()
    }

    private func download(_ url: URL, to dir: URL, what: String) async throws -> URL {
        let (temp, response) = try await session.download(from: url)
        guard (response as? HTTPURLResponse)?.statusCode == 200 else { throw UpdateError.badResponse(what) }
        let dest = dir.appending(path: url.lastPathComponent.removingPercentEncoding ?? url.lastPathComponent)
        try FileManager.default.moveItem(at: temp, to: dest)
        return dest
    }

    static func megabytes(_ bytes: Int) -> String {
        ByteCountFormatter.string(fromByteCount: Int64(bytes), countStyle: .file)
    }
}

// MARK: - Comprehensive Rules parsing

struct ParsedRules {
    struct Entry { var number: String; var parent: String; var title: String; var body: String; var examples: [String] }
    var effective = ""
    var rules: [Entry] = []
    var glossary: [(term: String, definition: String)] = []
}

enum RulesParser {
    static func parse(_ text: String) throws -> ParsedRules {
        let lines = text.split(omittingEmptySubsequences: false, whereSeparator: \.isNewline)
            .map { $0.trimmingCharacters(in: .whitespaces.union(CharacterSet(charactersIn: "\u{FEFF}"))) }
        var out = ParsedRules()

        for line in lines.prefix(20) {
            if let m = line.firstMatch(of: /effective as of (.+?)\./) {
                out.effective = String(m.output.1)
                break
            }
        }

        // The table of contents repeats section titles; the body starts at the second
        // "1. Game Concepts", the glossary at the second "Glossary", credits at the second "Credits".
        func nthIndex(_ value: String, _ n: Int) throws -> Int {
            var count = 0
            for (i, l) in lines.enumerated() where l == value {
                count += 1
                if count == n { return i }
            }
            throw UpdateError.validation("rules file has no \"\(value)\" section")
        }
        let bodyStart = try nthIndex("1. Game Concepts", 2)
        let glossaryStart = try nthIndex("Glossary", 2)
        let creditsStart = try nthIndex("Credits", 2)

        for l in lines[bodyStart..<glossaryStart] where !l.isEmpty {
            if l.count < 80, let m = l.wholeMatch(of: /(\d)\.\s+(.+)/) {
                out.rules.append(.init(number: String(m.output.1), parent: "", title: String(m.output.2), body: "", examples: []))
            } else if let m = l.wholeMatch(of: /(\d{3})\.\s+(.+)/) {
                let n = String(m.output.1)
                out.rules.append(.init(number: n, parent: String(n.prefix(1)), title: String(m.output.2), body: "", examples: []))
            } else if let m = l.wholeMatch(of: /(\d{3}\.\d+)\.\s+(.+)/) {
                let n = String(m.output.1)
                var text = String(m.output.2)
                var title = ""
                // Keyword/action rules such as "702.19. Trample" are headings only.
                if text.count < 60 && !text.hasSuffix(".") { (title, text) = (text, "") }
                out.rules.append(.init(number: n, parent: String(n.prefix(3)), title: title, body: text, examples: []))
            } else if let m = l.wholeMatch(of: /(\d{3}\.\d+[a-z])\s+(.+)/) {
                let n = String(m.output.1)
                out.rules.append(.init(number: n, parent: String(n.dropLast()), title: "", body: String(m.output.2), examples: []))
            } else if l.hasPrefix("Example:"), !out.rules.isEmpty {
                out.rules[out.rules.count - 1].examples.append(l.dropFirst("Example:".count).trimmingCharacters(in: .whitespaces))
            } else if !out.rules.isEmpty {
                let i = out.rules.count - 1
                if out.rules[i].examples.isEmpty {
                    out.rules[i].body = (out.rules[i].body + "\n" + l).trimmingCharacters(in: .whitespacesAndNewlines)
                } else {
                    out.rules[i].examples[out.rules[i].examples.count - 1] += "\n" + l
                }
            }
        }

        var block: [String] = []
        for l in lines[(glossaryStart + 1)..<creditsStart] + [""] {
            if !l.isEmpty {
                block.append(l)
            } else if !block.isEmpty {
                out.glossary.append((block[0], block.dropFirst().joined(separator: "\n")))
                block = []
            }
        }
        return out
    }
}

// MARK: - Gzip reading

/// Streams a .gz file through the system decompressor and calls `line` for every line,
/// so the 200 MB card file never has to sit in memory at once.
enum GzipLines {
    static func read(_ url: URL, line: (Data) throws -> Void) throws {
        try withoutActuallyEscaping(line) { line in try read(url, escapingLine: line) }
    }

    private static func read(_ url: URL, escapingLine line: @escaping (Data) throws -> Void) throws {
        let gz = try Data(contentsOf: url, options: .mappedIfSafe)
        let deflate = try deflatePayload(gz)

        var pending = Data()
        var lineError: Error?
        let filter = try OutputFilter(.decompress, using: .zlib) { chunk in
            guard let chunk, lineError == nil else { return }
            pending.append(chunk)
            var start = pending.startIndex
            while let nl = pending[start...].firstIndex(of: 0x0A) {
                if nl > start {
                    do { try line(pending[start..<nl]) } catch { lineError = error; return }
                }
                start = pending.index(after: nl)
            }
            pending.removeSubrange(pending.startIndex..<start)
        }
        var offset = deflate.startIndex
        let step = 1 << 20
        while offset < deflate.endIndex {
            let end = min(offset + step, deflate.endIndex)
            try filter.write(deflate[offset..<end])
            if let lineError { throw lineError }
            offset = end
        }
        try filter.finalize()
        if let lineError { throw lineError }
        if !pending.isEmpty { try line(pending) }
    }

    /// The raw DEFLATE stream inside a gzip member: skips the header (RFC 1952) and the 8-byte trailer.
    static func deflatePayload(_ gz: Data) throws -> Data {
        let b = [UInt8](gz.prefix(10))
        guard b.count == 10, b[0] == 0x1F, b[1] == 0x8B, b[2] == 8 else { throw UpdateError.decompression }
        let flags = b[3]
        var i = gz.startIndex + 10
        func byte(_ at: Int) throws -> UInt8 {
            guard at < gz.endIndex else { throw UpdateError.decompression }
            return gz[at]
        }
        if flags & 0x04 != 0 {  // FEXTRA
            let len = Int(try byte(i)) | Int(try byte(i + 1)) << 8
            i += 2 + len
        }
        if flags & 0x08 != 0 { while try byte(i) != 0 { i += 1 }; i += 1 }  // FNAME
        if flags & 0x10 != 0 { while try byte(i) != 0 { i += 1 }; i += 1 }  // FCOMMENT
        if flags & 0x02 != 0 { i += 2 }  // FHCRC
        guard i < gz.endIndex - 8 else { throw UpdateError.decompression }
        return gz[i..<(gz.endIndex - 8)]
    }
}

// MARK: - Database building

/// Writes a database with the same schema and content rules as Tools/build_rules_db.py.
final class DatabaseBuilder {
    static let skipLayouts: Set<String> = ["art_series", "token", "double_faced_token", "emblem", "vanguard_token"]

    static let schema = """
        PRAGMA journal_mode = OFF;
        PRAGMA synchronous = OFF;
        CREATE TABLE meta (key TEXT PRIMARY KEY, value TEXT NOT NULL);
        CREATE TABLE rules (id INTEGER PRIMARY KEY, number TEXT NOT NULL UNIQUE, parent TEXT NOT NULL,
            title TEXT NOT NULL, body TEXT NOT NULL, examples TEXT NOT NULL);
        CREATE INDEX rules_parent ON rules(parent, id);
        CREATE VIRTUAL TABLE rules_fts USING fts5(number UNINDEXED, title, body, examples,
            content='rules', content_rowid='id', tokenize='porter unicode61 remove_diacritics 2');
        CREATE TABLE glossary (id INTEGER PRIMARY KEY, term TEXT NOT NULL, definition TEXT NOT NULL);
        CREATE VIRTUAL TABLE glossary_fts USING fts5(term, definition,
            content='glossary', content_rowid='id', tokenize='porter unicode61 remove_diacritics 2');
        CREATE TABLE cards (id INTEGER PRIMARY KEY, oracle_id TEXT NOT NULL UNIQUE, name TEXT NOT NULL,
            mana_cost TEXT NOT NULL, type_line TEXT NOT NULL, full_text TEXT NOT NULL, keywords TEXT NOT NULL,
            legalities TEXT NOT NULL, released_at TEXT NOT NULL, is_funny INTEGER NOT NULL, is_digital INTEGER NOT NULL);
        CREATE VIRTUAL TABLE cards_fts USING fts5(name, full_text,
            content='cards', content_rowid='id', tokenize='porter unicode61 remove_diacritics 2');
        CREATE TABLE card_names (name TEXT NOT NULL, card_id INTEGER NOT NULL REFERENCES cards(id));
        CREATE INDEX card_names_name ON card_names(name);
        CREATE TABLE rulings (id INTEGER PRIMARY KEY, oracle_id TEXT NOT NULL, published_at TEXT NOT NULL,
            source TEXT NOT NULL, comment TEXT NOT NULL);
        CREATE INDEX rulings_oracle ON rulings(oracle_id, published_at);
        """

    private let db: SQLiteDatabase
    private let insertRule, insertGlossary, insertCardRow, insertName, insertRulingRow: SQLiteDatabase.Statement
    private var oracleIDs = Set<String>()
    private(set) var counts = (rules: 0, cards: 0, rulings: 0)

    init(url: URL) throws {
        try? FileManager.default.removeItem(at: url)
        db = try SQLiteDatabase(writableAt: url)
        try db.execute(Self.schema)
        try db.execute("BEGIN")
        insertRule = try db.prepare("INSERT INTO rules(number, parent, title, body, examples) VALUES (?,?,?,?,?)")
        insertGlossary = try db.prepare("INSERT INTO glossary(term, definition) VALUES (?,?)")
        insertCardRow = try db.prepare("""
            INSERT INTO cards(oracle_id, name, mana_cost, type_line, full_text, keywords, legalities,
            released_at, is_funny, is_digital) VALUES (?,?,?,?,?,?,?,?,?,?)
            """)
        insertName = try db.prepare("INSERT INTO card_names(name, card_id) VALUES (?,?)")
        insertRulingRow = try db.prepare("INSERT INTO rulings(oracle_id, published_at, source, comment) VALUES (?,?,?,?)")
    }

    func insertRules(_ parsed: ParsedRules) throws {
        var seen = Set<String>()
        for r in parsed.rules where seen.insert(r.number).inserted {
            try insertRule.run([.text(r.number), .text(r.parent), .text(r.title), .text(r.body),
                                .text(r.examples.joined(separator: "\n\n"))])
            counts.rules += 1
        }
        for g in parsed.glossary {
            try insertGlossary.run([.text(g.term), .text(g.definition)])
        }
    }

    func insertCard(json line: Data) throws {
        guard let card = try JSONSerialization.jsonObject(with: line) as? [String: Any] else { return }
        let faces = card["card_faces"] as? [[String: Any]] ?? []
        guard let oid = (card["oracle_id"] as? String) ?? (faces.first?["oracle_id"] as? String),
              !oracleIDs.contains(oid),
              let name = card["name"] as? String else { return }
        let layout = card["layout"] as? String ?? ""
        if Self.skipLayouts.contains(layout) { return }
        let setType = card["set_type"] as? String ?? ""
        if (setType == "token" || setType == "memorabilia") && layout != "normal" { return }
        oracleIDs.insert(oid)

        let manaCost = (card["mana_cost"] as? String).flatMap { $0.isEmpty ? nil : $0 }
            ?? faces.map { $0["mana_cost"] as? String ?? "" }.joined(separator: " // ")
        let fullText = faces.isEmpty ? Self.faceText(card) : faces.map(Self.faceText).joined(separator: "\n//\n")
        let legal = (card["legalities"] as? [String: String] ?? [:]).filter { $0.value != "not_legal" }
        let legalJSON = String(decoding: try JSONSerialization.data(withJSONObject: legal, options: .sortedKeys), as: UTF8.self)

        let id = try insertCardRow.run([
            .text(oid), .text(name), .text(manaCost), .text(card["type_line"] as? String ?? ""), .text(fullText),
            .text((card["keywords"] as? [String] ?? []).joined(separator: ", ")), .text(legalJSON),
            .text(card["released_at"] as? String ?? ""),
            .int(setType == "funny" ? 1 : 0), .int((card["digital"] as? Bool ?? false) ? 1 : 0),
        ])
        var names: Set<String> = [name.lowercased()]
        for f in faces { if let n = f["name"] as? String, !n.isEmpty { names.insert(n.lowercased()) } }
        for n in names { try insertName.run([.text(n), .int(id)]) }
        counts.cards += 1
    }

    func insertRuling(json line: Data) throws {
        guard let r = try JSONSerialization.jsonObject(with: line) as? [String: Any],
              let oid = r["oracle_id"] as? String, oracleIDs.contains(oid),
              let comment = r["comment"] as? String, !comment.isEmpty else { return }
        try insertRulingRow.run([.text(oid), .text(r["published_at"] as? String ?? ""),
                                 .text(r["source"] as? String ?? ""), .text(comment)])
        counts.rulings += 1
    }

    func finish(meta: [String: String]) throws -> (rules: Int, cards: Int, rulings: Int) {
        let insertMeta = try db.prepare("INSERT INTO meta(key, value) VALUES (?,?)")
        for (k, v) in meta.sorted(by: { $0.key < $1.key }) { try insertMeta.run([.text(k), .text(v)]) }
        for t in ["rules_fts", "glossary_fts", "cards_fts"] {
            try db.execute("INSERT INTO \(t)(\(t)) VALUES('rebuild'); INSERT INTO \(t)(\(t)) VALUES('optimize');")
        }
        try db.execute("COMMIT")
        try db.execute("VACUUM")
        return counts
    }

    static func faceText(_ face: [String: Any]) -> String {
        func str(_ k: String) -> String? {
            if let s = face[k] as? String { return s }
            if let n = face[k] as? NSNumber { return n.stringValue }
            return nil
        }
        var head = str("name") ?? ""
        if let cost = str("mana_cost"), !cost.isEmpty { head += "  " + cost }
        var parts = [head]
        if let t = str("type_line"), !t.isEmpty { parts.append(t) }
        if let t = str("oracle_text"), !t.isEmpty { parts.append(t) }
        var stats: [String] = []
        if let p = str("power") { stats.append("\(p)/\(str("toughness") ?? "")") }
        if let l = str("loyalty") { stats.append("Loyalty " + l) }
        if let d = str("defense") { stats.append("Defense " + d) }
        if !stats.isEmpty { parts.append(stats.joined(separator: ", ")) }
        return parts.joined(separator: "\n")
    }
}
