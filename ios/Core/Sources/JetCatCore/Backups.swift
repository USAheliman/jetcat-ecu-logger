// JetTrace RC iPhone app :: Backups.swift
//
// Swift twin of the Android app's Backups.kt: automatic backups of everything the app keeps,
// each one a normal .zip file (the same format, so a backup made on either phone restores
// on the other).
//
// Three backups are kept, spread out in time:
//   daily    the newest; replaced whenever flights change (after a sync)
//   weekly   the previous daily moves here when it is 7 days newer than the weekly
//   monthly  the outgoing weekly moves here when the monthly is 30 days old
// Before any backup is written every file is checked against the fingerprint it got when it
// arrived, every flight in the last backup must still be on the phone (unless the owner
// deleted it), and every file must read. If anything fails no backup is replaced and the
// owner is told what is wrong.
// GPL-3.0-or-later.

import Foundation

final class Backups {
    struct Result { let ok: Bool; let made: Bool; let message: String }
    /// phone: the backed-up phone's owner key and owned loggers ({"key":..,"owned":[..]}), if any.
    struct RestoreResult { let ok: Bool; let message: String; var flightsAdded = 0; var phone: JSONDict? = nil }
    /// This phone's owner key and the loggers it owns (the app's PhoneId), put in every backup
    /// so a restored backup keeps the ownership.
    var phone: (() -> JSONDict?)? = nil

    static let info = "backup.json"
    static let day: Double = 24 * 3600 * 1000
    static let week = 7 * day
    static let month = 30 * day
    static let remindFlights = 20
    static let remindDays = 30

    private let store: FlightStore
    private let appVersion: String
    private let clock: () -> Double
    private let dir: URL
    private let stateFile: URL
    private var state: JSONDict
    private let lock = NSRecursiveLock()
    let generations = ["daily", "weekly", "monthly"]

    init(store: FlightStore, appVersion: String, clock: (() -> Double)? = nil) {
        self.store = store
        self.appVersion = appVersion
        self.clock = clock ?? store.clock
        dir = store.root.appendingPathComponent("backups")
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        stateFile = dir.appendingPathComponent("state.json")
        state = JSON.dict(try? Data(contentsOf: stateFile)) ?? [:]
    }

    func file(_ gen: String) -> URL { dir.appendingPathComponent("\(gen).zip") }
    private func exists(_ u: URL) -> Bool { FileManager.default.fileExists(atPath: u.path) }
    private func gen(_ g: String) -> JSONDict? { state[g] as? JSONDict }
    private func num(_ o: JSONDict?, _ k: String) -> Double { (o?[k] as? NSNumber)?.doubleValue ?? 0 }
    private func sync<T>(_ f: () -> T) -> T { lock.lock(); store.lock.lock(); defer { store.lock.unlock(); lock.unlock() }; return f() }

    // MARK: making a backup

    /// Make a new daily backup if anything changed since the last one (or `force`).
    @discardableResult func backupIfChanged(force: Bool = false) -> Result {
        sync {
            let adopted = store.adoptUntracked()
            let seq = store.manifest.currentSeq
            let problem = state["problem"] as? String ?? ""
            if !force && adopted == 0 && exists(file("daily")) && gen("daily") != nil &&
                Int(num(gen("daily"), "seq")) == seq && problem.isEmpty {
                return Result(ok: true, made: false, message: "Backup is up to date")
            }
            if store.count() == 0 && !exists(file("daily")) { return Result(ok: true, made: false, message: "No flights to back up yet") }

            let problems = check()
            state["last_check"] = clock()
            if !problems.isEmpty {
                state["problem"] = problems[0] + (problems.count > 1 ? " (and \(problems.count - 1) more)" : "")
                state["problem_list"] = Array(problems.prefix(30))
                state["problem_t"] = clock()
                save()
                return Result(ok: false, made: false, message: state["problem"] as? String ?? "")
            }

            let (zip, expected) = writeZip()
            let tmp = dir.appendingPathComponent("new.zip.tmp")
            do { try zip.write(to: tmp) } catch { return fail("Could not write the backup: \(error.localizedDescription)") }
            guard verifyZip(tmp, expected) else {
                try? FileManager.default.removeItem(at: tmp)
                return fail("The new backup did not read back correctly - kept the old ones")
            }
            rotate()
            try? FileManager.default.removeItem(at: file("daily"))
            do { try FileManager.default.moveItem(at: tmp, to: file("daily")) } catch { return fail("Could not store the new backup") }
            let size = ((try? FileManager.default.attributesOfItem(atPath: file("daily").path))?[.size] as? NSNumber)?.intValue ?? 0
            state["daily"] = ["t": clock(), "seq": seq, "flights": store.count(), "size": size]
            if state["first_t"] == nil { state["first_t"] = clock() }
            state.removeValue(forKey: "problem"); state.removeValue(forKey: "problem_list"); state.removeValue(forKey: "problem_t")
            save()
            return Result(ok: true, made: true, message: "Backup made: \(store.count()) flights")
        }
    }

