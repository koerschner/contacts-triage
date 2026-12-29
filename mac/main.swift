// Contacts Triage.app: the Mac app version of triage.py. It shows the same page (index.html) in a window, reads
// Contacts through Apple's Contacts framework (so macOS asks for Contacts permission), reads Messages, WhatsApp and
// call history read-only when it has Full Disk Access, and only sends or deletes after a native confirmation.
// Decisions live in ~/Library/Application Support/Contacts Triage/ in the same format as triage.py.
import Cocoa
import Contacts
import SQLite3
import WebKit

let APPLE = 978307200.0
let YEAR = 365.25 * 86400
let fm = FileManager.default
let HOME = NSHomeDirectory()
let STATE = ProcessInfo.processInfo.environment["TRIAGE_DIR"] ?? HOME + "/Library/Application Support/Contacts Triage"
let BUILTIN_MESSAGE = "Happy holidays, {first name}!"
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
func readJSON(_ path: String) -> J? {
    guard let d = fm.contents(atPath: path) else { return nil }
    return (try? JSONSerialization.jsonObject(with: d)) as? J
}
func path(_ name: String) -> String { STATE + "/" + name }
func writeAtomic(_ data: Data, _ p: String) { try? data.write(to: URL(fileURLWithPath: p), options: .atomic) }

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
var MESSAGES_DB = ProcessInfo.processInfo.environment["TRIAGE_MESSAGES_DB"] ?? HOME + "/Library/Messages/chat.db"
var WHATSAPP_DB = ProcessInfo.processInfo.environment["TRIAGE_WHATSAPP_DB"] ?? HOME + "/Library/Group Containers/group.net.whatsapp.WhatsApp.shared/ChatStorage.sqlite"
/// Whether this Mac lets the app read Messages (Full Disk Access). A missing database counts as readable.
func canReadMessages() -> Bool {
    guard fm.fileExists(atPath: MESSAGES_DB) else { return true }
    return (try? DB(MESSAGES_DB).rows("select 1 from message limit 1")) != nil
}

func scan() throws -> [J] {
    var people: [J] = []
    let req = CNContactFetchRequest(keysToFetch: fetchKeys)
    req.unifyResults = false   // one card per stored record, so a delete removes exactly that record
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

    let now = Date().timeIntervalSince1970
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
        let age = last.map { (now - $0.0) / YEAR }
        let anyReply = t.values.contains { ($0["received"] as! Int) > 0 } || !cl.isEmpty
        var cls: String
        if let a = age { cls = a < 0.5 ? "live" : a < 2 ? "warm" : a < 5 ? "stale" : "dead" }
        else { cls = (groupLast[id].map { (now - $0) / YEAR < 2 } ?? false) ? "stale" : "dead" }
        let total = t.values.reduce(0) { $0 + ($1["count"] as! Int) }
        if (cls == "live" || cls == "warm") && !anyReply && total <= 3 { cls = "stale" }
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
        c["cls"] = historyAvailable ? cls : NSNull(); c["kind"] = (c["company"] as! Bool) ? "business" : "person"; c["summary"] = s; c["to"] = to ?? NSNull()
        c["last"] = last.map { ["ts": $0.0, "channel": $0.1] } ?? NSNull()
        c["threads"] = t
        c["calls"] = cl.last.map { lc in ["count": cl.count, "last": iso(lc.0)!, "outgoing": lc.2, "minutes": (lc.1 / 6).rounded() / 10] } ?? NSNull()
        cards.append(c)
    }
    let order = ["live": 0, "warm": 1, "stale": 2, "dead": 3]
    func lastTs(_ c: J) -> Double { ((c["last"] as? J)?["ts"] as? Double) ?? 0 }
    func rank(_ c: J) -> Int { order[c["cls"] as? String ?? ""] ?? 4 }
    cards.sort {
        let a = (rank($0), -lastTs($0)), b = (rank($1), -lastTs($1))
        if a != b { return a < b }
        return ($0["name"] as! String).lowercased() < ($1["name"] as! String).lowercased()
    }
    return cards
}

// MARK: - decisions, plan and apply (same files and rules as triage.py)

let lock = NSLock()
func loadDec() -> J { readJSON(path("decisions.json")) ?? [:] }
func saveDec(_ d: J) { writeAtomic((try? JSONSerialization.data(withJSONObject: d, options: [.prettyPrinted])) ?? Data(), path("decisions.json")) }
func loadCards() -> J { readJSON(path("cards.json")) ?? ["cards": []] }

struct Plan { var sends: [(J, String)] = [], deletes: [J] = [], keeps: [J] = [], total = 0, decided = 0
    var phrase: String { "SEND \(sends.count) DELETE \(deletes.count)" } }

func makePlan() -> Plan {
    let cards = Dictionary(((loadCards()["cards"] as? [J]) ?? []).map { ($0["id"] as! String, $0) }, uniquingKeysWith: { a, _ in a })
    let dec = loadDec()
    var p = Plan(); p.total = cards.count; p.decided = dec.count
    var seen = Set<String>()
    let items = dec.compactMap { k, v -> (String, J)? in (v as? J).map { (k, $0) } }.sorted { (num($0.1["ts"]) ?? 0) < (num($1.1["ts"]) ?? 0) }
    for (cid, d) in items {
        guard let c = cards[cid] else { continue }
        let a = d["action"] as? String
        if a == "delete" { p.deletes.append(c) }
        else if a == "message", let to = c["to"] as? J, let h = to["handle"] as? String, !seen.contains(h) {
            seen.insert(h); p.sends.append((c, d["message"] as? String ?? ""))
        } else { p.keeps.append(c) }
    }
    return p
}

func pad(_ s: String, _ n: Int) -> String { s.count >= n ? prefix(s, n) : s + String(repeating: " ", count: n - s.count) }

