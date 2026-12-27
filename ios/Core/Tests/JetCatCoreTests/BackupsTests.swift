// JetTrace RC iPhone app :: BackupsTests.swift
//
// The same checks as the Android app's BackupsTest.kt: fingerprints, the three generations,
// refusing to back up damaged or lost files, deliberate deletions, restore onto a new phone,
// plus zip/gzip round trips and reading a zip written with data descriptors (Android's).
// GPL-3.0-or-later.

import XCTest
@testable import JetCatCore

final class BackupsTests: XCTestCase {
    var now: Double = 1_780_000_000_000
    let day = Backups.day

    func tmp() -> URL {
        let u = FileManager.default.temporaryDirectory.appendingPathComponent("jcl-" + UUID().uuidString)
        try! FileManager.default.createDirectory(at: u, withIntermediateDirectories: true)
        return u
    }
    func store(_ root: URL? = nil) -> FlightStore { FlightStore(root: root ?? tmp()) { [unowned self] in self.now } }
    func backups(_ s: FlightStore, _ v: String = "test") -> Backups { Backups(store: s, appVersion: v) }

    func addFlight(_ s: FlightStore, _ key: String, raw: Bool = true) {
        s.putJson(key, ["key": key, "serial": String(key.prefix { $0 != "-" }), "last_run": ["flight_s": 300]])
        s.putCsv(key, Data("t,rpm,egt\n1,1000,500\n2,2000,600\n".utf8))
        if raw { s.putRaw(key, Deflate.gzip(Data(String(repeating: "DATA START\n1,2,3\nDATA END\n", count: 20).utf8))!) }
    }

    func testGzipAndZipRoundTrip() {
        let text = Data(String(repeating: "123,4567,-8,900\n", count: 500).utf8)
        let g = Deflate.gzip(text)!
        XCTAssertLessThan(g.count, text.count / 4)
        XCTAssertEqual(Deflate.gunzip(g), text)
        var bad = g; bad[bad.count / 2] ^= 0x40
        XCTAssertNil(Deflate.gunzip(bad))
        XCTAssertEqual(Deflate.crc32(Data("123456789".utf8)), 0xCBF43926)

        var z = ZipWriter()
        z.add(name: "a.txt", bytes: text)
        z.add(name: "dir/b.bin", bytes: Data([1, 2, 3]))   // too small to compress: stored
        z.add(name: "empty", bytes: Data())
        let zip = z.finish()
        let r = ZipReader(zip)!
        XCTAssertEqual(r.read("a.txt"), text)
        XCTAssertEqual(r.read("dir/b.bin"), Data([1, 2, 3]))
        XCTAssertEqual(r.read("empty"), Data())
        XCTAssertNil(r.read("missing"))
        XCTAssertNil(ZipReader(Data("hello".utf8)))
    }

    /// A zip as Java's ZipOutputStream writes it: sizes and CRC in a data descriptor after
    /// the data, zeros in the local header. The Android app's backups look like this.
    func testReadsZipWithDataDescriptors() {
        let content = Data(String(repeating: "flight,data\n", count: 100).utf8)
        let deflated = Deflate.compress(content)!
        let name = Data("flights/1-1.csv".utf8)
        var d = Data()
        d.appendLE32(0x04034b50); d.appendLE16(20); d.appendLE16(0x0808); d.appendLE16(8)
        d.appendLE16(0); d.appendLE16(0x21); d.appendLE32(0); d.appendLE32(0); d.appendLE32(0)
        d.appendLE16(UInt16(name.count)); d.appendLE16(0); d.append(name); d.append(deflated)
        d.appendLE32(0x08074b50); d.appendLE32(Deflate.crc32(content)); d.appendLE32(UInt32(deflated.count)); d.appendLE32(UInt32(content.count))
        let cd = UInt32(d.count)
        var c = Data()
        c.appendLE32(0x02014b50); c.appendLE16(20); c.appendLE16(20); c.appendLE16(0x0808); c.appendLE16(8)
        c.appendLE16(0); c.appendLE16(0x21); c.appendLE32(Deflate.crc32(content)); c.appendLE32(UInt32(deflated.count)); c.appendLE32(UInt32(content.count))
        c.appendLE16(UInt16(name.count)); c.appendLE16(0); c.appendLE16(0); c.appendLE16(0); c.appendLE16(0); c.appendLE32(0); c.appendLE32(0)
        c.append(name)
        d.append(c)
        d.appendLE32(0x06054b50); d.appendLE16(0); d.appendLE16(0); d.appendLE16(1); d.appendLE16(1)
        d.appendLE32(UInt32(c.count)); d.appendLE32(cd); d.appendLE16(0)
        XCTAssertEqual(ZipReader(d)?.read("flights/1-1.csv"), content)
    }

