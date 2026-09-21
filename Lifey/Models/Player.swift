import Foundation

/// One seat's running totals for the current game.
struct Player: Identifiable, Codable, Equatable {
    var id: UUID = UUID()
    var name: String
    var accentID: String
    var life: Int
    /// Counter totals keyed by `CounterKind.rawValue`.
    var counters: [String: Int] = [:]
    /// Commander damage taken, keyed by `Player.commanderKey(source:index:)`.
    var commanderDamage: [String: Int] = [:]
    /// 1 for a single commander, 2 when the deck runs partners or a background, more
    /// when the table picks up extra commanders mid-game.
    var commanderCount: Int = 1
    /// Names for this player's own commanders, in slot order. A blank or missing entry
    /// falls back to the numeral mark.
    var commanderNames: [String] = []

    /// The most commanders one seat can track at once.
    static let maxCommanders = 4

    func counter(_ kind: CounterKind) -> Int {
        counters[kind.rawValue] ?? 0
    }

    /// Works for built-in and custom counters alike, both keyed by their definition id.
    func counter(id: String) -> Int {
        counters[id] ?? 0
    }

    func commanderDamage(from source: UUID, index: Int) -> Int {
        commanderDamage[Player.commanderKey(source: source, index: index)] ?? 0
    }

    /// The name this player gave the commander in that slot, if they gave it one.
    func commanderName(index: Int) -> String? {
        guard index >= 0, index < commanderNames.count else { return nil }
        let trimmed = commanderNames[index].trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }

    /// What a tile shows for the commander: its name when it has one, otherwise a numeral.
    func commanderLabel(index: Int) -> String {
        commanderName(index: index) ?? Player.commanderMark(index: index)
    }

    /// The highest single commander's damage on this player, used for the lethal badge.
    var worstCommanderDamage: Int {
        commanderDamage.values.max() ?? 0
    }

    var isEliminated: Bool {
        if life <= 0 { return true }
        if let poisonLimit = CounterKind.poison.lethalThreshold, counter(.poison) >= poisonLimit { return true }
        return worstCommanderDamage >= 21
    }

    static func commanderKey(source: UUID, index: Int) -> String {
        "\(source.uuidString)#\(index)"
    }

    static func commanderMark(index: Int) -> String {
        let marks = ["I", "II", "III", "IV", "V", "VI"]
        return index >= 0 && index < marks.count ? marks[index] : "\(index + 1)"
    }

    /// The slot a commander damage key points at, or nil when the key is not this source's.
    static func commanderIndex(of key: String, source: UUID) -> Int? {
        let prefix = "\(source.uuidString)#"
        guard key.hasPrefix(prefix) else { return nil }
        return Int(key.dropFirst(prefix.count))
    }
}

/// Decoded by hand so a game saved by an older build, before commanders had names,
/// still resumes.
extension Player {
    private enum CodingKeys: String, CodingKey {
        case id, name, accentID, life, counters, commanderDamage, commanderCount, commanderNames
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        id = try container.decode(UUID.self, forKey: .id)
        name = try container.decode(String.self, forKey: .name)
        accentID = try container.decode(String.self, forKey: .accentID)
        life = try container.decode(Int.self, forKey: .life)
        counters = try container.decodeIfPresent([String: Int].self, forKey: .counters) ?? [:]
        commanderDamage = try container.decodeIfPresent([String: Int].self, forKey: .commanderDamage) ?? [:]
        commanderCount = try container.decodeIfPresent(Int.self, forKey: .commanderCount) ?? 1
        commanderNames = try container.decodeIfPresent([String].self, forKey: .commanderNames) ?? []
    }
}