func planText(_ p: Plan) -> String {
    var o = "PLAN  \(p.total) contacts: \(p.decided) decided, \(p.total - p.decided) not reviewed (left alone)\n\nSEND \(p.sends.count) messages\n"
    for (c, m) in p.sends { let to = c["to"] as! J; o += "  \(pad(c["name"] as! String, 30)) \(pad(to["handle"] as! String, 26)) \(pad(to["service"] as! String, 9)) \"\(m)\"\n" }
    o += "\nDELETE \(p.deletes.count) contacts\n"
    for c in p.deletes {
        let ph = (c["phones"] as! [J]).map { $0["number"] as! String }
        o += "  \(pad(c["name"] as! String, 30)) \((ph.isEmpty ? c["emails"] as! [String] : ph).joined(separator: ", "))\n"
    }
    o += "\nKEEP silently: \(p.keeps.count)\n"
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
        case "ok": return (true, "via \(service) (simulated)", 0)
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

let BACKUP_ROOT = ENV["TRIAGE_BACKUP_DIR"] ?? HOME + "/Documents/Contacts Triage Backups"
var lastBackup: String?

func csvField(_ s: String) -> String {
    s.contains(where: { ",\"\n\r".contains($0) }) ? "\"" + s.replacingOccurrences(of: "\"", with: "\"\"") + "\"" : s
}

/// Backs up EVERY contact, in plain text, to a new dated folder (Documents › Contacts Triage Backups by default):
/// "All Contacts.vcf" (vCard, double-click to restore into Contacts, photos included), "All Contacts.csv" (opens in
/// Numbers or Excel) and a README. Returns the folder. Contact notes can't be read by apps without Apple's approval.
func backupAll(withMessages: Bool = false) throws -> String {
    let keys: [CNKeyDescriptor] = [CNContactVCardSerialization.descriptorForRequiredKeys(), CNContactImageDataKey as CNKeyDescriptor]
    var all: [CNContact] = []
    let req = CNContactFetchRequest(keysToFetch: keys); req.unifyResults = false
    try store.enumerateContacts(with: req) { c, _ in all.append(c) }
    var vcf = Data()
    var csv = "First,Middle,Last,Nickname,Organization,Job Title,Phones,Emails,Addresses,Birthday,Websites,Related People,Identifier\r\n"
    func has(_ c: CNContact, _ k: String) -> Bool { c.isKeyAvailable(k) }
    func lbl(_ l: String?) -> String { l.map { CNLabeledValue<NSString>.localizedString(forLabel: $0) } ?? "" }
    func item(_ l: String?, _ v: String) -> String { let t = lbl(l); return t.isEmpty ? v : "\(t): \(v)" }
    for c in all {
        // Apple's vCard export leaves photos out, so add each contact's photo back as a PHOTO line.
        var card = String(decoding: try CNContactVCardSerialization.data(with: [c]), as: UTF8.self)
        if let img = c.imageData, let r = card.range(of: "END:VCARD", options: .backwards) {
            let b64 = img.base64EncodedString(options: [.lineLength76Characters, .endLineWithCarriageReturn, .endLineWithLineFeed])
                .replacingOccurrences(of: "\r\n", with: "\r\n ")
            card.replaceSubrange(r, with: "PHOTO;ENCODING=b;TYPE=JPEG:" + b64 + "\r\nEND:VCARD")
        }
        vcf.append(Data(card.utf8))
        let phones = has(c, CNContactPhoneNumbersKey) ? c.phoneNumbers.map { item($0.label, $0.value.stringValue) } : []
        let emails = has(c, CNContactEmailAddressesKey) ? c.emailAddresses.map { item($0.label, $0.value as String) } : []
        let addrs = has(c, CNContactPostalAddressesKey) ? c.postalAddresses.map {
            item($0.label, CNPostalAddressFormatter.string(from: $0.value, style: .mailingAddress).replacingOccurrences(of: "\n", with: ", ")) } : []
        let urls = has(c, CNContactUrlAddressesKey) ? c.urlAddresses.map { item($0.label, $0.value as String) } : []
        let rel = has(c, CNContactRelationsKey) ? c.contactRelations.map { item($0.label, $0.value.name) } : []
        var bday = ""
        if has(c, CNContactBirthdayKey), let b = c.birthday, let m = b.month, let d = b.day {
            bday = b.year.map { String(format: "%04d-%02d-%02d", $0, m, d) } ?? String(format: "--%02d-%02d", m, d)
        }
        let row = [c.givenName, has(c, CNContactMiddleNameKey) ? c.middleName : "", c.familyName, has(c, CNContactNicknameKey) ? c.nickname : "",
                   c.organizationName, has(c, CNContactJobTitleKey) ? c.jobTitle : "", phones.joined(separator: "; "), emails.joined(separator: "; "),
                   addrs.joined(separator: "; "), bday, urls.joined(separator: "; "), rel.joined(separator: "; "), c.identifier]
        csv += row.map(csvField).joined(separator: ",") + "\r\n"
    }
    guard !vcf.isEmpty || all.isEmpty else { throw NoAccess(message: "empty backup") }
    let stamp = { () -> String in let f = DateFormatter(); f.dateFormat = "yyyy-MM-dd 'at' HH.mm.ss"; return f.string(from: Date()) }()
    let dir = BACKUP_ROOT + "/" + stamp
    try fm.createDirectory(atPath: dir, withIntermediateDirectories: true)
    try vcf.write(to: URL(fileURLWithPath: dir + "/All Contacts.vcf"))
    try Data(("\u{FEFF}" + csv).utf8).write(to: URL(fileURLWithPath: dir + "/All Contacts.csv"))   // BOM so Excel reads accents
    try Data("""
        Backup of all \(all.count) contacts on this Mac, made by Contacts Triage on \(stamp).

        All Contacts.vcf   every contact as a vCard, photos included. To restore, double-click it (or drag it onto the
                           Contacts app). Contacts may ask whether to import duplicates.
        All Contacts.csv   the same contacts as a spreadsheet you can read in Numbers, Excel or any text editor.

        Contact notes aren't included: macOS doesn't let apps read them without Apple's approval.

        """.utf8).write(to: URL(fileURLWithPath: dir + "/README.txt"))
    if withMessages { try exportMessages(all, to: dir + "/Messages") }
    lastBackup = dir
    return dir
}

/// One plain-text file per person with their whole one-to-one iMessage/SMS and WhatsApp history, oldest first.
/// Group chats are left out. Reads the databases read-only; needs Full Disk Access.
func exportMessages(_ contacts: [CNContact], to dir: String) throws {
    var byPhone = [String: [Int]](), byEmail = [String: [Int]]()
    for (i, c) in contacts.enumerated() {
        if c.isKeyAvailable(CNContactPhoneNumbersKey) { for p in c.phoneNumbers { let n = nphone(p.value.stringValue); if !n.isEmpty { byPhone[n, default: []].append(i) } } }
        if c.isKeyAvailable(CNContactEmailAddressesKey) { for e in c.emailAddresses { byEmail[(e.value as String).lowercased(), default: []].append(i) } }
    }
    func owners(_ h: String) -> [Int] { h.contains("@") ? byEmail[h.lowercased()] ?? [] : byPhone[nphone(h)] ?? [] }
    var lines = [Int: [(Double, String)]]()   // contact index -> (time, line)
    let tf = DateFormatter(); tf.dateFormat = "yyyy-MM-dd HH:mm"
    func add(_ i: Int, _ ts: Double, _ chan: String, _ me: Bool, _ t: String) {
        lines[i, default: []].append((ts, "\(tf.string(from: Date(timeIntervalSince1970: ts)))  \(chan)  \(me ? "Me" : "Them"): \(t)"))
    }
    if fm.fileExists(atPath: MESSAGES_DB) {
        let im = try DB(MESSAGES_DB)
        var chats = [Int64: String]()
        for r in try im.rows("select ROWID, chat_identifier from chat where style = 45") { chats[r["ROWID"] as! Int64] = str(r["chat_identifier"]) ?? "" }
        try im.each("""
            select m.date, m.is_from_me, m.text, m.attributedBody, m.service, m.associated_message_type amt, m.cache_has_attachments att, j.chat_id
            from message m join chat_message_join j on j.message_id = m.ROWID where m.item_type = 0
            """) { r in
            guard let cid = r["chat_id"] as? Int64, let h = chats[cid], let date = num(r["date"]), (num(r["amt"]) ?? 0) == 0 else { return }
            var t = clean(body(str(r["text"]), r["attributedBody"] as? Data)); if t.isEmpty && (num(r["att"]) ?? 0) != 0 { t = "[attachment]" }
            if t.isEmpty { return }
            let ts = (date > 1e12 ? date / 1e9 : date) + APPLE
            for i in owners(h) { add(i, ts, str(r["service"]) ?? "iMessage", (num(r["is_from_me"]) ?? 0) != 0, t) }
        }
    }
    if let wa = try? DB(WHATSAPP_DB) {
        var sess = [Int64: String]()
        for r in (try? wa.rows("select Z_PK, ZCONTACTJID from ZWACHATSESSION where ZSESSIONTYPE = 0")) ?? [] { sess[r["Z_PK"] as! Int64] = str(r["ZCONTACTJID"]) ?? "" }
        try? wa.each("select ZCHATSESSION, ZTEXT, ZISFROMME, ZMESSAGEDATE from ZWAMESSAGE where ZMESSAGEDATE is not null and ZTEXT is not null") { r in
            guard let sid = r["ZCHATSESSION"] as? Int64, let jid = sess[sid], jid.hasSuffix("@s.whatsapp.net"), let d = num(r["ZMESSAGEDATE"]) else { return }
            let t = clean(str(r["ZTEXT"])); if t.isEmpty { return }
            for i in owners(String(jid.split(separator: "@")[0])) { add(i, d + APPLE, "WhatsApp", (num(r["ZISFROMME"]) ?? 0) != 0, t) }
        }
    }
    try fm.createDirectory(atPath: dir, withIntermediateDirectories: true)
    var used = Set<String>()
    for (i, ls) in lines {
        let c = contacts[i]
        var name = [c.givenName, c.familyName].filter { !$0.isEmpty }.joined(separator: " ")
        if name.isEmpty { name = c.organizationName.isEmpty ? "No name" : c.organizationName }
        var file = name.replacingOccurrences(of: "/", with: "-").replacingOccurrences(of: ":", with: "-")
        if used.contains(file) { file += " (\(c.identifier.prefix(8)))" }
        used.insert(file)
        let head = "\(name)\n" + (c.isKeyAvailable(CNContactPhoneNumbersKey) ? c.phoneNumbers.map { $0.value.stringValue } : []).joined(separator: ", ") + "\n\n"
        try Data((head + ls.sorted { $0.0 < $1.0 }.map(\.1).joined(separator: "\n") + "\n").utf8).write(to: URL(fileURLWithPath: dir + "/" + file + ".txt"))
    }
}

/// The "also save message history" checkbox shown under a backup dialog. Off until the user turns it on once.
func historyCheckbox() -> NSButton {
    let b = NSButton(checkboxWithTitle: "Also save message history (one text file per person)", target: nil, action: nil)
    let ok = canReadMessages()
    b.state = ok && UserDefaults.standard.bool(forKey: "backupMessages") ? .on : .off
    b.isEnabled = ok
    if !ok { b.title += " · needs Full Disk Access" }
    b.toolTip = "Your full iMessage, SMS and WhatsApp conversations, in plain text in the backup folder. If Documents syncs to iCloud, they go there too."
    b.sizeToFit(); return b
}
func rememberCheckbox(_ b: NSButton) -> Bool { let on = b.state == .on; if b.isEnabled { UserDefaults.standard.set(on, forKey: "backupMessages") }; return on }

func revealBackup() { if let b = lastBackup { NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: b + "/All Contacts.vcf")]) } }

