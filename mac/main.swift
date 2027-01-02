// Closer Circle.app: the Mac app version of triage.py. It shows the same page (index.html) in a window, reads
// Contacts through Apple's Contacts framework (so macOS asks for Contacts permission), reads Messages, WhatsApp and
// call history read-only when it has Full Disk Access, and only sends or deletes after a native confirmation.
// Decisions live in ~/Documents/Closer Circle/ (two CSV files). The bundle id stays com.koerschner.contacts-triage from
// before the rename, so macOS keeps its permissions and saved settings.
import Cocoa
import Contacts
import SQLite3
import WebKit
import os

/// Diagnostics go to the macOS log only (Console.app, subsystem com.koerschner.contacts-triage), never to a file.
let diagLog = Logger(subsystem: "com.koerschner.contacts-triage", category: "app")
func diag(_ s: String) { diagLog.notice("\(s, privacy: .public)") }

let APPLE = 978307200.0
let YEAR = 365.25 * 86400
let fm = FileManager.default
let HOME = NSHomeDirectory()
let BUILTIN_MESSAGE = "Happy new year!"
var DEFAULT_MESSAGE: String { UserDefaults.standard.string(forKey: "defaultMessage") ?? BUILTIN_MESSAGE }
let store = CNContactStore()

// MARK: - small helpers

typealias J = [String: Any]

func num(_ v: Any?) -> Double? {
    if let i = v as? Int64 { return Double(i) }
    if let d = v as? Double { return d }
    if let s = v as? String { return Double(s) }
    return nil
}
func str(_ v: Any?) -> String? {
    if let s = v as? String { return s }
    if let d = v as? Data { return String(decoding: d, as: UTF8.self) }
    return nil
}
func nphone(_ s: String?) -> String {
    var d = (s ?? "").filter(\.isNumber).filter(\.isASCII)
    if d.count == 11 && d.first == "1" { d.removeFirst() }
    return d.count >= 10 ? String(d.suffix(10)) : d
}
let dayFmt: DateFormatter = { let f = DateFormatter(); f.dateFormat = "yyyy-MM-dd"; f.locale = Locale(identifier: "en_US_POSIX"); return f }()
func iso(_ ts: Double?) -> String? { ts.map { dayFmt.string(from: Date(timeIntervalSince1970: $0)) } }
func clean(_ t: String?) -> String {
    (t ?? "").replacingOccurrences(of: "\u{fffc}", with: "[attachment]")
        .replacingOccurrences(of: "\\s+", with: " ", options: .regularExpression).trimmingCharacters(in: .whitespaces)
}
func ago(_ ts: Double) -> String {
    let d = (Date().timeIntervalSince1970 - ts) / 86400
    if d < 1 { return "today" }
    if d < 2 { return "yesterday" }
    if d < 45 { return "\(Int(d.rounded())) days ago" }
    if d < 330 { return "\(Int((d / 30.4).rounded())) months ago" }
    let y = d / 365.25
    return y < 2 ? String(format: "%.1f years ago", y) : "\(Int(y.rounded())) years ago"
}
func prefix(_ s: String, _ n: Int) -> String { String(s.prefix(n)) }
func json(_ v: Any) -> Data { (try? JSONSerialization.data(withJSONObject: v, options: [])) ?? Data("{}".utf8) }

/// Newer Messages rows keep the text only inside attributedBody (a typedstream); pull the string out.
func body(_ text: String?, _ blob: Data?) -> String {
    if let t = text, !t.isEmpty { return t }
    guard let b = blob, let r0 = b.range(of: Data("NSString".utf8)) else { return "" }
    var r = b.subdata(in: r0.upperBound..<b.endIndex)
    guard let j = r.firstIndex(of: UInt8(ascii: "+")), j + 1 < r.endIndex else { return "" }
    r = r.subdata(in: (j + 1)..<r.endIndex)
    let bytes = [UInt8](r)
    guard !bytes.isEmpty else { return "" }
    var n = 0, start = 1
    if bytes[0] == 0x81, bytes.count >= 3 { n = Int(bytes[1]) | Int(bytes[2]) << 8; start = 3 }
    else if bytes[0] == 0x82, bytes.count >= 5 { n = Int(bytes[1]) | Int(bytes[2]) << 8 | Int(bytes[3]) << 16 | Int(bytes[4]) << 24; start = 5 }
    else { n = Int(bytes[0]) }
    let end = min(bytes.count, start + n)
    return String(decoding: bytes[start..<end], as: UTF8.self)
}

// MARK: - read-only SQLite

struct NoAccess: Error { let message: String }

final class DB {
    var h: OpaquePointer?
    init(_ p: String) throws {
        guard fm.fileExists(atPath: p) else { throw NoAccess(message: "missing") }
        if sqlite3_open_v2(p, &h, SQLITE_OPEN_READONLY, nil) != SQLITE_OK {
            defer { sqlite3_close(h) }
            throw NoAccess(message: String(cString: sqlite3_errmsg(h)))
        }
    }
    deinit { sqlite3_close(h) }
    func rows(_ sql: String) throws -> [J] { var out: [J] = []; try each(sql) { out.append($0) }; return out }
    /// Calls body for each row without holding the whole table in memory (Messages can have millions of rows).
    func each(_ sql: String, _ body: (J) -> Void) throws {
        var st: OpaquePointer?
        guard sqlite3_prepare_v2(h, sql, -1, &st, nil) == SQLITE_OK else { throw NoAccess(message: String(cString: sqlite3_errmsg(h))) }
        defer { sqlite3_finalize(st) }
        while true {
            let rc = sqlite3_step(st)
            if rc == SQLITE_DONE { break }
            guard rc == SQLITE_ROW else { throw NoAccess(message: String(cString: sqlite3_errmsg(h))) }
            var row = J()
            for i in 0..<sqlite3_column_count(st) {
                let name = String(cString: sqlite3_column_name(st, i))
                switch sqlite3_column_type(st, i) {
                case SQLITE_INTEGER: row[name] = sqlite3_column_int64(st, i)
                case SQLITE_FLOAT: row[name] = sqlite3_column_double(st, i)
                case SQLITE_TEXT: row[name] = String(cString: sqlite3_column_text(st, i))
                case SQLITE_BLOB:
                    let n = Int(sqlite3_column_bytes(st, i))
                    row[name] = n > 0 ? Data(bytes: sqlite3_column_blob(st, i), count: n) : Data()
                default: break
                }
            }
            body(row)
        }
    }
}

// MARK: - scan

let fetchKeys: [CNKeyDescriptor] = [CNContactIdentifierKey, CNContactGivenNameKey, CNContactMiddleNameKey, CNContactFamilyNameKey,
    CNContactOrganizationNameKey, CNContactNicknameKey, CNContactJobTitleKey, CNContactTypeKey, CNContactPhoneNumbersKey,
    CNContactEmailAddressesKey, CNContactBirthdayKey].map { $0 as CNKeyDescriptor }

func label(_ l: String?) -> String { l.map { CNLabeledValue<NSString>.localizedString(forLabel: $0).lowercased() } ?? "" }

var historyAvailable = true
/// Tests only: TRIAGE_CONTAINER limits the app to one Contacts account (for example "On My Mac"), so merging, deleting and
/// sending can be tried through the real app on throwaway contacts without touching anyone's real address book.
let ONLY_CONTAINER = ProcessInfo.processInfo.environment["TRIAGE_CONTAINER"]
func meIDs() -> Set<String> {
    guard let me = try? store.unifiedMeContactWithKeys(toFetch: [CNContactIdentifierKey as CNKeyDescriptor]) else { return [] }
    var ids: Set<String> = [me.identifier]
    let r = CNContactFetchRequest(keysToFetch: [CNContactIdentifierKey as CNKeyDescriptor]); r.unifyResults = false
    r.predicate = CNContact.predicateForContacts(withIdentifiers: [me.identifier])
    try? store.enumerateContacts(with: r) { c, _ in ids.insert(c.identifier) }
    return ids
}
var MESSAGES_DB = ProcessInfo.processInfo.environment["TRIAGE_MESSAGES_DB"] ?? HOME + "/Library/Messages/chat.db"
var WHATSAPP_DB = ProcessInfo.processInfo.environment["TRIAGE_WHATSAPP_DB"] ?? HOME + "/Library/Group Containers/group.net.whatsapp.WhatsApp.shared/ChatStorage.sqlite"
func scan() throws -> [J] {
    var people: [J] = []
    let req = CNContactFetchRequest(keysToFetch: fetchKeys)
    req.unifyResults = false   // one card per stored record, so a delete removes exactly that record
    if let only = ONLY_CONTAINER { req.predicate = CNContact.predicateForContactsInContainer(withIdentifier: only) }
    try store.enumerateContacts(with: req) { c, _ in
        let name = [c.givenName, c.middleName, c.familyName].filter { !$0.isEmpty }.joined(separator: " ")
        var bday: String? = nil
        if let b = c.birthday, let m = b.month, let d = b.day {
            bday = b.year.map { String(format: "%04d-%02d-%02d", $0, m, d) } ?? String(format: "--%02d-%02d", m, d)
        }
        people.append([
            "id": c.identifier,
            "name": !name.isEmpty ? name : (!c.organizationName.isEmpty ? c.organizationName : (!c.nickname.isEmpty ? c.nickname : "(no name)")),
            "org": c.organizationName, "first_name": c.givenName, "last_name": c.familyName, "job": c.jobTitle,
            "company": c.contactType == .organization,
            "phones": c.phoneNumbers.map { ["number": $0.value.stringValue, "label": label($0.label)] },
            "emails": c.emailAddresses.map { ($0.value as String).trimmingCharacters(in: .whitespaces) },
            "note": "", "birthday": bday as Any,
        ])
    }
    var byPhone = [String: [String]](), byEmail = [String: [String]](), byName = [String: [String]]()
    for c in people {
        let id = c["id"] as! String
        for p in c["phones"] as! [J] { let n = nphone(p["number"] as? String); if !n.isEmpty { byPhone[n, default: []].append(id) } }
        for e in c["emails"] as! [String] { byEmail[e.lowercased(), default: []].append(id) }
        byName[(c["name"] as! String).lowercased(), default: []].append(id)
    }
    func owners(_ h: String?) -> [String] {
        let h = (h ?? "").trimmingCharacters(in: .whitespaces)
        return h.contains("@") ? byEmail[h.lowercased()] ?? [] : byPhone[nphone(h)] ?? []
    }
    // channel -> contact id -> [(ts, fromMe, text, handle)]
    var threads: [String: [String: [(Double, Bool, String, String)]]] = ["im": [:], "wa": [:]]
    var groupLast = [String: Double]()
    var svc = [String: String]()

    // iMessage / SMS (needs Full Disk Access)
    historyAvailable = true
    do {
        let im = try DB(MESSAGES_DB)
        var chats = [Int64: J]()
        for r in try im.rows("select ROWID, chat_identifier, style from chat") { chats[r["ROWID"] as! Int64] = r }
        var handles = [Int64: String]()
        for r in try im.rows("select ROWID, id from handle") { handles[r["ROWID"] as! Int64] = str(r["id"]) }
        try im.each("""
            select m.date, m.is_from_me, m.text, m.attributedBody, m.service, m.associated_message_type amt,
            m.handle_id, m.cache_has_attachments att, j.chat_id from message m join chat_message_join j on j.message_id=m.ROWID
            where m.item_type=0
            """) { r in
            guard let cid = r["chat_id"] as? Int64, let ch = chats[cid], let date = num(r["date"]) else { return }
            let ts = (date > 1e12 ? date / 1e9 : date) + APPLE
            let fromMe = (num(r["is_from_me"]) ?? 0) != 0
            if (num(ch["style"]) ?? 0) == 45 {
                let amt = (num(r["amt"]) ?? 0) != 0
                var t = ""
                if !amt { t = clean(body(str(r["text"]), r["attributedBody"] as? Data)); if t.isEmpty && (num(r["att"]) ?? 0) != 0 { t = "[attachment]" } }
                let ident = str(ch["chat_identifier"]) ?? ""
                for o in owners(ident) { threads["im"]![o, default: []].append((ts, fromMe, t, ident)); svc[o] = str(r["service"]) ?? "iMessage" }
            } else if !fromMe, let hid = r["handle_id"] as? Int64 {
                for o in owners(handles[hid]) { groupLast[o] = max(groupLast[o] ?? 0, ts) }
            }
        }
    } catch let e as NoAccess where e.message == "missing" {
        // No Messages database at all (Messages never used): nothing to read, but access isn't the problem.
    } catch { historyAvailable = false }

    // WhatsApp for Mac (optional)
    if let wa = try? DB(WHATSAPP_DB) {
        func waOwners(_ jid: String?, _ name: String?) -> [String] {
            var o: [String] = []
            if let j = jid, j.hasSuffix("@s.whatsapp.net") { o = owners(String(j.split(separator: "@")[0])) }
            if o.isEmpty, let n = name?.lowercased(), let m = byName[n], m.count == 1 { o = m }
            return o
        }
        let media: [Int64: String] = [1: "[photo]", 2: "[video]", 3: "[voice message]", 4: "[contact]", 5: "[location]", 7: "[link]", 8: "[file]", 15: "[sticker]"]
        do {
            var sess = [Int64: J](), members = [Int64: (String?, String?)]()
            for r in try wa.rows("select Z_PK, ZCONTACTJID, ZPARTNERNAME, ZSESSIONTYPE from ZWACHATSESSION") { sess[r["Z_PK"] as! Int64] = r }
            for r in try wa.rows("select Z_PK, ZMEMBERJID, ZCONTACTNAME from ZWAGROUPMEMBER") { members[r["Z_PK"] as! Int64] = (str(r["ZMEMBERJID"]), str(r["ZCONTACTNAME"])) }
            try wa.each("select ZCHATSESSION, ZTEXT, ZISFROMME, ZMESSAGEDATE, ZMESSAGETYPE, ZGROUPMEMBER from ZWAMESSAGE where ZMESSAGEDATE is not null") { r in
                guard let sid = r["ZCHATSESSION"] as? Int64, let se = sess[sid], let d = num(r["ZMESSAGEDATE"]) else { return }
                let ts = d + APPLE, fromMe = (num(r["ZISFROMME"]) ?? 0) != 0, type = num(se["ZSESSIONTYPE"]) ?? -1
                if type == 0 {
                    var t = clean(str(r["ZTEXT"]))
                    if t.isEmpty { t = media[r["ZMESSAGETYPE"] as? Int64 ?? -1] ?? "" }
                    if !t.isEmpty {
                        let jid = str(se["ZCONTACTJID"]) ?? ""
                        for o in waOwners(jid, str(se["ZPARTNERNAME"])) { threads["wa"]![o, default: []].append((ts, fromMe, t, jid)) }
                    }
                } else if type == 1, !fromMe, let gm = r["ZGROUPMEMBER"] as? Int64, let m = members[gm] {
                    for o in waOwners(m.0, m.1) { groupLast[o] = max(groupLast[o] ?? 0, ts) }
                }
            }
        } catch { NSLog("WhatsApp skipped: \(error)") }
    }

    // Call history (macOS keeps only recent calls)
    var calls = [String: [(Double, Double, Bool)]]()
    if let ch = try? DB(HOME + "/Library/Application Support/CallHistoryDB/CallHistory.storedata"),
       let rows = try? ch.rows("select ZADDRESS, ZDATE, ZDURATION, ZORIGINATED from ZCALLRECORD") {
        for r in rows {
            guard let d = num(r["ZDATE"]) else { continue }
            for o in owners(str(r["ZADDRESS"])) { calls[o, default: []].append((d + APPLE, num(r["ZDURATION"]) ?? 0, (num(r["ZORIGINATED"]) ?? 0) != 0)) }
        }
    }

    var cards: [J] = []
    for var c in people {
        let id = c["id"] as! String
        var t = [String: J]()
        for (k, name) in [("im", svc[id] ?? "iMessage"), ("wa", "WhatsApp")] {
            let ms = (threads[k]![id] ?? []).sorted { $0.0 < $1.0 }
            guard let lastM = ms.last else { continue }
            let sent = ms.filter { $0.1 }.count
            let real = ms.filter { !$0.2.isEmpty }
            t[k] = ["channel": name == "iMessage" ? "iMessage" : (k == "wa" ? "WhatsApp" : "SMS"), "handle": lastM.3,
                    "count": ms.count, "sent": sent, "received": ms.count - sent, "first": iso(ms[0].0)!, "last": iso(lastM.0)!,
                    "last_ts": lastM.0, "last_from_me": lastM.1,
                    "recent": real.suffix(6).map { ["d": iso($0.0)!, "me": $0.1, "t": prefix($0.2, 400)] as J }]
        }
        let cl = (calls[id] ?? []).sorted { $0.0 < $1.0 }
        var ev: [(Double, String)] = t.values.map { ($0["last_ts"] as! Double, $0["channel"] as! String) }
        if let lc = cl.last { ev.append((lc.0, "call")) }
        let last = ev.max { $0.0 < $1.0 }
        let total = t.values.reduce(0) { $0 + ($1["count"] as! Int) }
        var to: J? = nil
        if let im = t["im"] { to = ["handle": im["handle"]!, "service": im["channel"]!] }
        else if let phones = c["phones"] as? [J], !phones.isEmpty {
            let p = phones.sorted { (["mobile", "iphone", "main", ""].contains($0["label"] as! String) ? 0 : 1) < (["mobile", "iphone", "main", ""].contains($1["label"] as! String) ? 0 : 1) }[0]["number"] as! String
            let d = p.filter { $0.isASCII && $0.isNumber }
            to = ["handle": p.trimmingCharacters(in: .whitespaces).hasPrefix("+") ? "+" + d : (d.count == 10 ? "+1" + d : "+" + d), "service": "auto"]
        }
        var s: String
        if let l = last {
            let top = t.values.max { ($0["last_ts"] as! Double) < ($1["last_ts"] as! Double) }
            let topTs = top?["last_ts"] as? Double ?? 0
            let who = top == nil || topTs < l.0 ? "talked" : ((top!["last_from_me"] as! Bool) ? "you wrote" : "they wrote")
            s = "Last \(who) \(ago(l.0)) on \(l.1)"
            if let tp = top, let rec = tp["recent"] as? [J], let lr = rec.last, topTs >= l.0 { s += ": \u{201c}\(prefix(lr["t"] as! String, 120))\u{201d}" }
            if total > 0 { s += " \u{00b7} \(total) messages since \(prefix(t.values.map { $0["first"] as! String }.min()!, 4))" }
            if !cl.isEmpty { s += " \u{00b7} \(cl.count) recent calls" }
        } else if let g = groupLast[id] { s = "No direct messages; last spoke in a group chat you share \(ago(g))." }
        else if !historyAvailable { s = "" }   // the page explains once, in a banner
        else { s = "No messages or calls found with this person." }
        c["kind"] = (c["company"] as! Bool) ? "business" : "person"; c["summary"] = s; c["to"] = to ?? NSNull()
        c["last"] = last.map { ["ts": $0.0, "channel": $0.1] } ?? NSNull()
        c["threads"] = t
        c["calls"] = cl.last.map { lc in ["count": cl.count, "last": iso(lc.0)!, "outgoing": lc.2, "minutes": (lc.1 / 6).rounded() / 10] } ?? NSNull()
        cards.append(c)
    }
    // Order: the people you talked to most recently first; people with no messages or calls after them, A to Z.
    func lastTs(_ c: J) -> Double { ((c["last"] as? J)?["ts"] as? Double) ?? 0 }
    cards.sort {
        let a = lastTs($0), b = lastTs($1)
        if a != b { return a > b }
        return ($0["name"] as! String).lowercased() < ($1["name"] as! String).lowercased()
    }
    return cards
}

