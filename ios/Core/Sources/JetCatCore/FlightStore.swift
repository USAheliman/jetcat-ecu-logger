// JetTrace RC iPhone app :: FlightStore.swift
//
// The phone is the master copy of every flight (Swift twin of the Android app's
// FlightStore.kt). The logger keeps recent flights in full and, when its memory gets full,
// removes the oldest flights the phone has confirmed it holds. Files, under `root`:
//   flights/<key>.json     the flight's summary, as /api/flights.json lists it
//   flights/<key>.csv      the last run, as /api/flight.csv?key=<key> returns it
//   flights/<key>.raw.gz   the complete ECU log dump, gzip (firmware 1.2+)
//   helis.json             ECU serial -> model name
//   heliinfo.json          service details per model (copy of the logger's)
//   photos/<serial>.b64    model photos, base64 JPEG as the logger sends them
// Every file written here is fingerprinted (SHA-256) in a manifest, so a backup is only
// made when every file still matches its fingerprint (Backups.swift). Deliberate deletions
// are recorded too, so they are not mistaken for lost files.
// GPL-3.0-or-later.

import Foundation
import CryptoKit

typealias JSONDict = [String: Any]

enum JSON {
    /// Deterministic text (sorted keys), so the same object always gives the same bytes.
    static func data(_ o: Any) -> Data {
        (try? JSONSerialization.data(withJSONObject: o, options: [.sortedKeys, .fragmentsAllowed])) ?? Data("{}".utf8)
    }
    static func text(_ o: Any) -> String { String(decoding: data(o), as: UTF8.self) }
    static func dict(_ d: Data?) -> JSONDict? {
        guard let d else { return nil }
        return (try? JSONSerialization.jsonObject(with: d)) as? JSONDict
    }
    static func array(_ d: Data?) -> [Any]? {
        guard let d else { return nil }
        return (try? JSONSerialization.jsonObject(with: d)) as? [Any]
    }
}

final class FlightStore {
    let root: URL
    let clock: () -> Double            // milliseconds since 1970
    let manifest: Manifest
    private let dir: URL
    private let photoDir: URL
    private let helisFile: URL
    private let heliInfoFile: URL
    /// The pilot's notes and turbine types from the pages (Ask an AI), as Android's notes.json.
    private let notesFile: URL
    let lock = NSRecursiveLock()
    private let fm = FileManager.default

    init(root: URL, clock: @escaping () -> Double = { Date().timeIntervalSince1970 * 1000 }) {
        self.root = root
        self.clock = clock
        dir = root.appendingPathComponent("flights")
        photoDir = root.appendingPathComponent("photos")
        helisFile = root.appendingPathComponent("helis.json")
        heliInfoFile = root.appendingPathComponent("heliinfo.json")
        notesFile = root.appendingPathComponent("notes.json")
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        try? FileManager.default.createDirectory(at: photoDir, withIntermediateDirectories: true)
        manifest = Manifest(root: root, clock: clock)
    }

    private func sync<T>(_ f: () -> T) -> T { lock.lock(); defer { lock.unlock() }; return f() }