func deleteContact(_ id: String) -> (Bool, String) {
    if ENV["TRIAGE_FAKE_DELETE"] != nil { return (true, "(simulated)") }
    do {
        let c = try store.unifiedContact(withIdentifier: id, keysToFetch: [CNContactIdentifierKey as CNKeyDescriptor])
        let r = CNSaveRequest(); r.delete(c.mutableCopy() as! CNMutableContact); try store.execute(r)
        return (true, "")
    } catch { return (false, error.localizedDescription) }
}

/// Called right after each text or deletion succeeds, so a stop, crash or second Apply never repeats it:
/// a sent text becomes a plain keep (remembering what was sent), a deleted contact leaves the cards and the decisions.
func settle(_ id: String, sent: Bool) {
    lock.lock(); defer { lock.unlock() }
    var d = loadDec()
    if sent { if var e = d[id] as? J { e["action"] = "keep"; e["sent"] = e["message"]; e.removeValue(forKey: "message"); d[id] = e } }
    else {
        d.removeValue(forKey: id)
        var data = loadCards(); data["cards"] = (data["cards"] as? [J] ?? []).filter { $0["id"] as? String != id }; writeAtomic(json(data), path("cards.json"))
    }
    saveDec(d)
}

let progressLock = NSLock()
var applying = false, cancelApply = false, progressText = ""
func setProgress(_ t: String) { progressLock.lock(); progressText = t; progressLock.unlock() }