    private func fail(_ msg: String) -> Result {
        state["problem"] = msg; state["problem_list"] = [msg]; state["problem_t"] = clock()
        save()
        return Result(ok: false, made: false, message: msg)
    }

    /// Everything that must be true before a backup may replace an older one.
    func check() -> [String] {
        sync {
            var out: [String] = []
            for (rel, e) in store.manifest.entries().sorted(by: { $0.key < $1.key }) {
                guard let bytes = try? Data(contentsOf: store.file(rel)) else {
                    out.append(FileManager.default.fileExists(atPath: store.file(rel).path) ? "\(rel) can't be read" : "\(rel) is missing from the phone")
                    continue
                }
                if bytes.count != e.size || FlightStore.sha256(bytes) != e.sha { out.append("\(rel) has changed since it arrived"); continue }
                var bad = false
                if rel.hasSuffix(".json") { bad = (try? JSONSerialization.jsonObject(with: bytes, options: [.fragmentsAllowed])) == nil }
                else if rel.hasSuffix(".csv") { bad = bytes.isEmpty || !bytes.prefix(4096).contains(0x0A) }
                else if rel.hasSuffix(".gz") { bad = Deflate.gunzip(bytes) == nil }
                if bad { out.append("\(rel) is damaged") }
            }
            if let prev = readBackupInfo(file("daily")) {
                let have = Set(store.keys()), deleted = store.deletedKeys()
                let when = prev["created"] as? String ?? ""
                for case let k as String in prev["flights"] as? [Any] ?? [] where !have.contains(k) && !deleted.contains(k) {
                    out.append("flight \(k) (in the backup of \(when)) is missing from the phone")
                }
            }
            return out
        }
    }

    /// The zip, and name -> SHA-256 of every file in it (for the read-back check).
    private func writeZip() -> (Data, [String: String]) {
        var z = ZipWriter()
        var expected: [String: String] = [:]
        let now = Date(timeIntervalSince1970: clock() / 1000)
        func put(_ name: String, _ b: Data) { z.add(name: name, bytes: b, date: now); expected[name] = FlightStore.sha256(b) }
        put("README.txt", Data(Self.readme.utf8))
        var files: JSONDict = [:]
        for rel in store.manifest.entries().keys.sorted() {
            guard let b = try? Data(contentsOf: store.file(rel)) else { continue }
            put(rel, b)
            files[rel] = ["sha256": expected[rel]!, "size": b.count]
        }
        var info: JSONDict = ["format": 1, "app": "JetTrace RC", "app_version": appVersion,
                              "created": iso(clock()), "flights": store.keys(),
                              "deleted": store.deletedKeys().sorted(), "files": files]
        if let p = phone?() { info["phone"] = p }
        put(Self.info, JSON.data(info))
        return (z.finish(), expected)
    }

    private func verifyZip(_ f: URL, _ expected: [String: String]) -> Bool {
        guard let d = try? Data(contentsOf: f), let z = ZipReader(d) else { return false }
        for (name, sha) in expected {
            guard let b = z.read(name), FlightStore.sha256(b) == sha else { return false }
        }
        return JSON.dict(z.read(Self.info)) != nil
    }

    private func readBackupInfo(_ f: URL) -> JSONDict? {
        guard let d = try? Data(contentsOf: f), let z = ZipReader(d) else { return nil }
        return JSON.dict(z.read(Self.info))
    }

    /// Move the outgoing daily on to weekly (and weekly on to monthly) when they are due.
    private func rotate() {
        let now = clock()
        guard let d = gen("daily"), exists(file("daily")) else { return }
        let w = gen("weekly"), m = gen("monthly")
        let haveW = w != nil && exists(file("weekly")), haveM = m != nil && exists(file("monthly"))
        let weeklyDue = !haveW || num(d, "t") - num(w, "t") >= Self.week
        if !weeklyDue { return }
        let fm = FileManager.default
        if haveW && (!haveM || now - num(m, "t") >= Self.month) {
            try? fm.removeItem(at: file("monthly"))
            if (try? fm.moveItem(at: file("weekly"), to: file("monthly"))) != nil { state["monthly"] = w }
        }
        try? fm.removeItem(at: file("weekly"))
        if (try? fm.moveItem(at: file("daily"), to: file("weekly"))) != nil { state["weekly"] = d }
    }