// MARK: - the app's two plain-text files: the decisions (written live, read back to resume) and the contacts to delete

let lock = NSLock()
/// Moves the folder from before the rename (~/Documents/Contacts Triage) to the new name, once, if the new one doesn't exist.
@discardableResult
func migrateFolder(from old: String, to new: String) -> Bool {
    var dir: ObjCBool = false
    guard fm.fileExists(atPath: old, isDirectory: &dir), dir.boolValue, !fm.fileExists(atPath: new) else { return false }
    do { try fm.moveItem(atPath: old, toPath: new); return true } catch { return false }
}
let FILES: String = {
    if let f = ProcessInfo.processInfo.environment["TRIAGE_FILES"] { return f }
    let new = HOME + "/Documents/Closer Circle"
    migrateFolder(from: HOME + "/Documents/Contacts Triage", to: new)
    return new
}()
/// The app's two files, each dated the day it was first written (yyyymmdd) and kept under that name after that:
/// contact-decisions-yyyymmdd.csv (written as you go, read back to resume) and old-contacts-yyyymmdd.csv (contacts to delete).
func datedFile(_ prefix: String) -> String {
    let existing = ((try? fm.contentsOfDirectory(atPath: FILES)) ?? []).filter { $0.range(of: "^\(prefix)-[0-9]{8}\\.csv$", options: .regularExpression) != nil }.sorted()
    if let last = existing.last { return FILES + "/" + last }
    let f = DateFormatter(); f.dateFormat = "yyyyMMdd"; f.locale = Locale(identifier: "en_US_POSIX")
    return FILES + "/\(prefix)-\(f.string(from: Date())).csv"
}
let DECISIONS_CSV = datedFile("contact-decisions")
var DELETES_CSV: String { datedFile("old-contacts") }
let stampFmt: DateFormatter = { let f = DateFormatter(); f.dateFormat = "yyyy-MM-dd HH:mm:ss"; f.locale = Locale(identifier: "en_US_POSIX"); return f }()
func now() -> String { stampFmt.string(from: Date()) }

var cardsCache: J?
func loadCards() -> J { cardsCache ?? ["cards": []] }   // the scan lives in memory only; it's redone at every launch
func saveCards(_ d: J) { cardsCache = d }
func cardIndex() -> [String: J] { Dictionary(((loadCards()["cards"] as? [J]) ?? []).map { ($0["id"] as! String, $0) }, uniquingKeysWith: { a, _ in a }) }

func csvField(_ s: String) -> String {
    s.contains(where: { ",\"\n\r".contains($0) }) ? "\"" + s.replacingOccurrences(of: "\"", with: "\"\"") + "\"" : s
}
/// Reads a CSV (quoted fields may hold commas, quotes and line breaks) into rows keyed by the header.
func readCSV(_ p: String) -> [[String: String]] {
    guard var t = try? String(contentsOfFile: p, encoding: .utf8) else { return [] }
    if t.hasPrefix("\u{FEFF}") { t.removeFirst() }
    var rows: [[String]] = [], row: [String] = [], field = "", quoted = false
    var it = Array(t.unicodeScalars).makeIterator(); var pending: Unicode.Scalar? = nil
    func next() -> Unicode.Scalar? { if let p = pending { pending = nil; return p }; return it.next() }
    while let ch = next() {
        if quoted {
            if ch == "\"" { if let n = next() { if n == "\"" { field.unicodeScalars.append(n) } else { quoted = false; pending = n } } else { quoted = false } }
            else { field.unicodeScalars.append(ch) }
        } else if ch == "\"" { quoted = true }
        else if ch == "," { row.append(field); field = "" }
        else if ch == "\r" { continue }
        else if ch == "\n" { row.append(field); rows.append(row); row = []; field = "" }
        else { field.unicodeScalars.append(ch) }
    }
    if !field.isEmpty || !row.isEmpty { row.append(field); rows.append(row) }
    guard let head = rows.first else { return [] }
    return rows.dropFirst().filter { $0.contains { !$0.isEmpty } }.map { r in
        Dictionary(head.enumerated().map { ($1, $0 < r.count ? r[$0] : "") }, uniquingKeysWith: { a, _ in a })
    }
}
func writeCSV(_ p: String, _ head: [String], _ rows: [[String]]) throws {
    try fm.createDirectory(atPath: (p as NSString).deletingLastPathComponent, withIntermediateDirectories: true)
    let t = "\u{FEFF}" + ([head] + rows).map { $0.map(csvField).joined(separator: ",") }.joined(separator: "\r\n") + "\r\n"   // BOM: Excel reads accents
    try Data(t.utf8).write(to: URL(fileURLWithPath: p), options: .atomic)
}

/// contact-decisions-yyyymmdd.csv: one row per decided contact. "Next step" is text, keep or delete; "Done" says what happened
/// (sent, deleted, or why it failed). The page works with the same data as: contact ID -> action, name, message, ts, done.
let DEC_HEAD = ["Name", "Next step", "Message", "Phone", "Email", "Decided", "Done", "Contact ID"]
var decisionsUnreadable = false   // set when the file exists but isn't a decisions file; then nothing is written over it
func loadDec() -> J {
    var d = J()
    if let t = try? String(contentsOfFile: DECISIONS_CSV, encoding: .utf8), !t.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
        decisionsUnreadable = !(t.split(separator: "\n").first ?? "").contains("Contact ID")
    } else if fm.fileExists(atPath: DECISIONS_CSV) && !fm.isReadableFile(atPath: DECISIONS_CSV) { decisionsUnreadable = true }
    else { decisionsUnreadable = false }
    for r in readCSV(DECISIONS_CSV) {
        guard let id = r["Contact ID"], !id.isEmpty, let step = r["Next step"]?.lowercased(), ["text", "keep", "delete"].contains(step) else { continue }
        let ts = stampFmt.date(from: r["Decided"] ?? "")?.timeIntervalSince1970 ?? 0
        d[id] = ["action": step == "text" ? "message" : step, "name": r["Name"] ?? "", "message": r["Message"] ?? "", "ts": ts, "done": r["Done"] ?? ""]
    }
    return d
}
@discardableResult
func saveDec(_ d: J) -> String? {
    if decisionsUnreadable { return "\((DECISIONS_CSV as NSString).lastPathComponent) isn't a decisions file anymore; fix or move it, then reopen the app." }
    let cards = cardIndex()
    let rows = d.compactMap { id, v -> (Double, [String])? in
        guard let e = v as? J else { return nil }
        let c = cards[id], a = e["action"] as? String ?? "keep", ts = num(e["ts"]) ?? 0
        let phone = ((c?["phones"] as? [J])?.first?["number"] as? String) ?? "", email = (c?["emails"] as? [String])?.first ?? ""
        return (ts, [e["name"] as? String ?? c?["name"] as? String ?? "", a == "message" ? "text" : a, a == "message" ? e["message"] as? String ?? "" : "",
                     phone, email, ts > 0 ? stampFmt.string(from: Date(timeIntervalSince1970: ts)) : "", e["done"] as? String ?? "", id])
    }.sorted { $0.0 < $1.0 }.map(\.1)
    do { try writeCSV(DECISIONS_CSV, DEC_HEAD, rows); return nil }
    catch { return "Couldn't save \((DECISIONS_CSV as NSString).lastPathComponent): \((error as NSError).localizedFailureReason ?? error.localizedDescription)" }
}
/// Records what happened to one decision; a deleted contact also leaves the cards.
func markDone(_ id: String, _ text: String, deleted: Bool = false) {
    lock.lock(); defer { lock.unlock() }
    var d = loadDec(); if var e = d[id] as? J { e["done"] = text; d[id] = e }
    saveDec(d)
    if deleted { var data = loadCards(); data["cards"] = (data["cards"] as? [J] ?? []).filter { $0["id"] as? String != id }; saveCards(data) }
}
func isDone(_ e: J) -> Bool { let t = e["done"] as? String ?? ""; return t.hasPrefix("sent") || t.hasPrefix("deleted") || t.hasPrefix("not delivered") }

/// Delivery check, for past sends as well as new ones (run at launch and after each send). A text marked sent counts as
/// not delivered when every message this Mac sent to that person (any of their numbers or emails) since then failed in
/// Messages. If a later one got through (for example resent as SMS from Messages), it's marked sent again. Not delivered
/// texts leave the send queue: nothing is ever resent on its own. Returns the contacts newly marked not delivered.
@discardableResult
func checkDelivery() -> [String] {
    guard let db = try? DB(MESSAGES_DB) else { return [] }
    let dec = loadDec(), cards = cardIndex()
    var targets: [(id: String, t: Double, stamp: String, keys: Set<String>, undelivered: Bool)] = []
    for (id, v) in dec {
        guard let e = v as? J, e["action"] as? String == "message", let c = cards[id] else { continue }
        let done = e["done"] as? String ?? ""
        let sent = done.hasPrefix("sent "), und = done.hasPrefix("not delivered ")
        guard sent || und else { continue }
        let stamp = String(done.dropFirst(sent ? 5 : 14).prefix(19))
        guard let t = stampFmt.date(from: stamp)?.timeIntervalSince1970 else { continue }
        var keys = Set<String>()
        for p in c["phones"] as? [J] ?? [] { let n = nphone(p["number"] as? String); if !n.isEmpty { keys.insert(n) } }
        for em in c["emails"] as? [String] ?? [] { keys.insert(em.lowercased()) }
        if let h = (c["to"] as? J)?["handle"] as? String { keys.insert(h.contains("@") ? h.lowercased() : nphone(h)) }
        targets.append((id, t, stamp, keys, und))
    }
    guard let first = targets.map({ $0.t }).min() else { return [] }
    var msgs = [String: [(t: Double, error: Int)]]()
    try? db.each("select h.id handle, m.error, m.date from message m join handle h on h.ROWID = m.handle_id where m.is_from_me = 1 and m.date >= \(Int64((first - APPLE - 5) * 1e9))") { r in
        let hd = str(r["handle"]) ?? "", key = hd.contains("@") ? hd.lowercased() : nphone(hd)
        guard let d = num(r["date"]) else { return }
        msgs[key, default: []].append(((d > 1e12 ? d / 1e9 : d) + APPLE, Int(num(r["error"]) ?? 0)))
    }
    var newly: [String] = []
    for x in targets {
        let ms = x.keys.flatMap { msgs[$0] ?? [] }.filter { $0.t >= x.t - 5 }
        guard !ms.isEmpty else { continue }   // not in Messages yet: leave it
        let delivered = ms.contains { $0.error == 0 }
        if !delivered && !x.undelivered {
            markDone(x.id, "not delivered \(x.stamp) (Messages error \(ms.first { $0.error != 0 }!.error))"); newly.append(x.id)
        } else if delivered && x.undelivered { markDone(x.id, "sent \(x.stamp), delivered later") }
    }
    if !newly.isEmpty { diag("delivery check: \(newly.count) not delivered") }
    return newly
}

struct Plan { var sends: [(J, String)] = [], retries: [(J, String)] = [], noNumber: [J] = [], deletes: [J] = [], keeps: [J] = [], total = 0, decided = 0 }