/// Runs off the main thread. Asks once in a native dialog, with the exact counts, before anything is sent or deleted.
/// Works through the plan one item at a time, so "Stop" (cancelApply) takes effect after the current item.
func applyPlan(window: NSWindow?) -> String {
    progressLock.lock()
    if applying { progressLock.unlock(); return "Already applying. Wait for it to finish." }
    applying = true; cancelApply = false; progressText = ""
    progressLock.unlock()
    defer { progressLock.lock(); applying = false; progressLock.unlock() }
    let p = makePlan()
    var o = planText(p)
    if p.sends.isEmpty && p.deletes.isEmpty { return o + "\nNothing to send or delete." }
    var withMessages = ENV["TRIAGE_BACKUP_MESSAGES"] != nil
    var go = ENV["TRIAGE_AUTO_CONFIRM"] != nil && ENV["TRIAGE_FAKE_SEND"] != nil   // tests only: never with real sending
    if !go { DispatchQueue.main.sync {
        let a = NSAlert()
        a.messageText = "Send \(p.sends.count) text\(p.sends.count == 1 ? "" : "s") and delete \(p.deletes.count) contact\(p.deletes.count == 1 ? "" : "s")?"
        a.informativeText = (p.deletes.isEmpty ? "" : "First, every contact is backed up as plain text (a vCard file and a CSV spreadsheet) to \((BACKUP_ROOT as NSString).abbreviatingWithTildeInPath). To restore, double-click the vCard file.\n\n")
            + "Texts go out through Messages. This can't be undone."
        a.addButton(withTitle: "Cancel"); a.addButton(withTitle: p.deletes.isEmpty ? "Send" : p.sends.isEmpty ? "Delete" : "Send and Delete")
        let box = historyCheckbox(); if !p.deletes.isEmpty { a.accessoryView = box }
        a.alertStyle = .warning
        go = a.runModal() == .alertSecondButtonReturn
        if go && !p.deletes.isEmpty { withMessages = rememberCheckbox(box) }
    } }
    if !go { return o + "\nCancelled: nothing was sent or deleted." }
    if !p.deletes.isEmpty {
        do { o += "\nBackup of every contact: \(try backupAll(withMessages: withMessages))/All Contacts.vcf and All Contacts.csv\(withMessages ? ", message history in Messages/" : "") (double-click the .vcf to restore)\n" }
        catch { return o + "\nBackup failed, nothing changed: \(error.localizedDescription)" }
    }
    func record(_ step: String, _ c: J, _ ok: Bool, _ detail: String) {
        let f = DateFormatter(); f.dateFormat = "yyyy-MM-dd HH:mm:ss"
        let line = json(["t": f.string(from: Date()), "step": step, "id": c["id"]!, "name": c["name"]!, "ok": ok, "detail": detail])
        if let h = FileHandle(forWritingAtPath: path("applied.jsonl")) { h.seekToEndOfFile(); h.write(line + Data("\n".utf8)); h.closeFile() }
        else { writeAtomic(line + Data("\n".utf8), path("applied.jsonl")) }
        o += (ok ? "ok   " : "FAIL ") + step + " " + (c["name"] as! String) + " " + detail + "\n"
    }
    func stopped() -> Bool { progressLock.lock(); defer { progressLock.unlock() }; return cancelApply }
    var deleted = Set<String>(), sent = Set<String>(), notDone = 0, blocked = false
    for (i, (c, m)) in p.sends.enumerated() {
        if stopped() || blocked { notDone += 1; continue }
        setProgress(o + "\nSending \(i + 1) of \(p.sends.count)…")
        let to = c["to"] as! J, h = to["handle"] as! String
        var res = (false, "", 0), errs: [String] = []
        for s in ((to["service"] as! String) == "SMS" ? ["SMS", "iMessage"] : ["iMessage", "SMS"]) {
            res = sendMessage(h, m, s); if res.0 || res.2 == NOT_ALLOWED { break }; errs.append(res.1)
        }
        if res.2 == NOT_ALLOWED {
            blocked = true; notDone += 1
            o += "\nContacts Triage isn't allowed to control Messages, so no texts were sent. Turn it on in System Settings › Privacy & Security › Automation, then press Apply again.\n"
            continue
        }
        if !res.0 && errs.count == 2 && errs.allSatisfy({ $0.hasPrefix("no ") }) {
            res.1 = "Messages has no iMessage or SMS account (sign in to iMessage, or turn on Text Message Forwarding on your iPhone)"
        } else if !res.0 { res.1 = errs.joined(separator: "; ") }
        record("send", c, res.0, res.1); if res.0 { sent.insert(c["id"] as! String); settle(c["id"] as! String, sent: true) }
        if ENV["TRIAGE_FAKE_SEND"] == nil { Thread.sleep(forTimeInterval: 1.5) }
    }
    for (i, c) in p.deletes.enumerated() {
        if stopped() { notDone += 1; continue }
        setProgress(o + "\nDeleting \(i + 1) of \(p.deletes.count)…")
        let r = deleteContact(c["id"] as! String); record("delete", c, r.0, r.1); if r.0 { deleted.insert(c["id"] as! String); settle(c["id"] as! String, sent: false) }
    }
    if stopped() && notDone > 0 { o += "\nStopped. \(notDone) not done yet; press Apply again to finish them.\n" }

    return o + "\n\(stopped() ? "Stopped" : "Done"). Log: \(path("applied.jsonl"))"
}