    static func safeKey(_ k: String) -> Bool {
        !k.isEmpty && k.count <= 32 && k.allSatisfy { $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "-" || $0 == "_") }
    }
    static func safeSerial(_ s: String) -> Bool { !s.isEmpty && s.count <= 10 && s.allSatisfy { $0.isASCII && $0.isNumber } }

    func file(_ rel: String) -> URL { root.appendingPathComponent(rel) }
    private func isFile(_ u: URL) -> Bool {
        var d: ObjCBool = false
        return fm.fileExists(atPath: u.path, isDirectory: &d) && !d.boolValue
    }

    func hasJson(_ k: String) -> Bool { sync { Self.safeKey(k) && isFile(dir.appendingPathComponent("\(k).json")) } }
    func hasCsv(_ k: String) -> Bool { sync { Self.safeKey(k) && isFile(dir.appendingPathComponent("\(k).csv")) } }
    func hasRaw(_ k: String) -> Bool { sync { Self.safeKey(k) && isFile(dir.appendingPathComponent("\(k).raw.gz")) } }

    func putJson(_ k: String, _ flight: JSONDict) {
        sync {
            guard Self.safeKey(k), !manifest.isDeleted(k) else { return }
            let bytes = JSON.data(flight)
            let f = dir.appendingPathComponent("\(k).json")
            if let old = try? Data(contentsOf: f), old == bytes { return }
            let isNew = !isFile(f)
            writeTracked("flights/\(k).json", bytes)
            if isNew { manifest.arrived(k) }
        }
    }
    func putCsv(_ k: String, _ csv: Data) {
        sync { if Self.safeKey(k), !csv.isEmpty, !manifest.isDeleted(k) { writeTracked("flights/\(k).csv", csv) } }
    }
    /// The raw ECU dump as gzip bytes (already checked by the caller).
    func putRaw(_ k: String, _ gz: Data) {
        sync { if Self.safeKey(k), !gz.isEmpty, !manifest.isDeleted(k) { writeTracked("flights/\(k).raw.gz", gz) } }
    }
    /// Forget the phone's copy of a flight's log so the next sync fetches it again.
    func dropCsv(_ k: String) { sync { if Self.safeKey(k) { deleteTracked("flights/\(k).csv") } } }
    func csv(_ k: String) -> Data? { sync { hasCsv(k) ? try? Data(contentsOf: dir.appendingPathComponent("\(k).csv")) : nil } }
    func raw(_ k: String) -> Data? { sync { hasRaw(k) ? try? Data(contentsOf: dir.appendingPathComponent("\(k).raw.gz")) : nil } }
    func json(_ k: String) -> JSONDict? { sync { hasJson(k) ? JSON.dict(try? Data(contentsOf: dir.appendingPathComponent("\(k).json"))) : nil } }

    func markAbsent(_ k: String, _ part: String) { sync { if Self.safeKey(k) { manifest.absent("\(k).\(part)") } } }
    func isAbsent(_ k: String, _ part: String) -> Bool { manifest.isAbsent("\(k).\(part)") }

    /// Everything about this flight the logger had is on the phone.
    func holds(_ k: String) -> Bool {
        sync { hasJson(k) && (hasCsv(k) || isAbsent(k, "csv")) && (hasRaw(k) || isAbsent(k, "raw")) }
    }

    /// The owner deleted this flight: remove the phone's copy and remember it was deliberate.
    @discardableResult func deleteFlight(_ k: String) -> Bool {
        sync {
            guard Self.safeKey(k) else { return false }
            let had = hasJson(k)
            manifest.flightDeleted(k)
            for ext in ["json", "csv", "raw.gz"] { deleteTracked("flights/\(k).\(ext)") }
            return had
        }
    }
    func isDeleted(_ k: String) -> Bool { manifest.isDeleted(k) }
    func deletedKeys() -> Set<String> { manifest.deletedKeys() }

    func keys() -> [String] {
        sync {
            ((try? fm.contentsOfDirectory(atPath: dir.path)) ?? [])
                .filter { $0.hasSuffix(".json") }.map { String($0.dropLast(5)) }.sorted()
        }
    }
    func count() -> Int { keys().count }

    /// All stored flights, as the array /api/flights.json would return.
    func allFlights() -> [Any] { sync { keys().compactMap { json($0) } } }

    /// The logger's list merged with the phone's copies: the logger's entry wins for a flight
    /// both have, flights only the phone still has are kept, deleted ones are hidden.
    func merged(_ fromLogger: [Any]) -> [Any] {
        sync {
            var seen = Set<String>()
            var out: [Any] = []
            for case let f as JSONDict in fromLogger {
                let k = f["key"] as? String ?? ""
                if manifest.isDeleted(k) { continue }
                seen.insert(k); out.append(f)
            }
            for case let f as JSONDict in allFlights() where !seen.contains(f["key"] as? String ?? "") { out.append(f) }
            return out
        }
    }

    func helis() -> JSONDict { sync { JSON.dict(try? Data(contentsOf: helisFile)) ?? [:] } }
    func putHelis(_ h: JSONDict) {
        sync {
            var m = helis()
            for (k, v) in h { m[k] = v }
            let bytes = JSON.data(m)
            if let old = try? Data(contentsOf: helisFile), old == bytes { return }
            writeTracked("helis.json", bytes)
        }
    }

    func heliInfo() -> JSONDict { sync { JSON.dict(try? Data(contentsOf: heliInfoFile)) ?? [:] } }
    /// The logger's service details: its entries replace the phone's; models only the phone
    /// knows (e.g. restored from a backup) are kept. `changed` = the model just edited: if the
    /// logger no longer lists it, its details were cleared. A photo is dropped only when the
    /// logger says that model has none.
    func putHeliInfo(_ o: JSONDict, changed: String? = nil) {
        sync {
            var m = heliInfo()
            for (k, v) in o { m[k] = v }
            if let c = changed, o[c] == nil { m.removeValue(forKey: c) }
            let bytes = JSON.data(m)
            if (try? Data(contentsOf: heliInfoFile)) != bytes { writeTracked("heliinfo.json", bytes) }
            for serial in photoSerials() {
                let e = m[serial] as? JSONDict
                let len = (e?["photo_len"] as? NSNumber)?.intValue ?? 0
                if (e != nil && len <= 0) || (e == nil && serial == changed) { deleteTracked("photos/\(serial).b64") }
            }
        }
    }
    func removePhoto(_ s: String) { sync { if Self.safeSerial(s) { deleteTracked("photos/\(s).b64") } } }
    func photo(_ s: String) -> Data? {
        sync { Self.safeSerial(s) ? try? Data(contentsOf: photoDir.appendingPathComponent("\(s).b64")) : nil }
    }
    func putPhoto(_ s: String, _ b64: Data) { sync { if Self.safeSerial(s), !b64.isEmpty { writeTracked("photos/\(s).b64", b64) } } }
    func photoLen(_ s: String) -> Int {
        sync {
            guard Self.safeSerial(s) else { return 0 }
            return ((try? fm.attributesOfItem(atPath: photoDir.appendingPathComponent("\(s).b64").path))?[.size] as? NSNumber)?.intValue ?? 0
        }
    }
    func photoSerials() -> [String] {
        sync { ((try? fm.contentsOfDirectory(atPath: photoDir.path)) ?? []).filter { $0.hasSuffix(".b64") }.map { String($0.dropLast(4)) }.sorted() }
    }

    func notes() -> JSONDict { sync { JSON.dict(try? Data(contentsOf: notesFile)) ?? [:] } }
    /// Replaces the notes with the pages' copy.
    func putNotes(_ o: JSONDict) {
        sync {
            let bytes = JSON.data(o)
            if (try? Data(contentsOf: notesFile)) != bytes { writeTracked("notes.json", bytes) }
        }
    }
    /// Adds notes and turbine types this phone hasn't got (from a backup); returns how many flights' notes.
    @discardableResult func addNotes(_ theirs: JSONDict) -> Int {
        sync {
            var mine = notes(), n = 0, changed = false
            for part in ["flights", "turbines"] {
                guard let from = theirs[part] as? JSONDict else { continue }
                var to = mine[part] as? JSONDict ?? [:]
                for (k, v) in from where to[k] == nil {
                    to[k] = v; changed = true
                    if part == "flights" { n += 1 }
                }
                mine[part] = to
            }
            if changed { putNotes(mine) }
            return n
        }
    }

    /// Files the manifest doesn't know yet: fingerprint them now. Returns how many.
    @discardableResult func adoptUntracked() -> Int {
        sync {
            var all: [String] = []
            for n in (try? fm.contentsOfDirectory(atPath: dir.path)) ?? [] where !n.hasSuffix(".tmp") { all.append("flights/\(n)") }
            for n in (try? fm.contentsOfDirectory(atPath: photoDir.path)) ?? [] where n.hasSuffix(".b64") { all.append("photos/\(n)") }
            if isFile(helisFile) { all.append("helis.json") }
            if isFile(heliInfoFile) { all.append("heliinfo.json") }
            if isFile(notesFile) { all.append("notes.json") }
            var n = 0
            for rel in all where manifest.entry(rel) == nil {
                let k = String(rel.dropFirst("flights/".count).prefix { $0 != "." })
                if rel.hasPrefix("flights/") && manifest.isDeleted(k) { try? fm.removeItem(at: file(rel)); continue }
                guard let bytes = try? Data(contentsOf: file(rel)) else { continue }
                manifest.record(rel, sha: Self.sha256(bytes), size: bytes.count)
                if rel.hasPrefix("flights/") && rel.hasSuffix(".json") { manifest.arrived(k) }
                n += 1
            }
            manifest.flush()
            return n
        }
    }

    func flush() { manifest.flush() }

    private func writeTracked(_ rel: String, _ bytes: Data) {
        let f = file(rel)
        try? fm.createDirectory(at: f.deletingLastPathComponent(), withIntermediateDirectories: true)
        try? bytes.write(to: f, options: .atomic)
        manifest.record(rel, sha: Self.sha256(bytes), size: bytes.count)
    }
    private func deleteTracked(_ rel: String) {
        manifest.forget(rel)          // first: a file left behind is simply adopted again
        try? fm.removeItem(at: file(rel))
    }

    static func sha256(_ d: Data) -> String { SHA256.hash(data: d).map { String(format: "%02x", $0) }.joined() }
}