func makePlan() -> Plan {
    let cards = cardIndex(), dec = loadDec()
    var p = Plan(); p.total = cards.count; p.decided = dec.count
    var seen = Set<String>()
    let items = dec.compactMap { k, v -> (String, J)? in (v as? J).map { (k, $0) } }.sorted { (num($0.1["ts"]) ?? 0) < (num($1.1["ts"]) ?? 0) }
    for (cid, d) in items where (d["done"] as? String ?? "").hasPrefix("not delivered") && d["action"] as? String == "message" {
        if let c = cards[cid] { p.retries.append((c, d["message"] as? String ?? "")) }   // for "Resend as SMS"
    }
    for (cid, d) in items where !isDone(d) {
        guard let c = cards[cid] else { continue }
        let a = d["action"] as? String
        if a == "delete" { p.deletes.append(c) }
        else if a == "message", let to = c["to"] as? J, let h = to["handle"] as? String {
            if seen.insert(h).inserted { p.sends.append((c, d["message"] as? String ?? "")) }
        } else if a == "message" { p.noNumber.append(c) }
        else { p.keeps.append(c) }
    }
    return p
}

func pad(_ s: String, _ n: Int) -> String { s.count >= n ? prefix(s, n) : s + String(repeating: " ", count: n - s.count) }

func planText(_ p: Plan) -> String {
    var o = "\(p.total) contacts: \(p.decided) decided, \(p.total - p.decided) not reviewed (left alone)\n\nSEND \(p.sends.count) messages\n"
    for (c, m) in p.sends { let to = c["to"] as! J; o += "  \(pad(c["name"] as! String, 30)) \(pad(to["handle"] as! String, 26)) \(pad(to["service"] as! String, 9)) \"\(m)\"\n" }
    o += "\nDELETE \(p.deletes.count) contacts\n"
    for c in p.deletes {
        let ph = (c["phones"] as! [J]).map { $0["number"] as! String }
        o += "  \(pad(c["name"] as! String, 30)) \((ph.isEmpty ? c["emails"] as! [String] : ph).joined(separator: ", "))\n"
    }
    o += "\nKEEP: \(p.keeps.count)\n"
    return o
}

func appleScriptString(_ s: String) -> String {
    "\"" + s.replacingOccurrences(of: "\\", with: "\\\\").replacingOccurrences(of: "\"", with: "\\\"") + "\""
}

let ENV = ProcessInfo.processInfo.environment
let NOT_ALLOWED = -1743   // errAEEventNotPermitted: the user said no to "control Messages"

/// Returns ok, a detail line, and the AppleScript error number. TRIAGE_FAKE_SEND=ok|fail|deny simulates Messages for tests.
func sendMessage(_ handle: String, _ text: String, _ service: String) -> (Bool, String, Int) {
    if let fake = ProcessInfo.processInfo.environment["TRIAGE_FAKE_SEND"] {
        Thread.sleep(forTimeInterval: Double(ProcessInfo.processInfo.environment["TRIAGE_FAKE_DELAY"] ?? "") ?? 0.2)
        switch fake {
        case "ok": return (true, "via \(service) (simulated): \(text)", 0)
        case "deny": return (false, "not allowed to control Messages (simulated)", NOT_ALLOWED)
        default: return (false, "no \(service) account in Messages (simulated)", -1728)
        }
    }
    let src = """
    tell application "Messages"
      set s to 1st account whose service type = \(service == "iMessage" ? "iMessage" : "SMS")
      send \(appleScriptString(text)) to participant \(appleScriptString(handle)) of s
    end tell
    """
    var err: NSDictionary?
    var ok = false
    DispatchQueue.main.sync { ok = NSAppleScript(source: src)?.executeAndReturnError(&err) != nil }
    let n = err?[NSAppleScript.errorNumber] as? Int ?? 0
    if ok { return (true, "via \(service)", 0) }
    if n == -1728 { return (false, "no \(service) account in Messages", n) }
    return (false, err?[NSAppleScript.errorMessage] as? String ?? "failed", n)
}

/// old-contacts-yyyymmdd.csv: every contact marked delete, with all its details, so it can be added back
/// (Contacts › File › Import). Rows of contacts already deleted are kept, with when. Returns the file and the count.
let DEL_HEAD = ["Status", "First", "Middle", "Last", "Nickname", "Organization", "Job Title", "Phones", "Emails", "Addresses", "Birthday", "Websites", "Related People", "Contact ID"]
func exportDeletes() throws -> (String, Int) {
    let dec = loadDec()
    var rows = [String: [String]]()
    for r in readCSV(DELETES_CSV) where (r["Status"] ?? "").hasPrefix("deleted") {
        if let id = r["Contact ID"] { rows[id] = DEL_HEAD.map { r[$0] ?? "" } }
    }
    let ids = dec.compactMap { id, v -> String? in (v as? J)?["action"] as? String == "delete" ? id : nil }
    let keys: [CNKeyDescriptor] = [CNContactVCardSerialization.descriptorForRequiredKeys()]
    let req = CNContactFetchRequest(keysToFetch: keys); req.unifyResults = false
    req.predicate = CNContact.predicateForContacts(withIdentifiers: ids)
    func lbl(_ l: String?) -> String { l.map { CNLabeledValue<NSString>.localizedString(forLabel: $0) } ?? "" }
    func item(_ l: String?, _ v: String) -> String { let t = lbl(l); return t.isEmpty ? v : "\(t): \(v)" }
    try store.enumerateContacts(with: req) { c, _ in
        func has(_ k: String) -> Bool { c.isKeyAvailable(k) }
        var bday = ""
        if has(CNContactBirthdayKey), let b = c.birthday, let m = b.month, let d = b.day {
            bday = b.year.map { String(format: "%04d-%02d-%02d", $0, m, d) } ?? String(format: "--%02d-%02d", m, d)
        }
        let done = (dec[c.identifier] as? J)?["done"] as? String ?? ""
        rows[c.identifier] = [done.hasPrefix("deleted") ? done : "to delete", c.givenName, has(CNContactMiddleNameKey) ? c.middleName : "", c.familyName,
            has(CNContactNicknameKey) ? c.nickname : "", c.organizationName, has(CNContactJobTitleKey) ? c.jobTitle : "",
            c.phoneNumbers.map { item($0.label, $0.value.stringValue) }.joined(separator: "; "),
            c.emailAddresses.map { item($0.label, $0.value as String) }.joined(separator: "; "),
            (has(CNContactPostalAddressesKey) ? c.postalAddresses : []).map { item($0.label, CNPostalAddressFormatter.string(from: $0.value, style: .mailingAddress).replacingOccurrences(of: "\n", with: ", ")) }.joined(separator: "; "),
            bday, (has(CNContactUrlAddressesKey) ? c.urlAddresses : []).map { item($0.label, $0.value as String) }.joined(separator: "; "),
            (has(CNContactRelationsKey) ? c.contactRelations : []).map { item($0.label, $0.value.name) }.joined(separator: "; "), c.identifier]
    }
    let pending = rows.values.filter { $0[0] == "to delete" }.count
    try writeCSV(DELETES_CSV, DEL_HEAD, rows.values.sorted { ($0[3] + $0[1]).lowercased() < ($1[3] + $1[1]).lowercased() })
    return (DELETES_CSV, pending)
}
func markDeletedInExport(_ id: String, _ when: String) {
    var rows = readCSV(DELETES_CSV)
    for i in rows.indices where rows[i]["Contact ID"] == id { rows[i]["Status"] = "deleted " + when }
    try? writeCSV(DELETES_CSV, DEL_HEAD, rows.map { r in DEL_HEAD.map { r[$0] ?? "" } })
}
func revealFile(_ p: String) { NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: p)]) }

func deleteContact(_ id: String) -> (Bool, String) {
    if let f = ProcessInfo.processInfo.environment["TRIAGE_FAKE_DELETE"] { return f == "fail" ? (false, "simulated failure") : (true, "(simulated)") }
    do {
        let c = try store.unifiedContact(withIdentifier: id, keysToFetch: [CNContactIdentifierKey as CNKeyDescriptor])
        let r = CNSaveRequest(); r.delete(c.mutableCopy() as! CNMutableContact); try store.execute(r)
        return (true, "")
    } catch { return (false, error.localizedDescription) }
}

// MARK: - duplicates: proposals and merging

func normName(_ s: String) -> String {
    s.lowercased().folding(options: .diacriticInsensitive, locale: nil).components(separatedBy: CharacterSet.alphanumerics.inverted).filter { !$0.isEmpty }.joined(separator: " ")   // digits count: "Bulk 0001" isn't "Bulk 0002"
}
/// Groups of cards that look like one person: they share a phone number (last 10 digits) or an email, or have the same
/// name (case, accents and punctuation ignored). Skipped groups (remembered in the app's preferences) aren't proposed again.
func mergeGroups(_ cards: [J]) -> [[String]] {
    var parent = [String: String]()
    func find(_ x: String) -> String { var x = x; while let p = parent[x], p != x { parent[x] = parent[p] ?? p; x = p }; return x }
    func union(_ a: String, _ b: String) { let ra = find(a), rb = find(b); if ra != rb { parent[rb] = ra } }
    var seen = [String: String]()
    let me = meIDs()
    for c in cards where !me.contains(c["id"] as! String) {
        let id = c["id"] as! String; parent[id] = parent[id] ?? id
        var keys: [String] = []
        for p in c["phones"] as? [J] ?? [] { let n = nphone(p["number"] as? String); if n.count >= 7 { keys.append("p" + n) } }
        for e in c["emails"] as? [String] ?? [] { keys.append("e" + e.lowercased()) }
        let n = normName(c["name"] as? String ?? ""); if !n.isEmpty && n != "no name" && n.contains(" ") { keys.append("n" + n) }
        for k in keys { if let o = seen[k] { union(o, id) } else { seen[k] = id } }
    }
    var groups = [String: [String]]()
    for c in cards where !me.contains(c["id"] as! String) { let id = c["id"] as! String; groups[find(id), default: []].append(id) }
    let skipped = Set(UserDefaults.standard.stringArray(forKey: "skippedMerges") ?? [])
    return groups.values.filter { $0.count > 1 && !skipped.contains($0.sorted().joined(separator: "|")) }.map { $0.sorted() }
        .sorted { (cardsName($0.first!, cards)).lowercased() < (cardsName($1.first!, cards)).lowercased() }
}
func cardsName(_ id: String, _ cards: [J]) -> String { cards.first { $0["id"] as? String == id }?["name"] as? String ?? "" }

let mergeKeys: [CNKeyDescriptor] = [CNContactVCardSerialization.descriptorForRequiredKeys(), CNContactImageDataKey as CNKeyDescriptor]

let mergeLock = NSLock()