/// Saves the changed fields. Tries the exact stored record first, then the linked (unified) card, because Contacts can refuse
/// one and accept the other. On failure it explains in plain words and logs the full error to errors.log for diagnosis.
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
    // so ask the Contacts app to make the change (macOS asks once to let Contacts Triage control Contacts).
    if errors.isEmpty || errors.contains(where: { $0.code == 134092 }) {
        let r = editViaContactsApp(id, ch)
        if r.0 { return (true, "") }
        if r.2 == NOT_ALLOWED { return (false, "Contacts wouldn't save this card directly, and Contacts Triage isn't allowed to ask the Contacts app (System Settings › Privacy & Security › Automation). You can edit it in the Contacts app.") }
        errors.append(NSError(domain: "AppleScript", code: r.2, userInfo: [NSLocalizedDescriptionKey: r.1]))
    }
    let account = (try? store.containers(matching: CNContainer.predicateForContainerOfContact(withIdentifier: id)).first?.name) ?? nil
    let f = DateFormatter(); f.dateFormat = "yyyy-MM-dd HH:mm:ss"
    let detail = errors.map { e -> String in
        let u = e.userInfo[NSUnderlyingErrorKey] as? NSError
        return "\(e.domain) \(e.code)" + (u.map { " (underlying \($0.domain) \($0.code))" } ?? "") + " \(e.userInfo)"
    }.joined(separator: " | ")
    let line = "\(f.string(from: Date())) edit \(id) account=\(account ?? "?") fields=\(ch.keys.sorted()) \(detail)\n"
    if let h = FileHandle(forWritingAtPath: path("errors.log")) { h.seekToEndOfFile(); h.write(Data(line.utf8)); h.closeFile() } else { writeAtomic(Data(line.utf8), path("errors.log")) }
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
        case ("GET", "/api/cards"): return (fm.contents(atPath: path("cards.json")) ?? Data("{}".utf8), "application/json", 200)
        case ("GET", "/api/decisions"): return (json(loadDec()), "application/json", 200)
        case ("GET", "/api/dry-run"):
            let pl = makePlan()
            return (Data((planText(pl) + "\nDRY RUN: nothing was sent or deleted. Press Apply to do it.").utf8), "text/plain", 200)
        case ("GET", "/api/progress"):
            progressLock.lock(); defer { progressLock.unlock() }
            return (json(["running": applying, "text": progressText]), "application/json", 200)
        case ("POST", "/api/cancel"):
            progressLock.lock(); cancelApply = true; progressLock.unlock()
            return (json(["ok": true]), "application/json", 200)
        case ("POST", "/api/open-settings"):
            let pane = ["fda": "Privacy_AllFiles", "contacts": "Privacy_Contacts", "automation": "Privacy_Automation"][b["pane"] as? String ?? ""] ?? "Privacy_AllFiles"
            DispatchQueue.main.async { NSWorkspace.shared.open(URL(string: "x-apple.systempreferences:com.apple.preference.security?\(pane)")!) }
            return (json(["ok": true]), "application/json", 200)
        case ("POST", "/api/reveal-backup"):
            DispatchQueue.main.async { revealBackup() }
            return (json(["ok": lastBackup != nil]), "application/json", 200)
        case ("POST", "/api/apply"):
            lock.unlock(); defer { lock.lock() }
            return (Data(applyPlan(window: window).utf8), "text/plain", 200)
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
            saveDec(d); return (json(["decisions": d]), "application/json", 200)
        case ("POST", "/api/undo"):
            var d = loadDec()
            guard let cid = d.max(by: { (num(($0.value as? J)?["ts"]) ?? 0) < (num(($1.value as? J)?["ts"]) ?? 0) })?.key else { return (json(["decisions": d]), "application/json", 200) }
            d.removeValue(forKey: cid); saveDec(d); return (json(["undone": cid, "decisions": d]), "application/json", 200)
        case ("POST", "/api/edit"):
            var data = loadCards(); var cards = data["cards"] as? [J] ?? []
            guard let id = b["id"] as? String, let i = cards.firstIndex(where: { $0["id"] as? String == id }) else { return (json(["error": "no such card"]), "application/json", 404) }
            let ch = b["changes"] as? J ?? [:]
            let (ok, err) = editContact(id, ch)
            if !ok { return (json(["error": err]), "application/json", 500) }
            updateCard(&cards[i], ch); data["cards"] = cards; writeAtomic(json(data), path("cards.json"))
            return (json(["card": cards[i]]), "application/json", 200)
        default: return (json(["error": "not found"]), "application/json", 404)
        }
    }
}

