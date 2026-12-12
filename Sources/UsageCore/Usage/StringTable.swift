import Foundation
import SQLite3

/// The names the history repeats (models, counters, tools, folders), each stored once in `str_dict`
/// and referred to by a number. Each is kept in memory once it has been looked up.
///
/// Rows are only ever added, so a name found stays right whatever other processes do, and one not
/// found is looked for in the database. Ids come from SQLite inside the write that needs them, and
/// `forget` must be called if that write is rolled back, since SQLite then hands the same ids out again.
final class StringTable {
    enum Kind: Int64, CaseIterable {
        case model = 1, statKey, tool, directory
    }

    /// Compared byte for byte, as SQLite does. Swift's `==` treats differently encoded accents as equal.
    private struct Exact: Hashable {
        var string: String

        static func == (a: Exact, b: Exact) -> Bool { a.string.utf8.elementsEqual(b.string.utf8) }
        func hash(into hasher: inout Hasher) {
            var string = string
            string.withUTF8 { hasher.combine(bytes: UnsafeRawBufferPointer($0)) }
        }
    }

    private let db: SQLiteDB
    private var ids: [Kind: [Exact: Int64]] = [:]
    /// By id.
    private var strings: [String?] = []

    init(db: SQLiteDB) { self.db = db }

    func forget() {
        ids = [:]
        strings = []
    }

    private func add(_ string: String, _ kind: Kind, id: Int64) {
        guard let index = Int(exactly: id), index >= 0 else { return }
        if strings.count <= index { strings.append(contentsOf: repeatElement(nil, count: index + 1 - strings.count)) }
        strings[index] = string
        ids[kind, default: [:]][Exact(string: string)] = id
    }

    func find(_ string: String, _ kind: Kind) throws -> Int64? {
        if let id = ids[kind]?[Exact(string: string)] { return id }
        let id = try db.queryOne("SELECT id FROM str_dict WHERE kind = ? AND val = ?", bind: { stmt in
            SQLiteDB.bindInt(stmt, 1, kind.rawValue)
            SQLiteDB.bindText(stmt, 2, string)
        }) { SQLiteDB.columnInt($0, 0) }
        if let id { add(string, kind, id: id) }
        return id
    }

    /// Only inside a write transaction.
    func intern(_ string: String, _ kind: Kind) throws -> Int64 {
        if let id = try find(string, kind) { return id }
        try db.execute("INSERT INTO str_dict (kind, val) VALUES (?, ?)") { stmt in
            SQLiteDB.bindInt(stmt, 1, kind.rawValue)
            SQLiteDB.bindText(stmt, 2, string)
        }
        let id = db.lastInsertedID
        add(string, kind, id: id)
        return id
    }

    func string(_ id: Int64) throws -> String? {
        if id > 0, id < strings.count, let known = strings[Int(id)] { return known }
        let row = try db.queryOne("SELECT kind, val FROM str_dict WHERE id = ?", bind: { SQLiteDB.bindInt($0, 1, id) }) {
            (Kind(rawValue: SQLiteDB.columnInt($0, 0)), SQLiteDB.columnText($0, 1))
        }
        guard let (kind, string) = row, let kind else { return nil }
        add(string, kind, id: id)
        return string
    }

    /// Every name of one kind as the database has them now, in byte order, which is how SQLite sorts text.
    struct Listing {
        private(set) var names: [String] = []
        /// By id: the name's place in `names`, or nil for an id of another kind.
        private var places: [Int?] = []

        fileprivate mutating func append(_ name: String, id: Int64) {
            guard let index = Int(exactly: id), index >= 0 else { return }
            if places.count <= index { places.append(contentsOf: repeatElement(nil, count: index + 1 - places.count)) }
            places[index] = names.count
            names.append(name)
        }

        func place(_ id: Int64) -> Int? {
            id > 0 && id < places.count ? places[Int(id)] : nil
        }
    }

    func list(_ kind: Kind) throws -> Listing {
        var listing = Listing()
        // The index on (kind, val) holds them in this order.
        try db.query("SELECT id, val FROM str_dict WHERE kind = ? ORDER BY val", bind: { SQLiteDB.bindInt($0, 1, kind.rawValue) }) { stmt in
            listing.append(SQLiteDB.columnText(stmt, 1), id: SQLiteDB.columnInt(stmt, 0))
        }
        return listing
    }
}