/// Merges the cards into one, all or nothing. It never edits an existing card (some cards have a damaged entry in the
/// Contacts database that makes any save to them fail with Cocoa error 134092): it adds one new card holding everything
/// from the group (the fullest card's fields first, then every other phone, email, address, website, related name,
/// social profile, instant-message address, date, photo and missing name or company field), in the fullest card's
/// account; joins the notes through the Contacts app; checks the result; then deletes the originals (through the Contacts
/// app if Contacts refuses). If any step fails, the new card is removed again and the originals are left as they were.
func mergeContacts(_ ids: [String]) throws -> String {
    mergeLock.lock(); defer { mergeLock.unlock() }
    let req = CNContactFetchRequest(keysToFetch: mergeKeys); req.unifyResults = false
    req.predicate = CNContact.predicateForContacts(withIdentifiers: ids)
    var all: [CNContact] = []; try store.enumerateContacts(with: req) { c, _ in all.append(c) }
    guard all.count == ids.count else { throw NoAccess(message: "Some of these cards changed in Contacts. Reopen the app to see them again.") }
    func score(_ c: CNContact) -> Int { c.phoneNumbers.count + c.emailAddresses.count + c.postalAddresses.count + (c.givenName.isEmpty ? 0 : 2) + (c.familyName.isEmpty ? 0 : 2) + (c.imageData == nil ? 0 : 1) }
    all.sort { score($0) > score($1) }
    let name = { (c: CNContact) in [c.givenName, c.familyName].filter { !$0.isEmpty }.joined(separator: " ") }
    let who = name(all[0]).isEmpty ? all[0].organizationName : name(all[0])
    // Notes first (apps can't read them directly): if they can't be read, stop before anything changes.
    var notes: [String] = []
    if ENV["TRIAGE_TEST_NO_NOTES"] == nil {
        for c in all {
            let r = runContactsScript("tell application \"Contacts\" to get note of person id \(appleScriptString(c.identifier))")
            if !r.0 { throw NoAccess(message: r.2 == NOT_ALLOWED ? "Closer Circle isn't allowed to use the Contacts app, which it needs to keep the notes (System Settings › Privacy & Security › Automation)." : "Couldn't read the notes on \(who)'s cards: \(r.1)") }
            let t = r.1.trimmingCharacters(in: .whitespacesAndNewlines); if !t.isEmpty && t != "missing value" && !notes.contains(t) { notes.append(t) }
        }
    }
    // A brand-new card (never a copy: a copy keeps the old card's identifier), filled from the fullest card first.
    let merged = CNMutableContact(), first = all[0]
    func take<V>(_ key: String, _ get: (CNContact) -> V, _ set: (V) -> Void) { if first.isKeyAvailable(key) { set(get(first)) } }
    take(CNContactTypeKey, { $0.contactType }) { merged.contactType = $0 }
    take(CNContactNamePrefixKey, { $0.namePrefix }) { merged.namePrefix = $0 }
    take(CNContactGivenNameKey, { $0.givenName }) { merged.givenName = $0 }
    take(CNContactMiddleNameKey, { $0.middleName }) { merged.middleName = $0 }
    take(CNContactFamilyNameKey, { $0.familyName }) { merged.familyName = $0 }
    take(CNContactPreviousFamilyNameKey, { $0.previousFamilyName }) { merged.previousFamilyName = $0 }
    take(CNContactNameSuffixKey, { $0.nameSuffix }) { merged.nameSuffix = $0 }
    take(CNContactNicknameKey, { $0.nickname }) { merged.nickname = $0 }
    take(CNContactPhoneticGivenNameKey, { $0.phoneticGivenName }) { merged.phoneticGivenName = $0 }
    take(CNContactPhoneticMiddleNameKey, { $0.phoneticMiddleName }) { merged.phoneticMiddleName = $0 }
    take(CNContactPhoneticFamilyNameKey, { $0.phoneticFamilyName }) { merged.phoneticFamilyName = $0 }
    take(CNContactOrganizationNameKey, { $0.organizationName }) { merged.organizationName = $0 }
    take(CNContactDepartmentNameKey, { $0.departmentName }) { merged.departmentName = $0 }
    take(CNContactJobTitleKey, { $0.jobTitle }) { merged.jobTitle = $0 }
    take(CNContactBirthdayKey, { $0.birthday }) { merged.birthday = $0 }
    take(CNContactNonGregorianBirthdayKey, { $0.nonGregorianBirthday }) { merged.nonGregorianBirthday = $0 }
    take(CNContactImageDataKey, { $0.imageData }) { merged.imageData = $0 }
    func addMissing<T>(_ to: inout [CNLabeledValue<T>], _ from: [CNLabeledValue<T>], _ key: (T) -> String) {
        var have = Set(to.map { key($0.value) }); var out = to.map { CNLabeledValue(label: $0.label, value: $0.value) }
        for v in from where !have.contains(key(v.value)) { out.append(CNLabeledValue(label: v.label, value: v.value)); have.insert(key(v.value)) }
        to = out
    }
    // The longest first and last names in the group (what the merge page shows), then anything missing from the others.
    if let g = all.map({ $0.givenName }).max(by: { $0.count < $1.count }), g.count > merged.givenName.count { merged.givenName = g }
    if let f = all.map({ $0.familyName }).max(by: { $0.count < $1.count }), f.count > merged.familyName.count { merged.familyName = f }
    for o in all.dropFirst() {
        if merged.namePrefix.isEmpty, o.isKeyAvailable(CNContactNamePrefixKey) { merged.namePrefix = o.namePrefix }
        if merged.nameSuffix.isEmpty, o.isKeyAvailable(CNContactNameSuffixKey) { merged.nameSuffix = o.nameSuffix }
        if merged.previousFamilyName.isEmpty, o.isKeyAvailable(CNContactPreviousFamilyNameKey) { merged.previousFamilyName = o.previousFamilyName }
        if merged.givenName.isEmpty { merged.givenName = o.givenName }
        if merged.middleName.isEmpty { merged.middleName = o.middleName }
        if merged.familyName.isEmpty { merged.familyName = o.familyName }
        if merged.nickname.isEmpty { merged.nickname = o.nickname }
        if merged.organizationName.isEmpty { merged.organizationName = o.organizationName }
        if merged.jobTitle.isEmpty { merged.jobTitle = o.jobTitle }
        if merged.departmentName.isEmpty { merged.departmentName = o.departmentName }
        if merged.birthday == nil { merged.birthday = o.birthday }
        if merged.imageData == nil, let img = o.imageData { merged.imageData = img }
    }
    for o in all {   // all, including the first, so every list is rebuilt as fresh values for the new card
        addMissing(&merged.phoneNumbers, o.phoneNumbers) { nphone($0.stringValue).isEmpty ? $0.stringValue : nphone($0.stringValue) }
        addMissing(&merged.emailAddresses, o.emailAddresses) { ($0 as String).lowercased() }
        addMissing(&merged.postalAddresses, o.postalAddresses) { CNPostalAddressFormatter.string(from: $0, style: .mailingAddress).lowercased() }
        addMissing(&merged.urlAddresses, o.urlAddresses) { ($0 as String).lowercased() }
        addMissing(&merged.contactRelations, o.contactRelations) { $0.name.lowercased() }
        addMissing(&merged.socialProfiles, o.socialProfiles) { "\($0.service)|\($0.username)|\($0.urlString)".lowercased() }
        addMissing(&merged.instantMessageAddresses, o.instantMessageAddresses) { "\($0.service)|\($0.username)".lowercased() }
        addMissing(&merged.dates, o.dates) { "\($0.month ?? 0)-\($0.day ?? 0)-\($0.year ?? 0)" }
    }
    let container = (try? store.containers(matching: CNContainer.predicateForContainerOfContact(withIdentifier: all[0].identifier)).first?.identifier) ?? nil
    let fake = ProcessInfo.processInfo.environment["TRIAGE_FAKE_MERGE_FAIL"]   // tests only
    let add = CNSaveRequest(); add.add(merged, toContainerWithIdentifier: container)
    do { if fake == "add" { throw NoAccess(message: "simulated") }; try store.execute(add) }
    catch { throw NoAccess(message: "Contacts wouldn't save the merged card for \(who) (\(plain(error))). Nothing changed.") }
    let newID = merged.identifier
    guard !all.contains(where: { $0.identifier == newID }) else { throw NoAccess(message: "Contacts gave the merged card an old card's identifier; stopped.") }
    func undo(_ why: String) -> NoAccess {
        let r = CNSaveRequest(); r.delete(merged.mutableCopy() as! CNMutableContact)
        let undone = (try? store.execute(r)) != nil || runContactsScript("tell application \"Contacts\"\ndelete person id \(appleScriptString(newID))\nsave\nend tell").0
        return NoAccess(message: why + (undone ? " Nothing changed." : " The new merged card couldn't be removed again; the original cards are all still there."))
    }
    if !notes.isEmpty || fake == "note" {
        let joined = notes.joined(separator: "\n\n")
        let r = fake == "note" ? (false, "simulated", 0) : runContactsScript("tell application \"Contacts\"\nset note of person id \(appleScriptString(newID)) to \(appleScriptString(joined))\nsave\nend tell")
        if !r.0 { throw undo("Couldn't copy the notes to \(who)'s merged card (\(r.1)).") }
    }
    // Check the new card really holds every phone and email before removing anything.
    let check = try? store.unifiedContact(withIdentifier: newID, keysToFetch: [CNContactPhoneNumbersKey, CNContactEmailAddressesKey].map { $0 as CNKeyDescriptor })
    let needP = Set(all.flatMap { $0.phoneNumbers.map { nphone($0.value.stringValue).isEmpty ? $0.value.stringValue : nphone($0.value.stringValue) } })
    let needE = Set(all.flatMap { $0.emailAddresses.map { ($0.value as String).lowercased() } })
    guard let c = check, needP.isSubset(of: Set(c.phoneNumbers.map { nphone($0.value.stringValue).isEmpty ? $0.value.stringValue : nphone($0.value.stringValue) })),
          needE.isSubset(of: Set(c.emailAddresses.map { ($0.value as String).lowercased() })) else { throw undo("The merged card for \(who) came out incomplete.") }
    // Remove the originals: all at once, else one by one through the Contacts app.
    let del = CNSaveRequest(); for o in all { del.delete(o.mutableCopy() as! CNMutableContact) }
    var deleted = fake != "delete" && (try? store.execute(del)) != nil
    if !deleted && fake != "delete" {
        deleted = all.allSatisfy { o in
            (try? store.unifiedContact(withIdentifier: o.identifier, keysToFetch: [CNContactIdentifierKey as CNKeyDescriptor])) == nil ||
            runContactsScript("tell application \"Contacts\"\ndelete person id \(appleScriptString(o.identifier))\nsave\nend tell").0
        }
    }
    if !deleted {
        let left = all.filter { (try? store.unifiedContact(withIdentifier: $0.identifier, keysToFetch: [CNContactIdentifierKey as CNKeyDescriptor])) != nil }
        if left.count == all.count { throw undo("Contacts wouldn't remove \(who)'s old cards.") }
        throw NoAccess(message: "Merged \(who), but \(left.count) old card\(left.count == 1 ? "" : "s") couldn't be removed; delete \(left.count == 1 ? "it" : "them") in Contacts.")
    }
    return newID
}
func plain(_ e: Error) -> String {
    if let a = e as? NoAccess { return a.message }
    let n = e as NSError
    if n.code == 134092 { return "a damaged entry in the Contacts database" }
    if n.domain == CNErrorDomain { return n.localizedFailureReason ?? n.localizedDescription }
    return n.localizedDescription
}
func runContactsScript(_ src: String) -> (Bool, String, Int) {
    var err: NSDictionary?, out: NSAppleEventDescriptor?
    let run = { out = NSAppleScript(source: src)?.executeAndReturnError(&err) }
    if Thread.isMainThread { run() } else { DispatchQueue.main.sync(execute: run) }
    if let o = out { return (true, o.stringValue ?? "", 0) }
    return (false, err?[NSAppleScript.errorMessage] as? String ?? "failed", err?[NSAppleScript.errorNumber] as? Int ?? 0)
}

/// The merge page's data: each group's cards with their decisions, the merged result, and whether decisions conflict.
func mergeProposals() -> [J] {
    let cards = (loadCards()["cards"] as? [J]) ?? [], byId = cardIndex(), dec = loadDec()
    return mergeGroups(cards).map { ids in
        let cs = ids.compactMap { byId[$0] }
        var phones: [String] = [], seenP = Set<String>(), emails: [String] = [], seenE = Set<String>()
        for c in cs {
            for p in c["phones"] as? [J] ?? [] { let n = p["number"] as? String ?? ""; let k = nphone(n).isEmpty ? n : nphone(n); if seenP.insert(k).inserted { phones.append(n) } }
            for e in c["emails"] as? [String] ?? [] { if seenE.insert(e.lowercased()).inserted { emails.append(e) } }
        }
        let name = cs.map { $0["name"] as? String ?? "" }.max { $0.count < $1.count } ?? ""
        return ["ids": ids, "cards": cs.map { c in ["id": c["id"]!, "name": c["name"]!, "phones": c["phones"]!, "emails": c["emails"]!] as J },
                "merged": ["name": name, "phones": phones, "emails": emails], "decision": carriedDecision(ids, dec) ?? NSNull()] as J
    }
}

/// Merging comes before deciding, so the page shows no decisions. For decisions made before the merge page existed:
/// if every decided card agrees (same next step, and the same text for texts), the merged card keeps it; otherwise it has
/// none and goes back into the queue. A delete carries over only if every card in the group was marked delete, so a merge
/// never turns a keep, a text, or an undecided card into a delete.
func carriedDecision(_ ids: [String], _ dec: J) -> J? {
    let ds = ids.compactMap { id -> J? in (dec[id] as? J).flatMap { isDone($0) ? nil : $0 } }
    guard let first = ds.first else { return nil }
    let key = { (d: J) in (d["action"] as? String ?? "") + "|" + ((d["action"] as? String) == "message" ? (d["message"] as? String ?? "") : "") }
    guard Set(ds.map(key)).count == 1 else { return nil }
    if first["action"] as? String == "delete" && ds.count < ids.count { return nil }
    return first
}

/// After a merge: one card and one decision. The card keeps the most recent history; phones and emails are joined.
func settleMerge(_ ids: [String], keep: String, decision: J?) {
    lock.lock(); defer { lock.unlock() }
    var data = loadCards(); var cards = data["cards"] as? [J] ?? []
    let group = cards.filter { ids.contains($0["id"] as! String) }
    func lastTs(_ c: J) -> Double { ((c["last"] as? J)?["ts"] as? Double) ?? 0 }
    if var base = group.max(by: { lastTs($0) < lastTs($1) }) {
        var phones: [J] = [], seen = Set<String>(), emails: [String] = []
        for c in group { for p in c["phones"] as? [J] ?? [] { if seen.insert(nphone(p["number"] as? String)).inserted { phones.append(p) } }
                         for e in c["emails"] as? [String] ?? [] where !emails.contains(where: { $0.lowercased() == e.lowercased() }) { emails.append(e) } }
        base["id"] = keep; base["phones"] = phones; base["emails"] = emails
        base["name"] = group.map { $0["name"] as? String ?? "" }.max { $0.count < $1.count } ?? base["name"]!
        cards = cards.filter { !ids.contains($0["id"] as! String) }; cards.append(base)
        data["cards"] = cards; saveCards(data)
    }
    var d = loadDec()
    for id in ids { d.removeValue(forKey: id) }
    if var e = decision { e["ts"] = num(e["ts"]) ?? Date().timeIntervalSince1970; e.removeValue(forKey: "done"); d[keep] = e }
    saveDec(d)
}