    // MARK: status, reminder, getting it off the phone

    func status() -> JSONDict {
        sync {
            var o: JSONDict = [:]
            for g in generations {
                if let s = gen(g), exists(file(g)) {
                    let kb = (((try? FileManager.default.attributesOfItem(atPath: file(g).path))?[.size] as? NSNumber)?.intValue ?? 0) / 1024
                    o[g] = ["t": num(s, "t"), "date": pretty(num(s, "t")), "flights": Int(num(s, "flights")), "kb": kb]
                }
            }
            let copied = num(state, "copied_t")
            o["copied_t"] = copied
            o["copied"] = copied > 0 ? pretty(copied) : ""
            o["copied_how"] = state["copied_how"] as? String ?? ""
            o["new_since_copy"] = newSinceCopy()
            o["flights"] = store.count()
            o["up_to_date"] = Int(num(gen("daily"), "seq")) == store.manifest.currentSeq
            o["problem"] = state["problem"] as? String ?? ""
            o["problem_list"] = state["problem_list"] as? [Any] ?? []
            let pt = num(state, "problem_t")
            o["problem_date"] = pt > 0 ? pretty(pt) : ""
            o["reminder"] = reminderText() ?? ""
            return o
        }
    }

    func newSinceCopy() -> Int { store.manifest.arrivedSince(num(state, "copied_t")) }

    /// Text for the "copy your flights off this phone" prompt, or nil if not due.
    func reminderText() -> String? {
        sync {
            let now = clock()
            if now < num(state, "snooze_until") { return nil }
            let n = newSinceCopy()
            if n == 0 { return nil }
            let copied = num(state, "copied_t")
            let since = copied > 0 ? copied : num(state, "first_t")
            let days = since > 0 ? Int((now - since) / Self.day) : 0
            if n < Self.remindFlights && days < Self.remindDays { return nil }
            if copied == 0 { return "Your flights have never been copied off this phone (\(n) flights)." }
            if n >= Self.remindFlights { return "\(n) flights have been added since you last copied your flights off this phone." }
            return "It's \(days) days since you last copied your flights off this phone (\(n) new since)."
        }
    }
    func snooze(days: Int) { sync { state["snooze_until"] = clock() + Double(days) * Self.day; save() } }

    /// A dated copy of the newest backup for sharing or saving (made fresh first if due).
    func exportCopy(into folder: URL) -> URL? {
        sync {
            backupIfChanged()
            guard exists(file("daily")) else { return nil }
            try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            let f = DateFormatter(); f.dateFormat = "yyyy-MM-dd"; f.locale = Locale(identifier: "en_GB")
            let t = num(gen("daily"), "t")
            let out = folder.appendingPathComponent("JetTraceRC-backup-\(f.string(from: Date(timeIntervalSince1970: (t > 0 ? t : clock()) / 1000))).zip")
            try? FileManager.default.removeItem(at: out)
            guard (try? FileManager.default.copyItem(at: file("daily"), to: out)) != nil else { return nil }
            return out
        }
    }
    func markCopied(_ how: String) {
        sync { state["copied_t"] = clock(); state["copied_how"] = how; state.removeValue(forKey: "snooze_until"); save() }
    }

    /// The owner says the phone's files are right as they are: fingerprint them again, and
    /// count flights missing since the last backup as deleted.
    @discardableResult func acceptCurrentFiles() -> Result {
        sync {
            for rel in store.manifest.entries().keys {
                if let b = try? Data(contentsOf: store.file(rel)) { store.manifest.record(rel, sha: FlightStore.sha256(b), size: b.count) }
                else { store.manifest.forget(rel) }
            }
            if let prev = readBackupInfo(file("daily")) {
                let have = Set(store.keys())
                for case let k as String in prev["flights"] as? [Any] ?? [] where !have.contains(k) { store.manifest.flightDeleted(k) }
            }
            store.flush()
            state.removeValue(forKey: "problem"); state.removeValue(forKey: "problem_list"); state.removeValue(forKey: "problem_t")
            save()
            return backupIfChanged(force: true)
        }
    }

    // MARK: restore

