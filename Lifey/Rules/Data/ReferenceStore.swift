import Foundation

/// Where the rules database lives. The app ships one in its bundle; "Check for updates"
/// in the menu writes a newer one to Application Support, which then takes over.
enum DataLocation {
    static var bundled: URL? { Bundle.main.url(forResource: "rules", withExtension: "sqlite") }

    static var downloaded: URL {
        let dir = URL.applicationSupportDirectory.appending(path: "Rules", directoryHint: .isDirectory)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir.appending(path: "rules.sqlite")
    }

    static var hasDownloaded: Bool { FileManager.default.fileExists(atPath: downloaded.path) }
}

/// Read-only access to the rules, glossary, cards and rulings database.
actor ReferenceStore {
    static let shared = ReferenceStore()

    private var db: SQLiteDatabase?
    private var usingDownloaded = false
    private var nameIndex: CardNameIndex?
    private var glossaryIndex: [GlossaryEntry]?

    private static func meta(of db: SQLiteDatabase) -> [String: String] {
        let rows = (try? db.query("SELECT key, value FROM meta") { ($0.string(0), $0.string(1)) }) ?? []
        return Dictionary(rows, uniquingKeysWith: { a, _ in a })
    }

    /// Opens the downloaded database when it exists and is at least as new as the bundled one.
    /// (An app update can ship newer bundled data than an old download.)
    private func database() throws -> SQLiteDatabase {
        if let db { return db }
        let bundled = try DataLocation.bundled.map { try SQLiteDatabase(readOnlyAt: $0) }
        if DataLocation.hasDownloaded, let downloaded = try? SQLiteDatabase(readOnlyAt: DataLocation.downloaded) {
            let newer = bundled.map { (Self.meta(of: downloaded)["cards_updated"] ?? "") >= (Self.meta(of: $0)["cards_updated"] ?? "") } ?? true
            if newer {
                db = downloaded
                usingDownloaded = true
                return downloaded
            }
        }
        guard let bundled else {
            throw SQLiteError.open("No rules data is installed. Open the menu, then Rules data, and check for updates.")
        }
        db = bundled
        usingDownloaded = false
        return bundled
    }

    /// Drops the open database and caches so the next query picks up newly installed data.
    func reload() {
        db = nil
        nameIndex = nil
        glossaryIndex = nil
    }

    // MARK: Info

    func meta() throws -> [String: String] { Self.meta(of: try database()) }

    func info() throws -> DatabaseInfo {
        let db = try database()
        let meta = Self.meta(of: db)
        func count(_ table: String) throws -> Int {
            try db.query("SELECT count(*) FROM \(table)") { Int($0.int(0)) }.first ?? 0
        }
        return DatabaseInfo(
            rulesEffective: meta["rules_effective"] ?? "",
            rulesSource: meta["rules_source"] ?? "",
            cardsUpdated: meta["cards_updated"] ?? "",
            rulingsUpdated: meta["rulings_updated"] ?? "",
            ruleCount: try count("rules"),
            cardCount: try count("cards"),
            rulingCount: try count("rulings"),
            isDownloaded: usingDownloaded
        )
    }

    // MARK: Rules

    private static let ruleColumns = "number, parent, title, body, examples"
    private static func rule(_ r: SQLRow) -> Rule {
        Rule(number: r.string(0), parent: r.string(1), title: r.string(2), body: r.string(3), examples: r.string(4))
    }

    func rule(_ number: String) throws -> Rule? {
        try database().query("SELECT \(Self.ruleColumns) FROM rules WHERE number = ?", [.text(number)], map: Self.rule).first
    }

    func children(of parent: String) throws -> [Rule] {
        try database().query("SELECT \(Self.ruleColumns) FROM rules WHERE parent = ? ORDER BY id", [.text(parent)], map: Self.rule)
    }

    func sections() throws -> [Rule] { try children(of: "") }

    /// Rule plus all its descendants, in document order.
    func ruleTree(_ number: String) throws -> [Rule] {
        // Rule numbers are prefix-ordered in the document, so a range scan on id is enough.
        let rows = try database().query(
            """
            SELECT \(Self.ruleColumns) FROM rules
            WHERE id >= (SELECT id FROM rules WHERE number = ?1)
              AND (number = ?1 OR number GLOB ?1 || '[a-z]' OR number GLOB ?1 || '.*' OR parent = ?1)
            ORDER BY id
            """,
            [.text(number)], map: Self.rule)
        return rows
    }

    /// Full-text search over rule text. `query` is an FTS5 expression.
    func searchRules(fts query: String, limit: Int) throws -> [Rule] {
        guard !query.isEmpty else { return [] }
        return try database().query(
            """
            SELECT r.number, r.parent, r.title, r.body, r.examples
            FROM rules_fts f JOIN rules r ON r.id = f.rowid
            WHERE rules_fts MATCH ?
            ORDER BY bm25(rules_fts, 0, 6, 1, 0.3)
            LIMIT ?
            """,
            [.text(query), .int(Int64(limit))], map: Self.rule)
    }

    // MARK: Glossary

    func glossary() throws -> [GlossaryEntry] {
        if let glossaryIndex { return glossaryIndex }
        let all = try database().query("SELECT id, term, definition FROM glossary ORDER BY term COLLATE NOCASE") {
            GlossaryEntry(id: $0.int(0), term: $0.string(1), definition: $0.string(2))
        }
        glossaryIndex = all
        return all
    }

    func searchGlossary(fts query: String, limit: Int) throws -> [GlossaryEntry] {
        guard !query.isEmpty else { return [] }
        return try database().query(
            """
            SELECT g.id, g.term, g.definition FROM glossary_fts f JOIN glossary g ON g.id = f.rowid
            WHERE glossary_fts MATCH ? ORDER BY bm25(glossary_fts, 8, 1) LIMIT ?
            """,
            [.text(query), .int(Int64(limit))]
        ) { GlossaryEntry(id: $0.int(0), term: $0.string(1), definition: $0.string(2)) }
    }

    // MARK: Cards

    private static let cardColumns = "id, oracle_id, name, mana_cost, type_line, full_text, keywords, legalities, released_at, is_funny, is_digital"
    private static func card(_ r: SQLRow) -> Card {
        let legal = (try? JSONDecoder().decode([String: String].self, from: Data(r.string(7).utf8))) ?? [:]
        return Card(
            id: r.int(0), oracleID: r.string(1), name: r.string(2), manaCost: r.string(3), typeLine: r.string(4),
            fullText: r.string(5),
            keywords: r.string(6).split(separator: ", ").map(String.init),
            legalities: legal, releasedAt: r.string(8), isFunny: r.int(9) != 0, isDigital: r.int(10) != 0)
    }

    func card(id: Int64) throws -> Card? {
        try database().query("SELECT \(Self.cardColumns) FROM cards WHERE id = ?", [.int(id)], map: Self.card).first
    }

    func cards(ids: [Int64]) throws -> [Card] {
        try ids.compactMap { try card(id: $0) }
    }

    /// Cards whose name or face name is exactly `name` (case-insensitive).
    func cards(named name: String) throws -> [Card] {
        try database().query(
            """
            SELECT \(Self.cardColumns.split(separator: ", ").map { "c.\($0)" }.joined(separator: ", "))
            FROM card_names n JOIN cards c ON c.id = n.card_id
            WHERE n.name = ? ORDER BY c.is_funny, c.is_digital, length(c.name)
            """,
            [.text(name.lowercased())], map: Self.card)
    }

    /// Cards whose name starts with `word` as a whole word: "kratos" finds "Kratos, God of War".
    func cards(namePrefix word: String, limit: Int) throws -> [Card] {
        let w = word.lowercased().replacingOccurrences(of: "%", with: "").replacingOccurrences(of: "_", with: "")
        guard w.count >= 3 else { return [] }
        return try database().query(
            """
            SELECT DISTINCT \(Self.cardColumns.split(separator: ", ").map { "c.\($0)" }.joined(separator: ", "))
            FROM card_names n JOIN cards c ON c.id = n.card_id
            WHERE n.name LIKE ?1 OR n.name LIKE ?2 OR n.name = ?3
            ORDER BY c.is_funny, c.is_digital, length(c.name) LIMIT ?4
            """,
            [.text(w + ",%"), .text(w + " %"), .text(w), .int(Int64(limit))], map: Self.card)
    }

    /// Name search for the card browser: prefix matches first, then anywhere in the name.
    func searchCardNames(_ text: String, limit: Int) throws -> [Card] {
        let t = text.trimmingCharacters(in: .whitespaces).lowercased()
        guard !t.isEmpty else { return [] }
        let escaped = t.replacingOccurrences(of: "\\", with: "\\\\")
            .replacingOccurrences(of: "%", with: "\\%").replacingOccurrences(of: "_", with: "\\_")
        return try database().query(
            """
            SELECT \(Self.cardColumns) FROM cards
            WHERE lower(name) LIKE ?1 ESCAPE '\\'
            ORDER BY (lower(name) LIKE ?2 ESCAPE '\\') DESC, is_funny, length(name), name
            LIMIT ?3
            """,
            [.text("%\(escaped)%"), .text("\(escaped)%"), .int(Int64(limit))], map: Self.card)
    }

    /// Full-text search over card names and Oracle text.
    func searchCards(fts query: String, limit: Int) throws -> [Card] {
        guard !query.isEmpty else { return [] }
        return try database().query(
            """
            SELECT \(Self.cardColumns.split(separator: ", ").map { "c.\($0)" }.joined(separator: ", "))
            FROM cards_fts f JOIN cards c ON c.id = f.rowid
            WHERE cards_fts MATCH ? ORDER BY bm25(cards_fts, 10, 1) LIMIT ?
            """,
            [.text(query), .int(Int64(limit))], map: Self.card)
    }

    func rulings(for oracleID: String) throws -> [Ruling] {
        try database().query(
            "SELECT id, published_at, source, comment FROM rulings WHERE oracle_id = ? ORDER BY published_at, id",
            [.text(oracleID)]
        ) { Ruling(id: $0.int(0), publishedAt: $0.string(1), source: $0.string(2), comment: $0.string(3)) }
    }

    // MARK: Name index

    /// In-memory index of every card name, for spotting card names inside a question.
    func cardNameIndex() throws -> CardNameIndex {
        if let nameIndex { return nameIndex }
        let rows = try database().query("SELECT name, card_id FROM card_names") { ($0.string(0), $0.int(1)) }
        let index = CardNameIndex(names: rows)
        nameIndex = index
        return index
    }
}