// MARK: - app

/// Lets the menu bar handle ⌘= / ⌘- / ⌘0 / ⌘Z / ⌘F before the web page sees the keystroke.
final class WebView: WKWebView {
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
        let help = NSTextField(wrappingLabelWithString: "Filled in on each card; you can still change it per person. {first name} becomes the person's first name.")
        help.textColor = .secondaryLabelColor; help.font = .systemFont(ofSize: NSFont.smallSystemFontSize)
        preview = NSTextField(wrappingLabelWithString: ""); preview.textColor = .secondaryLabelColor
        let reset = NSButton(title: "Reset to Default", target: self, action: #selector(resetMessage(_:)))
        let stack = NSStackView(views: [title, msgField, help, preview, reset])
        stack.orientation = .vertical; stack.alignment = .leading; stack.spacing = 8
        stack.edgeInsets = NSEdgeInsets(top: 20, left: 20, bottom: 20, right: 20)
        msgField.widthAnchor.constraint(equalToConstant: 380).isActive = true
        help.widthAnchor.constraint(equalToConstant: 380).isActive = true
        preview.widthAnchor.constraint(equalToConstant: 380).isActive = true
        let w = NSWindow(contentRect: .zero, styleMask: [.titled, .closable], backing: .buffered, defer: false)
        w.title = "Settings"; w.contentView = stack; w.isReleasedWhenClosed = false; w.center()
        settings = w; updatePreview(); w.makeKeyAndOrderFront(nil)
    }
    func updatePreview() {
        let m = msgField.stringValue.trimmingCharacters(in: .whitespaces)
        preview.stringValue = m.isEmpty ? "Preview: (no text; Enter keeps people without texting them)"
            : "Preview for Ada Lovelace: \u{201c}" + m.replacingOccurrences(of: "{first name}", with: "Ada", options: .caseInsensitive) + "\u{201d}"
    }
    func saveMessage(_ m: String) {
        if m == BUILTIN_MESSAGE { UserDefaults.standard.removeObject(forKey: "defaultMessage") } else { UserDefaults.standard.set(m, forKey: "defaultMessage") }
        lock.lock(); var d = loadCards(); d["message"] = m; writeAtomic(json(d), path("cards.json")); lock.unlock()
        let lit = String(data: try! JSONSerialization.data(withJSONObject: [m]), encoding: .utf8)!   // a JSON string literal for the page
        web.evaluateJavaScript("window.appSetDefault && appSetDefault(\(lit)[0])")
    }
    func controlTextDidChange(_ n: Notification) { updatePreview(); saveMessage(msgField.stringValue.trimmingCharacters(in: .whitespaces)) }
    @objc func resetMessage(_ s: Any?) { msgField.stringValue = BUILTIN_MESSAGE; updatePreview(); saveMessage(BUILTIN_MESSAGE) }

    @objc func backupNow(_ s: Any?) {
        let ask = NSAlert()
        ask.messageText = "Back up all your contacts?"
        ask.informativeText = "Saves every contact as plain text (a vCard file you can double-click to restore, and a CSV spreadsheet) in \((BACKUP_ROOT as NSString).abbreviatingWithTildeInPath)."
        let box = historyCheckbox(); ask.accessoryView = box
        ask.addButton(withTitle: "Back Up"); ask.addButton(withTitle: "Cancel")
        guard ask.runModal() == .alertFirstButtonReturn else { return }
        let withMessages = rememberCheckbox(box)
        DispatchQueue.global(qos: .userInitiated).async {
            let r = Result { try backupAll(withMessages: withMessages) }
            DispatchQueue.main.async {
                let a = NSAlert()
                switch r {
                case .success(let dir):
                    a.messageText = "All your contacts are backed up"
                    a.informativeText = "Saved as plain text (All Contacts.vcf and All Contacts.csv\(withMessages ? ", plus a Messages folder with one file per person" : "")) in \((dir as NSString).abbreviatingWithTildeInPath). To restore, double-click All Contacts.vcf."
                    a.addButton(withTitle: "Show in Finder"); a.addButton(withTitle: "OK")
                    if a.runModal() == .alertFirstButtonReturn { revealBackup() }
                case .failure(let e):
                    a.messageText = "Backup failed"; a.informativeText = e.localizedDescription; a.runModal()
                }
            }
        }
    }
    @objc func showBackups(_ s: Any?) {
        try? fm.createDirectory(atPath: BACKUP_ROOT, withIntermediateDirectories: true)
        NSWorkspace.shared.open(URL(fileURLWithPath: BACKUP_ROOT))
    }
    @objc func find(_ s: Any?) { web.evaluateJavaScript("window.appFind && appFind()") }
    @objc func undoAction(_ s: Any?) { web.evaluateJavaScript("window.appUndo && appUndo()") }
    @objc func help(_ s: Any?) { NSWorkspace.shared.open(URL(string: "https://koerschner.com/contacts-triage/")!) }