/// Fingerprints of every file the app keeps, plus deliberate deletions and when each flight
/// arrived. A snapshot (manifest.json) plus an append-only journal (manifest.log).
final class Manifest {
    struct Entry { let sha: String; let size: Int; let t: Double }
    private let snap: URL, log: URL
    private let clock: () -> Double
    private var files: [String: Entry] = [:]
    private var deleted: [String: Double] = [:]
    private var absentSet = Set<String>()
    private var arrivedAt: [String: Double] = [:]
    private var journalLines = 0
    private(set) var seq: Int = 0
    private let lock = NSRecursiveLock()

    init(root: URL, clock: @escaping () -> Double) {
        snap = root.appendingPathComponent("manifest.json")
        log = root.appendingPathComponent("manifest.log")
        self.clock = clock
        load()
    }
    private func sync<T>(_ f: () -> T) -> T { lock.lock(); defer { lock.unlock() }; return f() }

    private func load() {
        if let o = JSON.dict(try? Data(contentsOf: snap)) {
            seq = (o["seq"] as? NSNumber)?.intValue ?? 0
            for (k, v) in o["files"] as? JSONDict ?? [:] {
                if let e = v as? JSONDict, let h = e["h"] as? String {
                    files[k] = Entry(sha: h, size: (e["n"] as? NSNumber)?.intValue ?? 0, t: (e["t"] as? NSNumber)?.doubleValue ?? 0)
                }
            }
            for (k, v) in o["deleted"] as? JSONDict ?? [:] { deleted[k] = (v as? NSNumber)?.doubleValue ?? 0 }
            for a in o["absent"] as? [Any] ?? [] { if let s = a as? String { absentSet.insert(s) } }
            for (k, v) in o["arrived"] as? JSONDict ?? [:] { arrivedAt[k] = (v as? NSNumber)?.doubleValue ?? 0 }
        }
        if let text = try? String(contentsOf: log, encoding: .utf8) {
            for line in text.split(separator: "\n") {
                if let o = JSON.dict(Data(line.utf8)) { apply(o); journalLines += 1 }
            }
        }
    }