    func testBackupMadeAndOnlyWhenChanged() {
        let s = store(), b = backups(s)
        addFlight(s, "3934-0001"); addFlight(s, "3934-0002")
        let r = b.backupIfChanged()
        XCTAssertTrue(r.ok && r.made, r.message)
        let z = ZipReader(try! Data(contentsOf: b.file("daily")))!
        XCTAssertNotNil(z.read("flights/3934-0001.csv"))
        XCTAssertNotNil(z.read("flights/3934-0002.raw.gz"))
        XCTAssertNotNil(z.read("backup.json"))
        XCTAssertFalse(b.backupIfChanged().made)
        addFlight(s, "3934-0003")
        XCTAssertTrue(b.backupIfChanged().made)
    }

    func testGenerationsSpreadOut() {
        let s = store(), b = backups(s)
        var n = 1
        func flightAndBackup() { addFlight(s, String(format: "3934-%04d", n)); n += 1; XCTAssertTrue(b.backupIfChanged().made) }
        func t(_ g: String) -> Double { ((b.status()[g] as? JSONDict)?["t"] as? NSNumber)?.doubleValue ?? -1 }
        flightAndBackup()
        XCTAssertTrue(FileManager.default.fileExists(atPath: b.file("daily").path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: b.file("weekly").path))
        now += 3_600_000; flightAndBackup()
        let weekly0 = t("weekly")
        for _ in 1...6 { now += day; flightAndBackup() }
        XCTAssertEqual(weekly0, t("weekly"))
        var days = 0
        while !FileManager.default.fileExists(atPath: b.file("monthly").path) { now += day; flightAndBackup(); days += 1; XCTAssertLessThanOrEqual(days, 3); if days > 3 { break } }
        XCTAssertEqual(weekly0, t("monthly"))
        for _ in 1...20 { now += day; flightAndBackup() }
        XCTAssertEqual(weekly0, t("monthly"))
        for _ in 1...15 { now += day; flightAndBackup() }
        XCTAssertGreaterThan(t("monthly"), weekly0)
        XCTAssertGreaterThan(t("daily"), t("weekly"))
        XCTAssertGreaterThan(t("weekly"), t("monthly"))
    }

    func testDamagedFileStopsBackups() {
        let root = tmp(), s = store(root), b = backups(s)
        addFlight(s, "3934-0001"); addFlight(s, "3934-0002")
        XCTAssertTrue(b.backupIfChanged().made)
        let before = try! Data(contentsOf: b.file("daily"))
        try! Data("t,rpm\n1,99999\n".utf8).write(to: root.appendingPathComponent("flights/3934-0001.csv"))
        addFlight(s, "3934-0003")
        let r = b.backupIfChanged()
        XCTAssertFalse(r.ok)
        XCTAssertTrue(r.message.contains("3934-0001.csv"), r.message)
        XCTAssertEqual(before, try! Data(contentsOf: b.file("daily")))
        XCTAssertFalse((b.status()["problem"] as? String ?? "").isEmpty)
        XCTAssertTrue(b.acceptCurrentFiles().ok)
        XCTAssertEqual(b.status()["problem"] as? String, "")
    }

    func testLostFlightStopsBackupsButDeletionDoesNot() {
        let root = tmp(), s = store(root), b = backups(s)
        addFlight(s, "3934-0001"); addFlight(s, "3934-0002")
        XCTAssertTrue(b.backupIfChanged().made)
        s.deleteFlight("3934-0001")
        XCTAssertTrue(b.backupIfChanged().ok)
        s.putJson("3934-0001", ["key": "3934-0001"])
        XCTAssertFalse(s.hasJson("3934-0001"))
        try? FileManager.default.removeItem(at: root.appendingPathComponent("flights/3934-0002.json"))
        try? FileManager.default.removeItem(at: root.appendingPathComponent("flights/3934-0002.csv"))
        let r = b.backupIfChanged(force: true)
        XCTAssertFalse(r.ok)
        XCTAssertTrue(r.message.contains("3934-0002"), r.message)
    }

    func testDamagedGzipIsCaught() {
        let s = store(), b = backups(s)
        s.putJson("1-1", ["key": "1-1"])
        s.putRaw("1-1", Data("not gzip at all".utf8))
        XCTAssertFalse(b.backupIfChanged().ok)
    }

    func testNotesTravelWithTheBackup() {
        func note(_ t: String) -> JSONDict { ["flight": ["t": t]] }
        func text(_ s: FlightStore, _ k: String) -> String? {
            (((s.notes()["flights"] as? JSONDict)?[k] as? JSONDict)?["flight"] as? JSONDict)?["t"] as? String
        }
        let s = store(), b = backups(s)
        addFlight(s, "3934-0001"); addFlight(s, "3934-0002")
        XCTAssertTrue(b.backupIfChanged().made)
        let mine: JSONDict = ["flights": ["3934-0001": note("windy"), "3934-0002": note("calm")], "turbines": ["3934": "JetCat PHT3"]]
        s.putNotes(mine)
        XCTAssertTrue(b.backupIfChanged().made)            // a note alone makes a new backup
        s.putNotes(mine)
        XCTAssertFalse(b.backupIfChanged().made)           // unchanged
        let out = b.exportCopy(into: tmp())!

        let s2 = store(), b2 = backups(s2)
        s2.putNotes(["flights": ["3934-0002": note("mine")]])
        let r = b2.restore(try! Data(contentsOf: out))
        XCTAssertTrue(r.ok && r.message.hasSuffix("Notes added for 1 flight."), r.message)
        XCTAssertEqual(text(s2, "3934-0001"), "windy")
        XCTAssertEqual(text(s2, "3934-0002"), "mine")      // this phone's own note is kept
        XCTAssertEqual((s2.notes()["turbines"] as? JSONDict)?["3934"] as? String, "JetCat PHT3")
        XCTAssertTrue(b2.backupIfChanged().ok)
    }