    /// Reads a backup file and adds everything the phone hasn't got. Nothing on the phone is
    /// replaced. The whole file is checked against its own fingerprints first.
    func restore(_ data: Data) -> RestoreResult {
        sync {
            guard let z = ZipReader(data) else { return RestoreResult(ok: false, message: "That file can't be read as a JetTrace RC backup.") }
            guard let info = JSON.dict(z.read(Self.info)) else { return RestoreResult(ok: false, message: "That isn't a JetTrace RC backup file.") }
            var files: [String: Data] = [:]
            var damaged: [String] = []
            // Every entry must read with its own CRC, README included (as Android's reader does).
            for name in z.names where z.read(name) == nil { damaged.append(name) }
            for (rel, v) in info["files"] as? JSONDict ?? [:] {
                guard !rel.contains(".."), !rel.hasPrefix("/") else { continue }
                if let b = z.read(rel), FlightStore.sha256(b) == ((v as? JSONDict)?["sha256"] as? String ?? "") { files[rel] = b }
                else if !damaged.contains(rel) { damaged.append(rel) }
            }
            if !damaged.isEmpty {
                return RestoreResult(ok: false, message: "The backup file is damaged (\(damaged.count) files don't match, e.g. \(damaged.sorted()[0])). Nothing was changed - try another backup.")
            }
            var added = 0, already = 0
            for case let k as String in info["flights"] as? [Any] ?? [] where FlightStore.safeKey(k) {
                guard let j = files["flights/\(k).json"] else { continue }
                let wasThere = store.hasJson(k)
                store.manifest.undelete(k)       // restoring it = the owner wants it back
                if !wasThere, let o = JSON.dict(j) { store.putJson(k, o) }
                if let c = files["flights/\(k).csv"], !store.hasCsv(k) { store.putCsv(k, c) }
                if let r = files["flights/\(k).raw.gz"], !store.hasRaw(k) { store.putRaw(k, r) }
                if wasThere { already += 1 } else { added += 1 }
            }
            if let theirs = JSON.dict(files["helis.json"]) {
                let mine = store.helis()
                let add = theirs.filter { mine[$0.key] == nil }
                if !add.isEmpty { store.putHelis(add) }
            }
            if let theirs = JSON.dict(files["heliinfo.json"]) {
                let mine = store.heliInfo()
                let add = theirs.filter { mine[$0.key] == nil }
                if !add.isEmpty { store.putHeliInfo(add) }
            }
            let notes = JSON.dict(files["notes.json"]).map { store.addNotes($0) } ?? 0
            for (rel, b) in files where rel.hasPrefix("photos/") && rel.hasSuffix(".b64") {
                let serial = String(rel.dropFirst("photos/".count).dropLast(4))
                if store.photoLen(serial) == 0 { store.putPhoto(serial, b) }
            }
            store.flush()
            if added > 0 { backupIfChanged() }
            var msg: String
            if added == 0 && already > 0 { msg = "All \(already) flights in that backup are already on this phone." }
            else if already > 0 { msg = "Restored \(added) flights (\(already) were already on this phone)." }
            else { msg = "Restored \(added) flights." }
            if notes > 0 { msg += " Notes added for \(notes) flight\(notes == 1 ? "" : "s")." }
            return RestoreResult(ok: true, message: msg, flightsAdded: added, phone: info["phone"] as? JSONDict)
        }
    }

    // MARK: helpers

    private func save() { try? JSON.data(state).write(to: stateFile, options: .atomic) }
    private func iso(_ t: Double) -> String {
        let f = DateFormatter(); f.locale = Locale(identifier: "en_US_POSIX"); f.timeZone = TimeZone(identifier: "UTC")
        f.dateFormat = "yyyy-MM-dd'T'HH:mm:ss'Z'"
        return f.string(from: Date(timeIntervalSince1970: t / 1000))
    }
    private func pretty(_ t: Double) -> String {
        let f = DateFormatter(); f.locale = Locale(identifier: "en_GB"); f.dateFormat = "d MMM yyyy HH:mm"
        return f.string(from: Date(timeIntervalSince1970: t / 1000))
    }

    static let readme = """
    JetTrace RC backup
    ====================
    Everything the JetTrace RC app keeps on the phone: every flight downloaded from the
    logger, model names, service details, model photos and your notes.

      flights/<key>.json    a flight's summary (key = ECU serial - run number)
      flights/<key>.csv     the flight's second-by-second log (opens in Excel)
      flights/<key>.raw.gz  the complete log as the ECU sent it (any unzip tool opens it)
      helis.json            model names, by ECU serial
      heliinfo.json         service details per model
      notes.json            your notes on flights, and turbine types
      photos/<serial>.b64   model photos (JPEG, base64 text)
      backup.json           what is in this backup, with a fingerprint of every file

    To put it back: JetTrace RC app > Settings > Backups > Restore backup, then pick this
    file. Flights already on the phone are kept; the rest are added. A backup made on an
    iPhone restores on Android and the other way round.

    """
}