    private func apply(_ o: JSONDict) {
        seq = max(seq, (o["s"] as? NSNumber)?.intValue ?? 0)
        let t = (o["t"] as? NSNumber)?.doubleValue ?? 0
        switch o["op"] as? String ?? "" {
        case "put": if let p = o["p"] as? String, let h = o["h"] as? String { files[p] = Entry(sha: h, size: (o["n"] as? NSNumber)?.intValue ?? 0, t: t) }
        case "rm": if let p = o["p"] as? String { files.removeValue(forKey: p) }
        case "del": if let k = o["k"] as? String { deleted[k] = t }
        case "undel": if let k = o["k"] as? String { deleted.removeValue(forKey: k) }
        case "abs": if let p = o["p"] as? String { absentSet.insert(p) }
        case "arr": if let k = o["k"] as? String, arrivedAt[k] == nil { arrivedAt[k] = t }
        default: break
        }
    }

    // Each change is appended straight away (flush() syncs to disk).
    private func journal(_ o0: JSONDict) {
        var o = o0
        seq += 1
        if o["t"] == nil { o["t"] = clock() }
        o["s"] = seq
        apply(o)
        journalLines += 1
        var line = JSON.data(o); line.append(0x0A)
        if let h = try? FileHandle(forWritingTo: log) {
            h.seekToEndOfFile(); h.write(line); try? h.close()
        } else {
            try? line.write(to: log)
        }
    }

    func record(_ rel: String, sha: String, size: Int) {
        sync {
            if let old = files[rel], old.sha == sha, old.size == size { return }
            journal(["op": "put", "p": rel, "h": sha, "n": size])
        }
    }
    func forget(_ rel: String) { sync { if files[rel] != nil { journal(["op": "rm", "p": rel]) } } }
    func flightDeleted(_ k: String) { sync { journal(["op": "del", "k": k]) } }
    func undelete(_ k: String) { sync { if deleted[k] != nil { journal(["op": "undel", "k": k]) } } }
    func absent(_ p: String) { sync { if !absentSet.contains(p) { journal(["op": "abs", "p": p]) } } }
    func arrived(_ k: String, t: Double? = nil) {
        sync { if arrivedAt[k] == nil { journal(["op": "arr", "k": k, "t": t ?? clock()]) } }
    }

    func entry(_ rel: String) -> Entry? { sync { files[rel] } }
    func entries() -> [String: Entry] { sync { files } }
    func isDeleted(_ k: String) -> Bool { sync { deleted[k] != nil } }
    func deletedKeys() -> Set<String> { sync { Set(deleted.keys) } }
    func isAbsent(_ p: String) -> Bool { sync { absentSet.contains(p) } }
    func arrivedSince(_ t: Double) -> Int { sync { arrivedAt.filter { $0.value > t && deleted[$0.key] == nil }.count } }
    var currentSeq: Int { sync { seq } }

    /// Make the journal durable; fold it into the snapshot now and then.
    func flush() {
        sync {
            if let h = try? FileHandle(forWritingTo: log) { h.synchronizeFile(); try? h.close() }
            if journalLines > 2000 { compact() }
        }
    }

    private func compact() {
        var f: JSONDict = [:]
        for (k, e) in files { f[k] = ["h": e.sha, "n": e.size, "t": e.t] }
        let o: JSONDict = ["seq": seq, "files": f, "deleted": deleted, "absent": Array(absentSet).sorted(), "arrived": arrivedAt]
        try? JSON.data(o).write(to: snap, options: .atomic)
        try? FileManager.default.removeItem(at: log)
        journalLines = 0
    }
}