    func applicationDidFinishLaunching(_ n: Notification) {
        buildMenu()
        try? fm.createDirectory(atPath: STATE, withIntermediateDirectories: true)
        let cfg = WKWebViewConfiguration()
        cfg.setURLSchemeHandler(scheme, forURLScheme: "triage")
        let web = WebView(frame: .zero, configuration: cfg)
        web.navigationDelegate = self; web.uiDelegate = self
        window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 1100, height: 820), styleMask: [.titled, .closable, .miniaturizable, .resizable], backing: .buffered, defer: false)
        window.title = "Contacts Triage"; window.contentView = web; window.center(); window.setFrameAutosaveName("main")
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
                    writeAtomic(json(out), path("cards.json"))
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
        a.messageText = "Contacts Triage needs access to your contacts"
        a.informativeText = "Turn on Contacts Triage in System Settings > Privacy & Security > Contacts, then open it again."
        a.addButton(withTitle: "Open Settings"); a.addButton(withTitle: "Quit")
        if a.runModal() == .alertFirstButtonReturn { NSWorkspace.shared.open(URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Contacts")!) }
        NSApp.terminate(nil)
    }

    func askFullDiskAccess() {
        let a = NSAlert()
        a.messageText = "See when you last talked to each person?"
        a.informativeText = "To show your last message with each contact, Contacts Triage reads your Messages, WhatsApp and call history on this Mac. Nothing leaves your Mac. macOS only allows this with Full Disk Access: in System Settings > Privacy & Security > Full Disk Access, turn on Contacts Triage (or click + and add it from Applications), then reopen the app.\n\nYou can also continue without history."
        a.addButton(withTitle: "Open Settings"); a.addButton(withTitle: "Continue Without History")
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
        appMenu.addItem(withTitle: "About Contacts Triage", action: #selector(NSApplication.orderFrontStandardAboutPanel(_:)), keyEquivalent: "")
        appMenu.addItem(.separator())
        appMenu.addItem(withTitle: "Settings…", action: #selector(openSettings(_:)), keyEquivalent: ",").target = self
        appMenu.addItem(.separator())
        appMenu.addItem(withTitle: "Hide Contacts Triage", action: #selector(NSApplication.hide(_:)), keyEquivalent: "h")
        appMenu.addItem(withTitle: "Hide Others", action: #selector(NSApplication.hideOtherApplications(_:)), keyEquivalent: "h").keyEquivalentModifierMask = [.command, .option]
        appMenu.addItem(withTitle: "Show All", action: #selector(NSApplication.unhideAllApplications(_:)), keyEquivalent: "")
        appMenu.addItem(.separator())
        appMenu.addItem(withTitle: "Quit Contacts Triage", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
        appItem.submenu = appMenu
        let fileItem = NSMenuItem(); main.addItem(fileItem)
        let file = NSMenu(title: "File")
        file.addItem(withTitle: "Back Up All Contacts…", action: #selector(backupNow(_:)), keyEquivalent: "b").target = self
        file.addItem(withTitle: "Show Backups in Finder", action: #selector(showBackups(_:)), keyEquivalent: "").target = self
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
        helpMenu.addItem(withTitle: "Contacts Triage Help", action: #selector(help(_:)), keyEquivalent: "?").target = self
        helpItem.submenu = helpMenu; NSApp.helpMenu = helpMenu
        NSApp.mainMenu = main
    }
}

// `ContactsTriage --scan` (from Terminal): scan, print the counts like triage.py, write cards.json, and exit. Used by tests.
if CommandLine.arguments.contains("--version") {
    print("Contacts Triage", Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "dev"); exit(0)
}
// `ContactsTriage --self-test` (from Terminal): adds a throwaway contact, edits it and deletes it with the app's own code.
if CommandLine.arguments.contains("--self-test") {
    try? fm.createDirectory(atPath: STATE, withIntermediateDirectories: true)
    let n = CNMutableContact(); n.givenName = "zz self-test"; n.familyName = "contacts triage"
    n.phoneNumbers = [CNLabeledValue(label: CNLabelPhoneNumberMobile, value: CNPhoneNumber(stringValue: "+1 408 555 0100"))]
    let add = CNSaveRequest(); add.add(n, toContainerWithIdentifier: nil)
    do { try store.execute(add) } catch { print("FAIL add:", error); exit(1) }
    var failed = false
    func check(_ name: String, _ r: (Bool, String)) { print(r.0 ? "ok  " : "FAIL", name, r.1); if !r.0 { failed = true } }
    check("edit names", editContact(n.identifier, ["first_name": "Zz Self-Test", "last_name": "Contacts Triage"]))
    check("edit phones and emails", editContact(n.identifier, ["phones": ["+1-408-555-0101", "+1 408 555 0102"], "emails": ["zz@example.com"], "org": ""]))
    let back = try? store.unifiedContact(withIdentifier: n.identifier, keysToFetch: fetchKeys)
    check("saved values read back", (back?.givenName == "Zz Self-Test" && back?.phoneNumbers.count == 2 && back?.emailAddresses.first?.value == "zz@example.com", ""))
    check("missing contact explains", { let r = editContact("NOPE:ABPerson", ["first_name": "x"]); return (!r.0 && r.1.contains("isn't in Contacts"), r.1) }())
    if ENV["TRIAGE_FAKE_SEND"] != nil && ENV["TRIAGE_AUTO_CONFIRM"] != nil {
        // Apply, with simulated sending: a text, the same person queued again, a stop mid-batch, then a real delete of this contact.
        func card(_ id: String, _ name: String, _ h: String) -> J { ["id": id, "name": name, "phones": [["number": h, "label": "mobile"]], "emails": [], "to": ["handle": h, "service": "auto"]] }
        let me = card(n.identifier, "Zz Self-Test", "+14085550101")
        let others = (1...3).map { card("FAKE\($0):ABPerson", "Fake \($0)", "+1408555011\($0)") }
        writeAtomic(json(["cards": [me] + others]), path("cards.json"))
        func queue(_ id: String, _ a: String) { var d = loadDec(); d[id] = ["action": a, "name": "x", "message": "hello", "ts": Date().timeIntervalSince1970]; saveDec(d) }
        queue(n.identifier, "message")
        var out = applyPlan(window: nil)
        check("apply sends", (out.contains("ok   send Zz Self-Test"), ""))
        check("sent text becomes a keep", ((loadDec()[n.identifier] as? J)?["action"] as? String == "keep", ""))
        queue(n.identifier, "message"); out = applyPlan(window: nil)
        check("queued again sends again", (out.contains("SEND 1 messages") && out.contains("ok   send Zz Self-Test"), ""))
        setenv("TRIAGE_FAKE_DELAY", "0.5", 1)
        for o in others { queue(o["id"] as! String, "message") }
        DispatchQueue.global().asyncAfter(deadline: .now() + 0.7) { progressLock.lock(); cancelApply = true; progressLock.unlock() }
        out = applyPlan(window: nil)
        check("stop mid-batch", (out.contains("Stopped. ") && out.contains("not done yet"), out.components(separatedBy: "\n").filter { $0.hasPrefix("ok") || $0.hasPrefix("Stopped") }.joined(separator: " / ")))
        out = applyPlan(window: nil)
        check("apply again finishes the rest", (out.contains("Done.") && !out.contains("Stopped"), ""))
        setenv("TRIAGE_FAKE_DELAY", "0", 1)
        setenv("TRIAGE_FAKE_SEND", "fail", 1); queue(n.identifier, "message"); out = applyPlan(window: nil)
        check("no iMessage or SMS account explains", (out.contains("FAIL send Zz Self-Test Messages has no iMessage or SMS account"), ""))
        check("failed text stays queued", ((loadDec()[n.identifier] as? J)?["action"] as? String == "message", ""))
        setenv("TRIAGE_FAKE_SEND", "deny", 1); out = applyPlan(window: nil)
        check("not allowed to control Messages explains", (out.contains("isn't allowed to control Messages") && out.contains("Automation"), ""))
        setenv("TRIAGE_FAKE_SEND", "ok", 1)
        do {   // message history, from a made-up Messages database
            let fake = path("test-chat.db"); var h: OpaquePointer?
            sqlite3_open(fake, &h)
            let now = Int64((Date().timeIntervalSince1970 - APPLE - 3600) * 1e9)
            sqlite3_exec(h, """
                create table chat (ROWID integer primary key, chat_identifier text, style integer);
                create table message (ROWID integer primary key, date integer, is_from_me integer, text text, attributedBody blob, service text,
                  associated_message_type integer, handle_id integer, cache_has_attachments integer, item_type integer);
                create table chat_message_join (chat_id integer, message_id integer);
                insert into chat values (1, '+14085550101', 45);
                insert into message values (1, \(now), 0, 'Dinner Friday?', null, 'iMessage', 0, 1, 0, 0);
                insert into message values (2, \(now + 60_000_000_000), 1, 'Yes, see you then', null, 'iMessage', 0, 1, 0, 0);
                insert into chat_message_join values (1, 1); insert into chat_message_join values (1, 2);
                """, nil, nil, nil)
            sqlite3_close(h)
            MESSAGES_DB = fake; WHATSAPP_DB = path("none.sqlite")
            let dir = try backupAll(withMessages: true)
            let txt = (try? String(contentsOfFile: dir + "/Messages/Zz Self-Test Contacts Triage.txt", encoding: .utf8)) ?? ""
            check("backup with messages: one file per person", (txt.contains("Them: Dinner Friday?") && txt.contains("Me: Yes, see you then"),
                  ((try? fm.contentsOfDirectory(atPath: dir + "/Messages")) ?? []).joined(separator: ", ")))
            check("backup with messages: only people with messages", (((try? fm.contentsOfDirectory(atPath: dir + "/Messages")) ?? []).count == 1, ""))
        } catch { check("backup with messages", (false, "\(error)")) }
        do {
            let dir = try backupAll()
            var count = 0; try store.enumerateContacts(with: { let r = CNContactFetchRequest(keysToFetch: [CNContactIdentifierKey as CNKeyDescriptor]); r.unifyResults = false; return r }()) { _, _ in count += 1 }
            let vcf = try CNContactVCardSerialization.contacts(with: Data(contentsOf: URL(fileURLWithPath: dir + "/All Contacts.vcf")))
            let csv = try String(contentsOfFile: dir + "/All Contacts.csv", encoding: .utf8)
            let rows = csv.components(separatedBy: "\r\n").filter { !$0.isEmpty }.count - 1   // fields with line breaks are quoted, never split rows here
            check("backup: vCard has every contact", (vcf.count == count, "\(vcf.count) of \(count)"))
            check("backup: CSV has every contact", (rows >= count && csv.contains("Zz Self-Test"), "\(rows) rows"))
            check("backup: README", (fm.fileExists(atPath: dir + "/README.txt"), ""))
        } catch { check("backup", (false, "\(error)")) }
        queue(n.identifier, "delete"); out = applyPlan(window: nil)
        check("apply deletes (with backup)", (out.contains("ok   delete Zz Self-Test") && out.contains("Backup of every contact"), ""))
        check("deleted card leaves the list", (!((loadCards()["cards"] as? [J]) ?? []).contains { $0["id"] as? String == n.identifier }, ""))
    } else { check("delete", deleteContact(n.identifier)) }
    exit(failed ? 1 : 0)
}
if CommandLine.arguments.contains("--scan") {
    try? fm.createDirectory(atPath: STATE, withIntermediateDirectories: true)
    do {
        let cards = try scan()
        writeAtomic(json(["generated": ISO8601DateFormatter().string(from: Date()), "message": DEFAULT_MESSAGE, "history": historyAvailable, "cards": cards]), path("cards.json"))
        let n = { (k: String) in cards.filter { $0["cls"] as? String == k }.count }
        print("\(cards.count) contacts: \(n("live")) live, \(n("warm")) warm, \(n("stale")) stale, \(n("dead")) dead\(historyAvailable ? "" : " (no message history)")")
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