/// Asks macOS whether this app may control Messages (and, with ask, shows the permission prompt if it hasn't been
/// answered). Messages has to be running for the check, so it's opened in the background if needed.
func messagesPermission(ask: Bool) -> OSStatus {
    if ProcessInfo.processInfo.environment["TRIAGE_FAKE_SEND"] != nil { return noErr }
    if NSRunningApplication.runningApplications(withBundleIdentifier: "com.apple.MobileSMS").isEmpty, let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: "com.apple.MobileSMS") {
        let cfg = NSWorkspace.OpenConfiguration(); cfg.activates = false; cfg.hides = true
        let done = DispatchSemaphore(value: 0); NSWorkspace.shared.openApplication(at: url, configuration: cfg) { _, _ in done.signal() }; _ = done.wait(timeout: .now() + 10)
        Thread.sleep(forTimeInterval: 1)
    }
    let target = NSAppleEventDescriptor(bundleIdentifier: "com.apple.MobileSMS")
    return AEDeterminePermissionToAutomateTarget(target.aeDesc, typeWildCard, typeWildCard, ask)
}
let MESSAGES_NOT_ALLOWED = "Closer Circle isn't allowed to control Messages. Allow it in System Settings › Privacy & Security › Automation › Closer Circle › Messages, then press the button again."
func openAutomationSettings() { DispatchQueue.main.async { NSWorkspace.shared.open(URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Automation")!) } }

/// The user's own Messages address (the one they send iMessages from), for "Send me a test".
func ownHandle() -> String? {
    if let h = ProcessInfo.processInfo.environment["TRIAGE_SELF_HANDLE"] { return h }   // tests only
    if let db = try? DB(MESSAGES_DB), let r = try? db.rows("select account from message where is_from_me = 1 and service = 'iMessage' and account is not null and account != '' order by date desc limit 1"),
       let a = r.first?["account"] as? String, a.count > 2 { return String(a.dropFirst(2)) }   // "P:+1555…" or "E:name@…"
    if let me = try? store.unifiedMeContactWithKeys(toFetch: [CNContactPhoneNumbersKey, CNContactEmailAddressesKey].map { $0 as CNKeyDescriptor }) {
        return me.phoneNumbers.first?.value.stringValue ?? (me.emailAddresses.first?.value as String?)
    }
    return nil
}

/// `CloserCircle --send-test` (from Terminal, for verifying the send path): one text to the user's own address through the
/// same path as the real send. Changes no decision. Not in the interface.
func sendTest() -> String {
    guard let me = ownHandle() else { return "Couldn't find your own number or email in Messages or on your card in Contacts." }
    let perm = messagesPermission(ask: true)
    if perm == OSStatus(NOT_ALLOWED) { openAutomationSettings(); return MESSAGES_NOT_ALLOWED }
    var res = sendMessage(me, "Closer Circle test", "iMessage")
    if !res.0 && res.2 != NOT_ALLOWED { res = sendMessage(me, "Closer Circle test", "SMS") }
    diag("send test -> \(res.0 ? "ok" : "failed \(res.2) \(res.1)")")
    if res.2 == NOT_ALLOWED { openAutomationSettings(); return MESSAGES_NOT_ALLOWED }
    return res.0 ? "Sent a test to you (\(me)). Check Messages." : "The test didn't send: \(res.1)"
}

let progressLock = NSLock()
var applying = false, cancelApply = false, progressText = "", progressDone = 0, progressTotal = 0
var lastApplyLog = ""   // one line per contact, for the macOS log and the self-test (the screen shows only counts)
func setProgress(_ t: String, _ done: Int = 0, _ total: Int = 0) { progressLock.lock(); progressText = t; progressDone = done; progressTotal = total; progressLock.unlock() }

/// Sends the queued texts (what = "send") or deletes the contacts marked delete (what = "delete"). Runs off the main thread.
/// Asks once in a native dialog with the exact count; works one item at a time so "Stop" takes effect after the current one.
func applyPlan(_ what: String) -> String {
    progressLock.lock()
    if applying { progressLock.unlock(); return "Already working. Wait for it to finish." }
    applying = true; cancelApply = false; progressText = ""; progressDone = 0; progressTotal = 0; lastApplyLog = ""
    progressLock.unlock()
    defer { progressLock.lock(); applying = false; progressLock.unlock() }
    let p = makePlan(), retry = what == "retry", sending = what == "send" || retry
    let list = retry ? p.retries : p.sends
    let n = sending ? list.count : p.deletes.count
    var o = ""
    var noNumber = 0
    if what == "send" { for c in p.noNumber { markDone(c["id"] as! String, "failed \(now()): no phone number"); o += "FAIL \(c["name"] as! String) no phone number\n"; noNumber += 1 } }
    if n == 0 { lastApplyLog = o; return (noNumber > 0 ? "\(noNumber) couldn't be texted: no phone number.\n" : "") + (retry ? "Nothing to resend." : sending ? "No texts left to send." : "No contacts left to delete.") }
    var savedTo = ""
    var go = ENV["TRIAGE_AUTO_CONFIRM"] != nil && ENV["TRIAGE_FAKE_SEND"] != nil   // tests only: never with real sending
    if !go { DispatchQueue.main.sync {
        let a = NSAlert(); a.alertStyle = .warning
        if retry {
            a.messageText = "Resend \(n) text\(n == 1 ? "" : "s") as SMS?"
            a.addButton(withTitle: "Cancel"); a.addButton(withTitle: "Resend")
        } else if sending {
            a.messageText = "Send \(n) text\(n == 1 ? "" : "s")?"
            a.addButton(withTitle: "Cancel"); a.addButton(withTitle: "Send")
        } else {
            a.messageText = "Delete \(n) contact\(n == 1 ? "" : "s")?"
            a.addButton(withTitle: "Cancel"); a.addButton(withTitle: "Delete")
        }
        go = a.runModal() == .alertSecondButtonReturn
    } }
    if !go { return "Cancelled." }
    if sending {
        let perm = messagesPermission(ask: true)
        diag("messages permission: \(perm)")
        if perm == OSStatus(NOT_ALLOWED) { openAutomationSettings(); return MESSAGES_NOT_ALLOWED }
    }
    if !sending {
        do {
            let (f, c) = try exportDeletes()
            let saved = Set(readCSV(f).filter { $0["Status"] == "to delete" }.compactMap { $0["Contact ID"] })
            let missing = p.deletes.filter { !saved.contains($0["id"] as! String) }
            if !missing.isEmpty { return "\(missing.count) contact\(missing.count == 1 ? "" : "s") didn't make it into \((f as NSString).lastPathComponent), so nothing was deleted." }
            o += "Saved \(c) contacts to \((f as NSString).lastPathComponent).\n"; savedTo = (f as NSString).lastPathComponent
        } catch { return "Couldn't save \((DELETES_CSV as NSString).lastPathComponent), so nothing was deleted: \(error.localizedDescription)" }
    }
    var okCount = 0, failReasons = [String: Int]()
    func record(_ c: J, _ ok: Bool, _ doneText: String, _ detail: String, deleted: Bool = false) {
        if ok { okCount += 1 } else { failReasons[detail.isEmpty ? "unknown error" : detail, default: 0] += 1 }
        markDone(c["id"] as! String, doneText, deleted: deleted)
        o += (ok ? "ok   " : "FAIL ") + (c["name"] as! String) + " " + detail + "\n"
    }
    func stopped() -> Bool { progressLock.lock(); defer { progressLock.unlock() }; return cancelApply }
    var notDone = 0, blocked = false
    let batchStart = Date()
    var sentTo = [String: J]()   // phone digits or email -> card, to match Messages' delivery results afterwards
    if sending {
        for (i, (c, m)) in list.enumerated() {
            if stopped() || blocked { notDone += 1; continue }
            setProgress("\(retry ? "Resending" : "Sending") \(i + 1) of \(n)", i, n)
            var to = (c["to"] as? J) ?? [:]
            if retry {   // SMS needs a phone number: the one used before if it was a number, else the card's first number
                let phone = (to["handle"] as? String).flatMap { $0.contains("@") ? nil : $0 } ?? ((c["phones"] as? [J])?.first?["number"] as? String)
                guard let ph = phone, !nphone(ph).isEmpty else {
                    record(c, false, "not delivered \(now()) (no phone number for SMS)", "no phone number for SMS"); continue
                }
                to = ["handle": ph, "service": "SMS"]
            }
            let h = to["handle"] as! String
            let first = (c["first_name"] as? String).flatMap { $0.isEmpty ? nil : $0 } ?? (c["name"] as? String ?? "").split(separator: " ").first.map(String.init) ?? ""
            let m = m.range(of: "{first name}", options: .caseInsensitive) == nil ? m   // a leftover placeholder is never sent as is
                : (first.isEmpty ? m.replacingOccurrences(of: ",? *\\{first name\\}", with: "", options: [.regularExpression, .caseInsensitive]) : m.replacingOccurrences(of: "{first name}", with: first, options: .caseInsensitive))
            var res = (false, "", 0), errs: [String] = []
            for s in (retry ? ["SMS"] : (to["service"] as! String) == "SMS" ? ["SMS", "iMessage"] : ["iMessage", "SMS"]) {
                res = sendMessage(h, m, s); if res.0 || res.2 == NOT_ALLOWED { break }; errs.append(res.1)
            }
            if res.2 == NOT_ALLOWED {
                blocked = true; notDone += 1
                o += MESSAGES_NOT_ALLOWED + "\n"; openAutomationSettings(); failReasons[MESSAGES_NOT_ALLOWED, default: 0] += 0
                continue
            }
            if !res.0 && errs.count == 2 && errs.allSatisfy({ $0.hasPrefix("no ") }) {
                res.1 = "Messages has no iMessage or SMS account (sign in to iMessage, or turn on Text Message Forwarding on your iPhone)"
            } else if !res.0 { res.1 = errs.joined(separator: "; ") }
            record(c, res.0, res.0 ? "sent \(now()) \(res.1)" : retry ? "not delivered \(now()) (SMS resend failed: \(res.1))" : "failed \(now()): \(res.1)", res.1)
            if res.0 { sentTo[h.contains("@") ? h.lowercased() : nphone(h)] = c }
            if ENV["TRIAGE_FAKE_SEND"] == nil { Thread.sleep(forTimeInterval: 1.5) }
        }
    } else {
        for (i, c) in p.deletes.enumerated() {
            if stopped() { notDone += 1; continue }
            setProgress("Deleting \(i + 1) of \(n)", i, n)
            let r = deleteContact(c["id"] as! String), when = now()
            record(c, r.0, r.0 ? "deleted \(when)" : "failed \(when): \(r.1)", r.1, deleted: r.0)
            if r.0 { markDeletedInExport(c["id"] as! String, when) }
        }
    }
    // Messages accepts a text before it's delivered. A few seconds later, check Messages for texts from this batch that failed.
    if sending && !sentTo.isEmpty {
        Thread.sleep(forTimeInterval: Double(ProcessInfo.processInfo.environment["TRIAGE_DELIVERY_WAIT"] ?? "") ?? 10)
        let batch = Set(sentTo.values.map { $0["id"] as! String })
        let undelivered = checkDelivery().filter { batch.contains($0) }
        for id in undelivered { o += "FAIL \(cardIndex()[id]?["name"] as? String ?? id) not delivered\n" }
        if !undelivered.isEmpty { okCount -= undelivered.count; failReasons["not delivered (see Not delivered below)", default: 0] += undelivered.count }
    }
    lastApplyLog = o + (stopped() && notDone > 0 ? "\nStopped. \(notDone) not done." : "\nDone.")
    o.split(separator: "\n").forEach { diag("\(what): \($0)") }
    // The screen gets counts only: how many went, how many didn't and why (the names are in the decisions file).
    var out = retry ? "Resent \(okCount) of \(n) as SMS." : sending ? "Sent \(okCount) of \(n)." : "Deleted \(okCount) of \(n)\(savedTo.isEmpty ? "" : " (saved first to \(savedTo))")."
    if blocked { out += "\n" + MESSAGES_NOT_ALLOWED }
    if noNumber > 0 { failReasons["no phone number", default: 0] += noNumber }
    let failed = failReasons.filter { $0.value > 0 }
    if !failed.isEmpty { out += "\n" + failed.sorted { $0.value > $1.value }.map { "\($0.value) didn't \(sending ? "send" : "delete"): \($0.key)" }.joined(separator: "\n") }
    if stopped() && notDone > 0 { out += "\nStopped. \(notDone) not done." }
    return out
}

/// Saves the changed fields. Tries the exact stored record first, then the linked (unified) card, because Contacts can refuse
/// one and accept the other. On failure it explains in plain words (the full error goes to the system log).
func editContact(_ id: String, _ ch: J) -> (Bool, String) {
    func change(_ c: CNMutableContact) {
        if let v = ch["first_name"] as? String { c.givenName = v }
        if let v = ch["last_name"] as? String { c.familyName = v }
        if let v = ch["org"] as? String { c.organizationName = v }
        if let ps = ch["phones"] as? [String] {
            let old = c.phoneNumbers.map(\.label)
            c.phoneNumbers = ps.enumerated().map { i, n in CNLabeledValue(label: i < old.count ? old[i] : CNLabelPhoneNumberMobile, value: CNPhoneNumber(stringValue: n)) }
        }
        if let es = ch["emails"] as? [String] {
            let old = c.emailAddresses.map(\.label)
            c.emailAddresses = es.enumerated().map { i, e in CNLabeledValue(label: i < old.count ? old[i] : CNLabelHome, value: e as NSString) }
        }
    }
    var errors: [NSError] = []
    for unified in [false, true] where ENV["TRIAGE_FORCE_SCRIPT_EDIT"] == nil {
        do {
            var found: CNContact?
            if unified { found = try store.unifiedContact(withIdentifier: id, keysToFetch: fetchKeys) }
            else {
                let req = CNContactFetchRequest(keysToFetch: fetchKeys); req.unifyResults = false
                req.predicate = CNContact.predicateForContacts(withIdentifiers: [id])
                try store.enumerateContacts(with: req) { c, stop in found = c; stop.pointee = true }
            }
            guard let f = found else { return (false, "This contact isn't in Contacts anymore.") }
            let c = f.mutableCopy() as! CNMutableContact
            change(c)
            let r = CNSaveRequest(); r.update(c); try store.execute(r)
            return (true, "")
        } catch { errors.append(error as NSError) }
    }
    // Some records trip a bug in the Contacts database (error 134092) that the Contacts app itself works around,
    // so ask the Contacts app to make the change (macOS asks once to let Closer Circle control Contacts).
    if errors.isEmpty || errors.contains(where: { $0.code == 134092 }) {
        let r = editViaContactsApp(id, ch)
        if r.0 { return (true, "") }
        if r.2 == NOT_ALLOWED { return (false, "Contacts wouldn't save this card directly, and Closer Circle isn't allowed to ask the Contacts app (System Settings › Privacy & Security › Automation). You can edit it in the Contacts app.") }
        errors.append(NSError(domain: "AppleScript", code: r.2, userInfo: [NSLocalizedDescriptionKey: r.1]))
    }
    let account = (try? store.containers(matching: CNContainer.predicateForContainerOfContact(withIdentifier: id)).first?.name) ?? nil
    errors.forEach { diag("edit \(id) failed: \($0)") }
    let code = errors.last.map { "\($0.code)" } ?? "?"
    if errors.contains(where: { $0.code == 134092 }) {
        return (false, "Contacts couldn't save this card because its entry in the Contacts database is damaged (error 134092). Try editing it in the Contacts app.")
    }
    return (false, "Contacts wouldn't save changes to this card\(account.map { " (in your \($0) account)" } ?? "") (error \(code)). You can edit it in the Contacts app.")
}

/// The same edit through the Contacts app (AppleScript), like triage.py does. Values are quoted, never pasted raw.
func editViaContactsApp(_ id: String, _ ch: J) -> (Bool, String, Int) {
    var l = ["tell application \"Contacts\"", "set p to person id \(appleScriptString(id))"]
    for (k, prop) in [("first_name", "first name"), ("last_name", "last name"), ("org", "organization")] {
        if let v = ch[k] as? String { l.append("set \(prop) of p to \(appleScriptString(v))") }
    }
    for (k, cls, def) in [("phones", "phone", "mobile"), ("emails", "email", "home")] {
        guard let vs = ch[k] as? [String] else { continue }
        l += ["set old to label of every \(cls) of p", "delete every \(cls) of p"]
        for (i, v) in vs.enumerated() {
            l += ["if (count of old) >= \(i + 1) then", "set l to item \(i + 1) of old", "else", "set l to \"\(def)\"", "end if",
                  "make new \(cls) at end of \(cls)s of p with properties {label:l, value:\(appleScriptString(v))}"]
        }
    }
    l += ["save", "end tell"]
    var err: NSDictionary?, ok = false
    let run = { ok = NSAppleScript(source: l.joined(separator: "\n"))?.executeAndReturnError(&err) != nil }
    if Thread.isMainThread { run() } else { DispatchQueue.main.sync(execute: run) }
    return (ok, err?[NSAppleScript.errorMessage] as? String ?? "", err?[NSAppleScript.errorNumber] as? Int ?? 0)
}

func updateCard(_ c: inout J, _ ch: J) {
    for k in ["first_name", "last_name", "org"] { if let v = ch[k] { c[k] = v } }
    if let ps = ch["phones"] as? [String] {
        let old = (c["phones"] as? [J] ?? []).map { $0["label"] as? String ?? "" }
        c["phones"] = ps.enumerated().map { i, n in ["number": n, "label": i < old.count ? old[i] : "mobile"] }
        if (c["to"] as? J)?["service"] as? String ?? "auto" == "auto" {
            if let n = ps.first { let d = n.filter { $0.isASCII && $0.isNumber }
                c["to"] = d.isEmpty ? NSNull() : ["handle": n.hasPrefix("+") ? "+" + d : (d.count == 10 ? "+1" + d : "+" + d), "service": "auto"] }
            else { c["to"] = NSNull() }
        }
    }
    if let es = ch["emails"] { c["emails"] = es }
    let name = [c["first_name"] as? String ?? "", c["last_name"] as? String ?? ""].filter { !$0.isEmpty }.joined(separator: " ")
    c["name"] = !name.isEmpty ? name : ((c["org"] as? String).flatMap { $0.isEmpty ? nil : $0 } ?? c["name"]!)
}

// MARK: - the page, served from triage://app/ inside the window

let scanned = DispatchSemaphore(value: 0)
var scanError: String?

final class Scheme: NSObject, WKURLSchemeHandler {
    weak var window: NSWindow?
    var stopped = Set<ObjectIdentifier>()
    func webView(_ webView: WKWebView, start task: WKURLSchemeTask) {
        let req = task.request, p = req.url?.path ?? "/"
        var bodyData = req.httpBody ?? Data()
        if bodyData.isEmpty, let s = req.httpBodyStream {
            s.open(); var buf = [UInt8](repeating: 0, count: 65536)
            while s.hasBytesAvailable { let n = s.read(&buf, maxLength: buf.count); if n <= 0 { break }; bodyData.append(buf, count: n) }
            s.close()
        }
        let b = ((try? JSONSerialization.jsonObject(with: bodyData)) as? J) ?? [:]
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            guard let self else { return }
            let (data, type, code) = self.handle(p, req.httpMethod ?? "GET", b)
            if p.hasPrefix("/api/merge") || p.hasPrefix("/api/confirm") || p == "/api/apply" || code >= 400 {   // system log only (Console.app), for diagnosis
                diag("\(req.httpMethod ?? "GET") \(p) -> \(code) \(code >= 400 ? String(decoding: data.prefix(300), as: UTF8.self) : "")")
            }
            DispatchQueue.main.async {
                guard !self.stopped.contains(ObjectIdentifier(task)) else { return }
                let r = HTTPURLResponse(url: req.url!, statusCode: code, httpVersion: "HTTP/1.1",
                                        headerFields: ["Content-Type": type + "; charset=utf-8", "Cache-Control": "no-store"])!
                task.didReceive(r); task.didReceive(data); task.didFinish()
            }
        }
    }
    func webView(_ webView: WKWebView, stop task: WKURLSchemeTask) { stopped.insert(ObjectIdentifier(task)) }

    func handle(_ p: String, _ method: String, _ b: J) -> (Data, String, Int) {
        if p == "/" || p == "/index.html" {
            let html = (try? String(contentsOf: Bundle.main.url(forResource: "index", withExtension: "html")!, encoding: .utf8)) ?? ""
            return (Data(html.replacingOccurrences(of: "<body>", with: "<body data-runner data-app>", options: [], range: html.range(of: "<body>")).utf8), "text/html", 200)
        }
        if p.hasPrefix("/api/") { scanned.wait(); scanned.signal() }
        if let e = scanError, p.hasPrefix("/api/") { return (json(["error": e]), "application/json", 500) }
        lock.lock(); defer { lock.unlock() }
        switch (method, p) {
        case ("GET", "/api/cards"):
            var c = loadCards(); _ = loadDec()
            if decisionsUnreadable { c["decisionsError"] = "\((DECISIONS_CSV as NSString).lastPathComponent) isn't a decisions file anymore; fix or move it, then reopen the app." }
            return (json(c), "application/json", 200)
        case ("GET", "/api/decisions"): return (json(loadDec()), "application/json", 200)
        case ("GET", "/api/dry-run"):
            return (Data((planText(makePlan()) + "\nNothing has been sent or deleted.").utf8), "text/plain", 200)
        case ("GET", "/api/progress"):
            progressLock.lock(); defer { progressLock.unlock() }
            return (json(["running": applying, "text": progressText, "done": progressDone, "total": progressTotal]), "application/json", 200)
        case ("POST", "/api/open-settings"):
            let pane = ["fda": "Privacy_AllFiles", "contacts": "Privacy_Contacts", "automation": "Privacy_Automation"][b["pane"] as? String ?? ""] ?? "Privacy_AllFiles"
            DispatchQueue.main.async { NSWorkspace.shared.open(URL(string: "x-apple.systempreferences:com.apple.preference.security?\(pane)")!) }
            return (json(["ok": true]), "application/json", 200)
        case ("POST", "/api/export-deletes"):
            lock.unlock(); defer { lock.lock() }
            do { let (f, n) = try exportDeletes(); DispatchQueue.main.async { revealFile(f) }
                 return (Data("Saved \(n) contacts to delete in \((f as NSString).abbreviatingWithTildeInPath).".utf8), "text/plain", 200) }
            catch { return (Data("Couldn't save the file: \(error.localizedDescription)".utf8), "text/plain", 200) }
        case ("POST", "/api/log"):
            diag("page: \(b["msg"] as? String ?? "?")")
            return (json(["ok": true]), "application/json", 200)
        case ("GET", "/api/merges"):
            return (json(mergeProposals()), "application/json", 200)
        case ("POST", "/api/merge-skip"):
            let key = ((b["ids"] as? [String]) ?? []).sorted().joined(separator: "|")
            UserDefaults.standard.set((UserDefaults.standard.stringArray(forKey: "skippedMerges") ?? []) + [key], forKey: "skippedMerges")
            return (json(["ok": true]), "application/json", 200)
        case ("POST", "/api/merge"):
            let ids = (b["ids"] as? [String]) ?? []
            guard let p = mergeProposals().first(where: { $0["ids"] as? [String] == ids.sorted() }) else { return (json(["error": "That group changed; reload."]), "application/json", 409) }
            let decision = p["decision"] as? J
            lock.unlock(); defer { lock.lock() }
            do { let keep = try mergeContacts(ids); settleMerge(ids, keep: keep, decision: decision); return (json(["ok": true, "id": keep]), "application/json", 200) }
            catch { return (json(["error": (error as? NoAccess)?.message ?? error.localizedDescription]), "application/json", 500) }
        case ("POST", "/api/confirm-merge-all"):
            let n = b["count"] as? Int ?? 0
            var go = ENV["TRIAGE_AUTO_CONFIRM"] != nil && ENV["TRIAGE_FAKE_SEND"] != nil
            if !go { DispatchQueue.main.sync {
                let a = NSAlert(); a.alertStyle = .warning
                a.messageText = "Merge \(n) group\(n == 1 ? "" : "s")?"
                a.addButton(withTitle: "Merge")   // the default (Return); Cancel answers Escape
                a.addButton(withTitle: "Cancel").keyEquivalent = "\u{1b}"
                go = a.runModal() == .alertFirstButtonReturn
            } }
            diag("merge all (\(n) groups): \(go ? "confirmed" : "cancelled")")
            return (json(["ok": go]), "application/json", 200)
        case ("POST", "/api/apply"):
            lock.unlock(); defer { lock.lock() }
            let what = b["what"] as? String
            return (Data(applyPlan(what == "delete" ? "delete" : what == "retry" ? "retry" : "send").utf8), "text/plain", 200)
        case ("POST", "/api/decision"):
            var d = loadDec()
            guard let id = b["id"] as? String else { return (json(["error": "no id"]), "application/json", 400) }
            let a = b["action"] as? String
            if a == nil { d.removeValue(forKey: id) }
            else if ["delete", "keep", "message"].contains(a!) {
                var e: J = ["action": a!, "name": b["name"] as? String ?? "", "ts": Date().timeIntervalSince1970]
                let msg = (b["message"] as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
                if a == "message" { if msg.isEmpty { e["action"] = "keep" } else { e["message"] = msg } }
                d[id] = e
            } else { return (json(["error": "bad action"]), "application/json", 400) }
            if let e = saveDec(d) { return (json(["error": e]), "application/json", 500) }
            return (json(["decisions": d]), "application/json", 200)
        case ("POST", "/api/undo"):
            var d = loadDec()
            guard let cid = d.max(by: { (num(($0.value as? J)?["ts"]) ?? 0) < (num(($1.value as? J)?["ts"]) ?? 0) })?.key else { return (json(["decisions": d]), "application/json", 200) }
            d.removeValue(forKey: cid)
            if let e = saveDec(d) { return (json(["error": e]), "application/json", 500) }
            return (json(["undone": cid, "decisions": d]), "application/json", 200)
        case ("POST", "/api/edit"):
            var data = loadCards(); var cards = data["cards"] as? [J] ?? []
            guard let id = b["id"] as? String, let i = cards.firstIndex(where: { $0["id"] as? String == id }) else { return (json(["error": "no such card"]), "application/json", 404) }
            let ch = b["changes"] as? J ?? [:]
            let (ok, err) = editContact(id, ch)
            if !ok { return (json(["error": err]), "application/json", 500) }
            updateCard(&cards[i], ch); data["cards"] = cards; saveCards(data)
            return (json(["card": cards[i]]), "application/json", 200)
        default: return (json(["error": "not found"]), "application/json", 404)
        }
    }
}

// MARK: - app

/// Lets the menu bar handle ⌘= / ⌘- / ⌘0 / ⌘Z / ⌘F before the web page sees the keystroke.
final class WebView: WKWebView {
    /// A click on a button while the window is in the background presses it, instead of only bringing the window forward
    /// (Nathan's Send press at 17:34 only activated the window). Send, Delete and Merge all still ask before doing anything.
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
    override func performKeyEquivalent(with e: NSEvent) -> Bool {
        if NSApp.mainMenu?.performKeyEquivalent(with: e) == true { return true }
        return super.performKeyEquivalent(with: e)
    }
}

final class App: NSObject, NSApplicationDelegate, WKNavigationDelegate, WKUIDelegate, NSTextFieldDelegate {
    var window: NSWindow!
    var web: WKWebView!
    let scheme = Scheme()
    @objc func zoomIn(_ s: Any?) { setZoom(web.pageZoom * 1.15) }
    @objc func zoomOut(_ s: Any?) { setZoom(web.pageZoom / 1.15) }
    @objc func actualSize(_ s: Any?) { setZoom(1) }
    func setZoom(_ z: CGFloat) { web.pageZoom = min(3, max(0.5, z)); UserDefaults.standard.set(Double(web.pageZoom), forKey: "zoom") }
    // Settings: the default text, with {first name}, a live preview and a reset.
    var settings: NSWindow?, msgField: NSTextField!, preview: NSTextField!
    @objc func openSettings(_ s: Any?) {
        if let w = settings { w.makeKeyAndOrderFront(nil); return }
        let title = NSTextField(labelWithString: "Default text")
        title.font = .boldSystemFont(ofSize: NSFont.systemFontSize)
        msgField = NSTextField(string: DEFAULT_MESSAGE); msgField.placeholderString = BUILTIN_MESSAGE
        msgField.delegate = self; msgField.setAccessibilityLabel("Default text")
        preview = NSTextField(wrappingLabelWithString: ""); preview.textColor = .secondaryLabelColor
        let reset = NSButton(title: "Reset to Default", target: self, action: #selector(resetMessage(_:)))
        let stack = NSStackView(views: [title, msgField, preview, reset])
        stack.orientation = .vertical; stack.alignment = .leading; stack.spacing = 8
        stack.edgeInsets = NSEdgeInsets(top: 20, left: 20, bottom: 20, right: 20)
        msgField.widthAnchor.constraint(equalToConstant: 380).isActive = true
        preview.widthAnchor.constraint(equalToConstant: 380).isActive = true
        let w = NSWindow(contentRect: .zero, styleMask: [.titled, .closable], backing: .buffered, defer: false)
        w.title = "Settings"; w.contentView = stack; w.isReleasedWhenClosed = false; w.center()
        settings = w; updatePreview(); w.makeKeyAndOrderFront(nil)
    }
    func updatePreview() {
        let m = msgField.stringValue.trimmingCharacters(in: .whitespaces)
        preview.stringValue = m.isEmpty ? "" : "Preview: \u{201c}" + m.replacingOccurrences(of: "{first name}", with: "Ada", options: .caseInsensitive) + "\u{201d}"
    }
    func saveMessage(_ m: String) {
        if m == BUILTIN_MESSAGE { UserDefaults.standard.removeObject(forKey: "defaultMessage") } else { UserDefaults.standard.set(m, forKey: "defaultMessage") }
        lock.lock(); var d = loadCards(); d["message"] = m; saveCards(d); lock.unlock()
        let lit = String(data: try! JSONSerialization.data(withJSONObject: [m]), encoding: .utf8)!   // a JSON string literal for the page
        web.evaluateJavaScript("window.appSetDefault && appSetDefault(\(lit)[0])")
    }
    func controlTextDidChange(_ n: Notification) { updatePreview(); saveMessage(msgField.stringValue.trimmingCharacters(in: .whitespaces)) }
    @objc func resetMessage(_ s: Any?) { msgField.stringValue = BUILTIN_MESSAGE; updatePreview(); saveMessage(BUILTIN_MESSAGE) }

    @objc func showFiles(_ s: Any?) {   // the two plain-text files
        try? fm.createDirectory(atPath: FILES, withIntermediateDirectories: true)
        if fm.fileExists(atPath: DECISIONS_CSV) { revealFile(DECISIONS_CSV) } else { NSWorkspace.shared.open(URL(fileURLWithPath: FILES)) }
    }
    @objc func find(_ s: Any?) { web.evaluateJavaScript("window.appFind && appFind()") }
    @objc func undoAction(_ s: Any?) { web.evaluateJavaScript("window.appUndo && appUndo()") }
    @objc func help(_ s: Any?) { NSWorkspace.shared.open(URL(string: "https://koerschner.com/closer-circle/")!) }

    func applicationDidFinishLaunching(_ n: Notification) {
        buildMenu()
        let cfg = WKWebViewConfiguration()
        cfg.setURLSchemeHandler(scheme, forURLScheme: "triage")
        let web = WebView(frame: .zero, configuration: cfg)
        web.navigationDelegate = self; web.uiDelegate = self
        window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 1100, height: 820), styleMask: [.titled, .closable, .miniaturizable, .resizable], backing: .buffered, defer: false)
        window.title = "Closer Circle"; window.contentView = web; window.center(); window.setFrameAutosaveName("main")
        window.contentMinSize = NSSize(width: 520, height: 520); window.tabbingMode = .disallowed
        self.web = web; web.pageZoom = CGFloat(UserDefaults.standard.double(forKey: "zoom").nonZero ?? 1)
        scheme.window = window
        NSApp.activate(ignoringOtherApps: true)
        web.load(URLRequest(url: URL(string: "triage://app/")!))   // the page waits for the scan
        // Ask for Contacts first and show the window after, so the macOS permission prompt is never hidden behind it.
        requestContacts { granted in
            if !granted { self.denied(); return }
            self.window.makeKeyAndOrderFront(nil); NSApp.activate(ignoringOtherApps: true)
            DispatchQueue.global(qos: .userInitiated).async {
                do {
                    let cards = try scan()
                    let out: J = ["generated": ISO8601DateFormatter().string(from: Date()), "message": DEFAULT_MESSAGE, "history": historyAvailable, "cards": cards]
                    saveCards(out)
                    checkDelivery()
                } catch { scanError = "Couldn't read Contacts: \(error.localizedDescription)" }
                scanned.signal()
                DispatchQueue.main.async { if !historyAvailable { self.askFullDiskAccess() } }
            }
        }
    }

    func requestContacts(_ done: @escaping (Bool) -> Void) {
        let st = CNContactStore.authorizationStatus(for: .contacts)
        if st == .authorized || st.rawValue == 4 { done(true) }   // 4 = limited access, where the system offers it
        else if st == .notDetermined { store.requestAccess(for: .contacts) { ok, _ in DispatchQueue.main.async { done(ok) } } }
        else { done(false) }
    }

    func denied() {
        let a = NSAlert()
        a.messageText = "Closer Circle needs access to your contacts"
        a.addButton(withTitle: "Open Settings"); a.addButton(withTitle: "Quit")
        if a.runModal() == .alertFirstButtonReturn { NSWorkspace.shared.open(URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Contacts")!) }
        NSApp.terminate(nil)
    }

    func askFullDiskAccess() {
        let a = NSAlert()
        a.messageText = "Turn on message history?"
        a.addButton(withTitle: "Open Settings"); a.addButton(withTitle: "Not Now")
        if a.runModal() == .alertFirstButtonReturn { NSWorkspace.shared.open(URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_AllFiles")!) }
    }

    // Links (sms:, addressbook:, Facebook, Google, WhatsApp) open in their own apps, never inside the window.
    func webView(_ w: WKWebView, decidePolicyFor a: WKNavigationAction, decisionHandler: @escaping (WKNavigationActionPolicy) -> Void) {
        if let u = a.request.url, u.scheme != "triage" { NSWorkspace.shared.open(u); decisionHandler(.cancel); return }
        decisionHandler(.allow)
    }
    func webView(_ w: WKWebView, createWebViewWith c: WKWebViewConfiguration, for a: WKNavigationAction, windowFeatures: WKWindowFeatures) -> WKWebView? {
        if let u = a.request.url { NSWorkspace.shared.open(u) }
        return nil
    }
    func webView(_ w: WKWebView, runJavaScriptAlertPanelWithMessage m: String, initiatedByFrame f: WKFrameInfo, completionHandler: @escaping () -> Void) {
        let a = NSAlert(); a.messageText = m; a.runModal(); completionHandler()
    }
    func webView(_ w: WKWebView, runJavaScriptConfirmPanelWithMessage m: String, initiatedByFrame f: WKFrameInfo, completionHandler: @escaping (Bool) -> Void) {
        let a = NSAlert(); a.messageText = m; a.addButton(withTitle: "OK"); a.addButton(withTitle: "Cancel"); completionHandler(a.runModal() == .alertFirstButtonReturn)
    }
    func applicationShouldTerminateAfterLastWindowClosed(_ s: NSApplication) -> Bool { true }

    func buildMenu() {
        let main = NSMenu()
        let appItem = NSMenuItem(); main.addItem(appItem)
        let appMenu = NSMenu()
        appMenu.addItem(withTitle: "About Closer Circle", action: #selector(NSApplication.orderFrontStandardAboutPanel(_:)), keyEquivalent: "")
        appMenu.addItem(.separator())
        appMenu.addItem(withTitle: "Settings…", action: #selector(openSettings(_:)), keyEquivalent: ",").target = self
        appMenu.addItem(.separator())
        appMenu.addItem(withTitle: "Hide Closer Circle", action: #selector(NSApplication.hide(_:)), keyEquivalent: "h")
        appMenu.addItem(withTitle: "Hide Others", action: #selector(NSApplication.hideOtherApplications(_:)), keyEquivalent: "h").keyEquivalentModifierMask = [.command, .option]
        appMenu.addItem(withTitle: "Show All", action: #selector(NSApplication.unhideAllApplications(_:)), keyEquivalent: "")
        appMenu.addItem(.separator())
        appMenu.addItem(withTitle: "Quit Closer Circle", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
        appItem.submenu = appMenu
        let fileItem = NSMenuItem(); main.addItem(fileItem)
        let file = NSMenu(title: "File")
        file.addItem(withTitle: "Show Files in Finder", action: #selector(showFiles(_:)), keyEquivalent: "").target = self
        file.addItem(.separator())
        file.addItem(withTitle: "Close Window", action: #selector(NSWindow.performClose(_:)), keyEquivalent: "w")
        fileItem.submenu = file
        let editItem = NSMenuItem(); main.addItem(editItem)
        let edit = NSMenu(title: "Edit")
        edit.addItem(withTitle: "Undo", action: #selector(undoAction(_:)), keyEquivalent: "z").target = self
        edit.addItem(withTitle: "Redo", action: Selector(("redo:")), keyEquivalent: "Z")
        edit.addItem(.separator())
        edit.addItem(withTitle: "Cut", action: #selector(NSText.cut(_:)), keyEquivalent: "x")
        edit.addItem(withTitle: "Copy", action: #selector(NSText.copy(_:)), keyEquivalent: "c")
        edit.addItem(withTitle: "Paste", action: #selector(NSText.paste(_:)), keyEquivalent: "v")
        edit.addItem(withTitle: "Select All", action: #selector(NSText.selectAll(_:)), keyEquivalent: "a")
        edit.addItem(.separator())
        edit.addItem(withTitle: "Find…", action: #selector(find(_:)), keyEquivalent: "f").target = self
        editItem.submenu = edit
        let viewItem = NSMenuItem(); main.addItem(viewItem)
        let view = NSMenu(title: "View")
        view.addItem(withTitle: "Actual Size", action: #selector(actualSize(_:)), keyEquivalent: "0").target = self
        view.addItem(withTitle: "Zoom In", action: #selector(zoomIn(_:)), keyEquivalent: "=").target = self
        let zi2 = view.addItem(withTitle: "Zoom In", action: #selector(zoomIn(_:)), keyEquivalent: "+"); zi2.target = self; zi2.isHidden = true; zi2.allowsKeyEquivalentWhenHidden = true
        view.addItem(withTitle: "Zoom Out", action: #selector(zoomOut(_:)), keyEquivalent: "-").target = self
        view.addItem(.separator())
        view.addItem(withTitle: "Enter Full Screen", action: #selector(NSWindow.toggleFullScreen(_:)), keyEquivalent: "f").keyEquivalentModifierMask = [.command, .control]
        viewItem.submenu = view
        let winItem = NSMenuItem(); main.addItem(winItem)
        let win = NSMenu(title: "Window")
        win.addItem(withTitle: "Minimize", action: #selector(NSWindow.performMiniaturize(_:)), keyEquivalent: "m")
        win.addItem(withTitle: "Zoom", action: #selector(NSWindow.performZoom(_:)), keyEquivalent: "")
        winItem.submenu = win; NSApp.windowsMenu = win
        let helpItem = NSMenuItem(); main.addItem(helpItem)
        let helpMenu = NSMenu(title: "Help")
        helpMenu.addItem(withTitle: "Closer Circle Help", action: #selector(help(_:)), keyEquivalent: "?").target = self
        helpItem.submenu = helpMenu; NSApp.helpMenu = helpMenu
        NSApp.mainMenu = main
    }
}

// `CloserCircle --scan` (from Terminal): scan, print the counts and the decisions file, and exit. Used by tests.
if CommandLine.arguments.contains("--send-test") { print(sendTest()); exit(0) }
if CommandLine.arguments.contains("--version") {
    print("Closer Circle", Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "dev"); exit(0)
}
// `CloserCircle --self-test` (from Terminal): adds a throwaway contact, edits it and deletes it with the app's own code.
if CommandLine.arguments.contains("--self-test") {
    let n = CNMutableContact(); n.givenName = "zz self-test"; n.familyName = "closer circle"
    n.phoneNumbers = [CNLabeledValue(label: CNLabelPhoneNumberMobile, value: CNPhoneNumber(stringValue: "+1 408 555 0100"))]
    let add = CNSaveRequest(); add.add(n, toContainerWithIdentifier: nil)
    do { try store.execute(add) } catch { print("FAIL add:", error); exit(1) }
    var failed = false
    do {   // the folder from before the rename moves across once, and never over an existing one
        let t = NSTemporaryDirectory() + "cc-mig-\(getpid())", old = t + "/Contacts Triage", new = t + "/Closer Circle"
        try? fm.removeItem(atPath: t); try? fm.createDirectory(atPath: old, withIntermediateDirectories: true)
        try? "x".write(toFile: old + "/contact-decisions-20261229.csv", atomically: true, encoding: .utf8)
        let moved = migrateFolder(from: old, to: new)
        let ok1 = moved && fm.fileExists(atPath: new + "/contact-decisions-20261229.csv") && !fm.fileExists(atPath: old)
        try? fm.createDirectory(atPath: old, withIntermediateDirectories: true)
        let ok2 = !migrateFolder(from: old, to: new) && fm.fileExists(atPath: old)
        print((ok1 && ok2 ? "ok  " : "FAIL") + " old folder moves to the new name once, never over an existing one"); if !(ok1 && ok2) { failed = true }
        try? fm.removeItem(atPath: t)
    }
    func mkPlain(_ name: String) -> (String, String) {
        let c = CNMutableContact(); c.givenName = name; let r = CNSaveRequest()
        r.add(c, toContainerWithIdentifier: (try? store.containers(matching: nil))?.first { $0.type == .local }?.identifier); try? store.execute(r); return (c.identifier, name)
    }
    func check(_ name: String, _ r: (Bool, String)) { print(r.0 ? "ok  " : "FAIL", name, r.1); if !r.0 { failed = true } }
    check("edit names", editContact(n.identifier, ["first_name": "Zz Self-Test", "last_name": "Closer Circle"]))
    check("edit phones and emails", editContact(n.identifier, ["phones": ["+1-408-555-0101", "+1 408 555 0102"], "emails": ["zz@example.com"], "org": ""]))
    let back = try? store.unifiedContact(withIdentifier: n.identifier, keysToFetch: fetchKeys)
    check("saved values read back", (back?.givenName == "Zz Self-Test" && back?.phoneNumbers.count == 2 && back?.emailAddresses.first?.value == "zz@example.com", ""))
    check("missing contact explains", { let r = editContact("NOPE:ABPerson", ["first_name": "x"]); return (!r.0 && r.1.contains("isn't in Contacts"), r.1) }())
    if ENV["TRIAGE_FAKE_SEND"] != nil && ENV["TRIAGE_AUTO_CONFIRM"] != nil {
        // The decisions file and sending/deleting, with simulated sending: a text, the same person queued again, a stop
        // mid-batch, failures, the old-contacts file, then a real delete of this throwaway contact.
        func card(_ id: String, _ name: String, _ h: String) -> J { ["id": id, "name": name, "phones": [["number": h, "label": "mobile"]], "emails": [], "to": ["handle": h, "service": "auto"]] }
        let me = card(n.identifier, "Zz Self-Test", "+14085550101")
        let others = (1...3).map { card("FAKE\($0):ABPerson", "Fake \($0)", "+1408555011\($0)") }
        saveCards(["cards": [me] + others])
        func queue(_ id: String, _ a: String, _ m: String = "hello, \"friend\"\nsecond line") { var d = loadDec(); d[id] = ["action": a, "name": "x", "message": m, "ts": Date().timeIntervalSince1970]; saveDec(d) }
        queue(n.identifier, "message")
        let row = readCSV(DECISIONS_CSV).first { $0["Contact ID"] == n.identifier }
        check("the decisions file is written as you go", (row?["Next step"] == "text" && row?["Message"] == "hello, \"friend\"\nsecond line" && row?["Phone"] == "+14085550101", "\(row ?? [:])"))
        check("the decisions file reads back (resume)", ((loadDec()[n.identifier] as? J)?["message"] as? String == "hello, \"friend\"\nsecond line", ""))
        _ = applyPlan("send"); var out = lastApplyLog
        check("send messages", (out.contains("ok   Zz Self-Test"), out))
        check("sent is recorded in the decisions file", ((readCSV(DECISIONS_CSV).first { $0["Contact ID"] == n.identifier }?["Done"] ?? "").hasPrefix("sent "), ""))
        check("a sent text isn't sent twice", (applyPlan("send").contains("No texts left"), ""))
        queue(n.identifier, "message"); _ = applyPlan("send"); out = lastApplyLog
        check("queued again sends again", (out.contains("ok   Zz Self-Test"), ""))
        setenv("TRIAGE_FAKE_DELAY", "0.5", 1)
        for o in others { queue(o["id"] as! String, "message") }
        DispatchQueue.global().asyncAfter(deadline: .now() + 0.7) { progressLock.lock(); cancelApply = true; progressLock.unlock() }
        _ = applyPlan("send"); out = lastApplyLog
        check("stop mid-batch", (out.contains("Stopped. ") && out.contains("not done."), out))
        check("send again finishes the rest", (applyPlan("send").hasPrefix("Sent 1 of 1"), ""))
        setenv("TRIAGE_FAKE_DELAY", "0", 1)
        setenv("TRIAGE_FAKE_SEND", "fail", 1); queue(n.identifier, "message"); _ = applyPlan("send"); out = lastApplyLog
        check("no iMessage or SMS account explains", (out.contains("FAIL Zz Self-Test Messages has no iMessage or SMS account"), ""))
        check("a failure is recorded and stays queued", ((readCSV(DECISIONS_CSV).first { $0["Contact ID"] == n.identifier }?["Done"] ?? "").hasPrefix("failed") && !makePlan().sends.isEmpty, ""))
        setenv("TRIAGE_FAKE_SEND", "deny", 1); _ = applyPlan("send"); out = lastApplyLog
        check("not allowed to control Messages explains", (out.contains("isn't allowed to control Messages") && out.contains("Automation"), ""))
        setenv("TRIAGE_FAKE_SEND", "ok", 1)
        queue(n.identifier, "delete")
        do {
            let (f, c) = try exportDeletes()
            let r = readCSV(f).first { $0["Contact ID"] == n.identifier }
            check("export contacts to delete", (c == 1 && r?["Status"] == "to delete" && r?["First"] == "Zz Self-Test" && (r?["Emails"] ?? "").contains("zz@example.com"), "\(r ?? [:])"))
        } catch { check("export contacts to delete", (false, "\(error)")) }
        _ = applyPlan("delete"); out = lastApplyLog
        check("delete contacts", (out.contains("ok   Zz Self-Test") && out.contains("Saved 1 contacts"), out))
        queue(others[0]["id"] as! String, "message", "Hi {first name}!")
        _ = applyPlan("send"); let sentOut = lastApplyLog
        check("a leftover {first name} is filled in before sending", (sentOut.contains("(simulated): Hi Fake!"), sentOut))
        do {   // delivery check: a made-up Messages database where the text to Fake 2 failed
            let fake = FILES + "/../deliv.db"; var h: OpaquePointer?; sqlite3_open(fake, &h)
            let t = Int64((Date().timeIntervalSince1970 - APPLE + 1) * 1e9)
            sqlite3_exec(h, "create table handle (ROWID integer primary key, id text); create table message (ROWID integer primary key, handle_id integer, is_from_me integer, error integer, date integer); insert into handle values (1, '+14085550112'); insert into message values (1, 1, 1, 22, \(t));", nil, nil, nil); sqlite3_close(h)
            let keepDB = MESSAGES_DB; MESSAGES_DB = fake; setenv("TRIAGE_DELIVERY_WAIT", "0", 1)
            queue(others[1]["id"] as! String, "message", "hi"); let sum = applyPlan("send")
            MESSAGES_DB = keepDB
            check("an undelivered text is counted and recorded as not sent", (sum.hasPrefix("Sent 0 of 1") && sum.contains("not delivered") && ((loadDec()[others[1]["id"] as! String] as? J)?["done"] as? String ?? "").hasPrefix("not delivered ") && ((loadDec()[others[1]["id"] as! String] as? J)?["done"] as? String ?? "").contains("(Messages error 22)"), sum))
            check("a text not delivered leaves the send queue", (applyPlan("send").contains("No texts left"), ""))
            // a later message that got through (resent as SMS in Messages) turns it back into sent
            var h2: OpaquePointer?; sqlite3_open(fake, &h2)
            sqlite3_exec(h2, "insert into message values (2, 1, 1, 0, \(Int64((Date().timeIntervalSince1970 - APPLE + 2) * 1e9)));", nil, nil, nil); sqlite3_close(h2)
            MESSAGES_DB = fake; checkDelivery(); MESSAGES_DB = keepDB
            // "Resend as SMS": Fake 2 is not delivered; a retry goes out as SMS and is recorded
            var dr = loadDec(); if var e = dr[others[1]["id"] as! String] as? J { e["done"] = "not delivered \(now()) (Messages error 22)"; dr[others[1]["id"] as! String] = e }; saveDec(dr)
            check("not delivered texts are offered for SMS resend", (makePlan().retries.count == 1, ""))
            let rsum = applyPlan("retry"); let rlog = lastApplyLog
            check("resend as SMS sends by SMS and records it", (rsum.hasPrefix("Resent 1 of 1 as SMS") && rlog.contains("via SMS (simulated)") && ((loadDec()[others[1]["id"] as! String] as? J)?["done"] as? String ?? "").hasPrefix("sent "), rsum + " | " + rlog))
            check("nothing left to resend after", (applyPlan("retry").contains("Nothing to resend"), ""))
            var d3 = loadDec(); if var e = d3[others[1]["id"] as! String] as? J { e["done"] = "not delivered 2026-12-30 12:00:00 (Messages error 22)"; d3[others[1]["id"] as! String] = e }; saveDec(d3)
            MESSAGES_DB = fake; checkDelivery(); MESSAGES_DB = keepDB
            check("a later delivered resend counts as sent", (((loadDec()[others[1]["id"] as! String] as? J)?["done"] as? String ?? "").contains("delivered later"), ""))
        }
        check("deleted contact stays in the export, marked deleted", ((readCSV(DELETES_CSV).first { $0["Contact ID"] == n.identifier }?["Status"] ?? "").hasPrefix("deleted "), ""))
        check("deleted is recorded in the decisions file", ((readCSV(DECISIONS_CSV).first { $0["Contact ID"] == n.identifier }?["Done"] ?? "").hasPrefix("deleted "), ""))
        check("deleted card leaves the list", (!((loadCards()["cards"] as? [J]) ?? []).contains { $0["id"] as? String == n.identifier }, ""))
        let names = (try? fm.contentsOfDirectory(atPath: FILES)) ?? []
        check("only two files", (names.count == 2 && names.contains { $0.hasPrefix("contact-decisions-") } && names.contains { $0.hasPrefix("old-contacts-") }, ((try? fm.contentsOfDirectory(atPath: FILES)) ?? []).joined(separator: ", ")))
        // Duplicates: two throwaway cards for one person (same number, different emails and details).
        if ENV["TRIAGE_TEST_NO_NOTES"] != nil {
            func add(_ first: String, _ last: String, _ phone: String, _ email: String, org: String = "") -> String {
                let c = CNMutableContact(); c.givenName = first; c.familyName = last; c.organizationName = org
                c.phoneNumbers = [CNLabeledValue(label: CNLabelPhoneNumberMobile, value: CNPhoneNumber(stringValue: phone))]
                c.emailAddresses = [CNLabeledValue(label: CNLabelHome, value: email as NSString)]
                let r = CNSaveRequest(); r.add(c, toContainerWithIdentifier: nil); try? store.execute(r); return c.identifier
            }
            let a1 = add("Zz Dup", "Test", "+1 408 555 0131", "dup1@example.com"), a2 = add("Zz", "", "(408) 555-0131", "dup2@example.com", org: "Dup Co")
            func cardOf(_ id: String, _ name: String, _ phone: String, _ email: String) -> J { ["id": id, "name": name, "phones": [["number": phone, "label": "mobile"]], "emails": [email]] }
            saveCards(["cards": [cardOf(a1, "Zz Dup Test", "+1 408 555 0131", "dup1@example.com"), cardOf(a2, "Zz", "(408) 555-0131", "dup2@example.com"), me]])
            queue(a1, "keep"); queue(a2, "delete")
            var props = mergeProposals()
            check("duplicates are proposed", (props.count == 1 && (props[0]["ids"] as? [String])?.count == 2, "\(props.count) groups"))
            check("disagreeing decisions leave the merged card undecided", (props.first?["decision"] is NSNull, ""))
            queue(a1, "keep"); var dd = loadDec(); dd.removeValue(forKey: a2); saveDec(dd)
            check("an undecided card doesn't block a keep", (((mergeProposals().first?["decision"] as? J)?["action"] as? String) == "keep", ""))
            queue(a1, "delete")
            check("a delete never carries over an undecided card", (mergeProposals().first?["decision"] is NSNull, ""))
            queue(a2, "keep"); props = mergeProposals()
            queue(a1, "keep")
            props = mergeProposals()
            check("matching decisions carry over", ((props.first?["decision"] as? J)?["action"] as? String == "keep", ""))
            let merged = (props.first?["merged"] as? J) ?? [:]
            check("merged preview joins everything", ((merged["phones"] as? [String])?.count == 1 && (merged["emails"] as? [String])?.count == 2 && merged["name"] as? String == "Zz Dup Test", "\(merged)"))
            do {
                let ids = props[0]["ids"] as! [String], keep = try mergeContacts(ids)
                settleMerge(ids, keep: keep, decision: props[0]["decision"] as? J)
                let c = try store.unifiedContact(withIdentifier: keep, keysToFetch: [CNContactEmailAddressesKey, CNContactPhoneNumbersKey, CNContactOrganizationNameKey, CNContactGivenNameKey, CNContactFamilyNameKey].map { $0 as CNKeyDescriptor })
                let gone = (try? store.unifiedContact(withIdentifier: ids.first { $0 != keep }!, keysToFetch: [CNContactIdentifierKey as CNKeyDescriptor])) == nil
                check("merge keeps every detail", (c.emailAddresses.count == 2 && c.phoneNumbers.count == 1 && c.organizationName == "Dup Co" && c.familyName == "Test", ""))
                check("merge leaves one contact", (gone, ""))
                let d = loadDec()
                check("merge leaves one decision", (d[keep] as? J)?["action"] as? String == "keep" && ids.allSatisfy { d[$0] == nil } ? (true, "") : (false, "\(ids.map { d[$0] != nil })"))
                let cs = (loadCards()["cards"] as? [J]) ?? []
                check("merged card replaces both", (cs.contains { $0["id"] as? String == keep } && !cs.contains { ids.contains($0["id"] as! String) }, ""))
                _ = deleteContact(keep)
            } catch { check("merge", (false, "\(error)")); _ = deleteContact(a1); _ = deleteContact(a2) }
            saveCards(["cards": [me] + others])

            // Adversarial merge cases. Throwaway cards go in "On My Mac" where it exists, so nothing syncs.
            let local = (try? store.containers(matching: nil))?.first { $0.type == .local }?.identifier
            func mk(_ first: String, _ last: String, phones: [String], emails: [String], org: String = "", inContainer: String? = local) -> String {
                let c = CNMutableContact(); c.givenName = first; c.familyName = last; c.organizationName = org
                c.phoneNumbers = phones.map { CNLabeledValue(label: CNLabelPhoneNumberMobile, value: CNPhoneNumber(stringValue: $0)) }
                c.emailAddresses = emails.map { CNLabeledValue(label: CNLabelWork, value: $0 as NSString) }
                c.postalAddresses = [CNLabeledValue(label: CNLabelHome, value: { let a = CNMutablePostalAddress(); a.street = "1 \(first) St"; a.city = "Austin"; return a }())]
                let r = CNSaveRequest(); r.add(c, toContainerWithIdentifier: inContainer); try? store.execute(r); return c.identifier
            }
            func exists(_ id: String) -> Bool { (try? store.unifiedContact(withIdentifier: id, keysToFetch: [CNContactIdentifierKey as CNKeyDescriptor])) != nil }
            func full(_ id: String) -> CNContact? { try? store.unifiedContact(withIdentifier: id, keysToFetch: [CNContactPhoneNumbersKey, CNContactEmailAddressesKey, CNContactPostalAddressesKey, CNContactOrganizationNameKey].map { $0 as CNKeyDescriptor }) }
            // forced failures at each step leave the originals exactly as they were
            for step in ["add", "note", "delete"] {
                let x = mk("Zz Fail\(step)", "Test", phones: ["+1 408 555 0141"], emails: ["f1@example.com"]), y = mk("Zz Fail\(step)", "Test", phones: ["+1 408 555 0142"], emails: ["f2@example.com"])
                setenv("TRIAGE_FAKE_MERGE_FAIL", step, 1)
                var threw = ""; do { _ = try mergeContacts([x, y]) } catch { threw = (error as? NoAccess)?.message ?? "\(error)" }
                unsetenv("TRIAGE_FAKE_MERGE_FAIL")
                let leftovers = ((try? store.unifiedContacts(matching: CNContact.predicateForContacts(matchingName: "Zz Fail\(step)"), keysToFetch: [CNContactIdentifierKey as CNKeyDescriptor])) ?? []).count
                check("merge failing at '\(step)' changes nothing", (!threw.isEmpty && threw.contains("Zz Fail\(step) Test") && exists(x) && exists(y) && leftovers == 2 && full(x)?.phoneNumbers.count == 1, threw))
                _ = deleteContact(x); _ = deleteContact(y)
            }
            // a group of three, with everything kept
            let t1 = mk("Zz Three", "Test", phones: ["+1 408 555 0151"], emails: ["t1@example.com"]), t2 = mk("Zz Three", "Test", phones: ["+1 408 555 0152", "(408) 555-0151"], emails: ["T1@example.com"], org: "Three Inc"), t3 = mk("Zz Three", "", phones: ["+1 408 555 0153"], emails: ["t3@example.com"])
            saveCards(["cards": [t1, t2, t3].map { ["id": $0, "name": "Zz Three Test", "phones": [], "emails": []] as J }])
            let g3 = mergeGroups(loadCards()["cards"] as! [J])
            check("a group of three is one proposal", (g3.count == 1 && g3[0].count == 3, "\(g3.map { $0.count })"))
            let numbered = (1...3).map { ["id": "NUM\($0):ABPerson", "name": "Zz Room \($0)0\($0)", "phones": [], "emails": []] as J }
            check("names that differ only by a number aren't duplicates", (mergeGroups(numbered).isEmpty, ""))
            do { let k = try mergeContacts([t1, t2, t3]); let c = full(k)
                 check("three cards merge with nothing dropped", (c?.phoneNumbers.count == 3 && c?.emailAddresses.count == 2 && c?.postalAddresses.count == 1 && c?.organizationName == "Three Inc" && ![t1, t2, t3].contains(where: exists), "\(c?.phoneNumbers.count ?? -1) phones, \(c?.emailAddresses.count ?? -1) emails, \(c?.postalAddresses.count ?? -1) addresses"))
                 _ = deleteContact(k)
            } catch { check("three cards merge with nothing dropped", (false, "\(error)")) }
            // cards in two different accounts (iCloud and On My Mac): the merged card goes to the fuller card's account
            if local != nil {
                let a = mk("Zz Cross", "Account", phones: ["+1 408 555 0161", "+1 408 555 0162"], emails: ["c1@example.com"], inContainer: nil), b = mk("Zz Cross", "Account", phones: ["+1 408 555 0161"], emails: ["c2@example.com"])
                do { let k = try mergeContacts([a, b]); let c = full(k)
                     let cont = (try? store.containers(matching: CNContainer.predicateForContainerOfContact(withIdentifier: k)).first?.type) ?? nil
                     check("cards from two accounts merge", (c?.phoneNumbers.count == 2 && c?.emailAddresses.count == 2 && !exists(a) && !exists(b) && cont != .local, ""))
                     _ = deleteContact(k)
                } catch { check("cards from two accounts merge", (false, "\(error)")); _ = deleteContact(a); _ = deleteContact(b) }
            }
            // a card that disappears while the merge page is open
            let g1 = mk("Zz Gone", "Test", phones: ["+1 408 555 0171"], emails: []), g2 = mk("Zz Gone", "Test", phones: ["+1 408 555 0171"], emails: [])
            _ = deleteContact(g2)
            var gm = ""; do { _ = try mergeContacts([g1, g2]) } catch { gm = (error as? NoAccess)?.message ?? "" }
            check("a card deleted meanwhile stops the merge", (gm.contains("changed") && exists(g1), gm))
            _ = deleteContact(g1)
        }
        // decisions file: odd text, a file that isn't a decisions file, a read-only file
        do {
            let odd = "Zoë 李 \"quoted\", with comma\nnew line 🎉"
            saveCards(["cards": [["id": "ODD:ABPerson", "name": odd, "phones": [["number": "+14085550181", "label": "mobile"]], "emails": [], "to": ["handle": "+14085550181", "service": "auto"]] as J]])
            var d = loadDec(); d["ODD:ABPerson"] = ["action": "message", "name": odd, "message": odd, "ts": Date().timeIntervalSince1970]; saveDec(d)
            let back = loadDec()["ODD:ABPerson"] as? J
            check("names and messages with commas, quotes, newlines, emoji and Chinese survive", (back?["name"] as? String == odd && back?["message"] as? String == odd, ""))
            let saved = try String(contentsOfFile: DECISIONS_CSV, encoding: .utf8)
            try "this is not a decisions file\n".write(toFile: DECISIONS_CSV, atomically: true, encoding: .utf8)
            _ = loadDec(); let e1 = saveDec(["X:ABPerson": ["action": "keep", "name": "x", "ts": 1.0]])
            check("a file that isn't a decisions file is never overwritten", (e1 != nil && (try? String(contentsOfFile: DECISIONS_CSV, encoding: .utf8)) == "this is not a decisions file\n", e1 ?? ""))
            try saved.write(toFile: DECISIONS_CSV, atomically: true, encoding: .utf8)
            try fm.setAttributes([.posixPermissions: 0o444], ofItemAtPath: DECISIONS_CSV)
            try fm.setAttributes([.posixPermissions: 0o555], ofItemAtPath: FILES)
            _ = loadDec(); let e2 = saveDec(loadDec())
            try fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: FILES)
            try fm.setAttributes([.posixPermissions: 0o644], ofItemAtPath: DECISIONS_CSV)
            check("a read-only decisions file reports that it can't save", (e2 != nil, e2 ?? "saved anyway"))
            // a text for someone with no number is a failure, not a silent keep
            saveCards(["cards": [["id": "NONUM:ABPerson", "name": "Zz No Number", "phones": [], "emails": [], "to": NSNull()] as J]])
            var d2 = loadDec(); d2["NONUM:ABPerson"] = ["action": "message", "name": "Zz No Number", "message": "hi", "ts": Date().timeIntervalSince1970]; saveDec(d2)
            let summary2 = applyPlan("send"); let out2 = lastApplyLog
            check("a text with no number is counted as not sent", (summary2.contains("no phone number") && !summary2.contains("Zz No Number"), summary2))
            check("a text with no number is recorded as failed", (out2.contains("FAIL Zz No Number no phone number") && ((loadDec()["NONUM:ABPerson"] as? J)?["done"] as? String ?? "").contains("no phone number"), out2))
        } catch { check("decisions file cases", (false, "\(error)")) }
        // a delete that fails partway: recorded, the rest carry on
        do {
            let a = mkPlain("Zz DelA"), b = mkPlain("Zz DelB")
            saveCards(["cards": [a, b].map { ["id": $0.0, "name": $0.1, "phones": [], "emails": []] as J }])
            var d = loadDec(); for (id, nm) in [a, b] { d[id] = ["action": "delete", "name": nm, "ts": Date().timeIntervalSince1970] }; saveDec(d)
            setenv("TRIAGE_FAKE_DELETE", "fail", 1); let summaryD = applyPlan("delete"); let o = lastApplyLog; unsetenv("TRIAGE_FAKE_DELETE")
            check("the screen shows counts, not names", (summaryD.hasPrefix("Deleted 0 of 2") && summaryD.contains("2 didn't delete: simulated failure") && !summaryD.contains("Zz DelA"), summaryD))
            check("failed deletes are recorded and nothing is lost", (o.contains("FAIL Zz DelA") && o.contains("FAIL Zz DelB") && ((loadDec()[a.0] as? J)?["done"] as? String ?? "").hasPrefix("failed") && readCSV(DELETES_CSV).contains { $0["Contact ID"] == a.0 && $0["Status"] == "to delete" }, ""))
            _ = applyPlan("delete"); let o2 = lastApplyLog
            check("delete again finishes", (o2.contains("ok   Zz DelA") && o2.contains("ok   Zz DelB"), o2))
        }
    } else { check("delete", deleteContact(n.identifier)) }
    exit(failed ? 1 : 0)
}
if CommandLine.arguments.contains("--scan") {
    do {
        let cards = try scan()
        saveCards(["generated": ISO8601DateFormatter().string(from: Date()), "message": DEFAULT_MESSAGE, "history": historyAvailable, "cards": cards])
        print("\(cards.count) contacts\(historyAvailable ? "" : " (no message history)")")
        let d = loadDec(), ids = Set(cards.map { $0["id"] as! String })
        print("\(DECISIONS_CSV): \(d.count) decisions, \(d.keys.filter { ids.contains($0) }.count) match a contact on this Mac")
        print(planText(makePlan()), terminator: "")
        exit(0)
    } catch { print("Couldn't read Contacts: \(error)"); exit(1) }
}

extension Double { var nonZero: Double? { self == 0 ? nil : self } }

let app = NSApplication.shared
let delegate = App()
app.delegate = delegate
app.setActivationPolicy(.regular)
app.run()