    func testRestoreOntoNewPhone() {
        let s = store(), b = backups(s, "1.2.0")
        addFlight(s, "3934-0001"); addFlight(s, "3934-0002"); addFlight(s, "1111-0007", raw: false)
        s.putHelis(["3934": "BO 105"])
        s.putHeliInfo(["3934": ["service_h": 44.0, "photo_len": 8]])
        s.putPhoto("3934", Data("QUJDREVGR0g=".utf8))
        XCTAssertTrue(b.backupIfChanged().made)
        let out = b.exportCopy(into: tmp())!
        XCTAssertTrue(out.lastPathComponent.hasPrefix("JetTraceRC-backup-"))

        let s2 = store(), b2 = backups(s2, "1.2.0")
        addFlight(s2, "3934-0002")
        let r = b2.restore(try! Data(contentsOf: out))
        XCTAssertTrue(r.ok, r.message)
        XCTAssertEqual(r.flightsAdded, 2)
        XCTAssertTrue(s2.hasCsv("3934-0001") && s2.hasRaw("3934-0001"))
        XCTAssertEqual(s2.helis()["3934"] as? String, "BO 105")
        XCTAssertEqual(((s2.heliInfo()["3934"] as? JSONDict)?["service_h"] as? NSNumber)?.doubleValue, 44.0)
        XCTAssertEqual(s2.photo("3934"), Data("QUJDREVGR0g=".utf8))
        XCTAssertTrue(b2.backupIfChanged().ok)
        let r2 = b2.restore(try! Data(contentsOf: out))
        XCTAssertTrue(r2.ok); XCTAssertEqual(r2.flightsAdded, 0)
    }

    func testDamagedBackupFileIsRefused() {
        let s = store(), b = backups(s)
        addFlight(s, "3934-0001")
        XCTAssertTrue(b.backupIfChanged().made)
        let good = try! Data(contentsOf: b.file("daily"))
        let s2 = store(), b2 = backups(s2)
        // damage the stored data of a flight file, then of the README
        for name in ["flights/3934-0001.raw.gz", "README.txt"] {
            var bytes = good
            let e = ZipReader(good)!.entries[name]!
            bytes[e.dataStart + e.csize / 2] ^= 0x55
            XCTAssertFalse(b2.restore(bytes).ok, name)
            XCTAssertEqual(s2.count(), 0)
        }
        XCTAssertFalse(b2.restore(Data("hello".utf8)).ok)
    }

    func testReminderAfterTwentyFlightsOrThirtyDays() {
        let s = store(), b = backups(s)
        addFlight(s, "1-1"); b.backupIfChanged()
        XCTAssertNil(b.reminderText())
        for i in 2...20 { addFlight(s, "1-\(i)") }
        XCTAssertNotNil(b.reminderText())
        b.markCopied("shared")
        XCTAssertNil(b.reminderText())
        now += 1000; addFlight(s, "1-21")
        XCTAssertEqual(b.newSinceCopy(), 1)
        XCTAssertNil(b.reminderText())
        now += 31 * day
        XCTAssertNotNil(b.reminderText())
        b.snooze(days: 3)
        XCTAssertNil(b.reminderText())
        now += 4 * day
        XCTAssertNotNil(b.reminderText())
    }

    func testManifestSurvivesRestartAndJournalCompaction() {
        let root = tmp()
        let s = store(root)
        for i in 1...600 { addFlight(s, "9-\(i)") }
        s.deleteFlight("9-5")
        s.flush()
        let s2 = store(root)
        XCTAssertEqual(s.manifest.currentSeq, s2.manifest.currentSeq)
        XCTAssertTrue(s2.isDeleted("9-5"))
        XCTAssertNotNil(s2.manifest.entry("flights/9-7.raw.gz"))
        XCTAssertEqual(s2.adoptUntracked(), 0)
        XCTAssertTrue(backups(s2).check().isEmpty)
    }

    func testExistingFilesAdopted() {
        let root = tmp()
        try! FileManager.default.createDirectory(at: root.appendingPathComponent("flights"), withIntermediateDirectories: true)
        try! Data("{\"key\":\"3934-0555\"}".utf8).write(to: root.appendingPathComponent("flights/3934-0555.json"))
        try! Data("t,rpm\n1,2\n".utf8).write(to: root.appendingPathComponent("flights/3934-0555.csv"))
        let s = store(root)
        XCTAssertFalse(s.holds("3934-0555"))
        s.markAbsent("3934-0555", "raw")
        XCTAssertTrue(s.holds("3934-0555"))
        let r = backups(s).backupIfChanged()
        XCTAssertTrue(r.made, r.message)
    }
}
