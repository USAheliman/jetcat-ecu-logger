// JetTrace RC app :: BackupsTest.kt
//
// Backups and the phone's flight store, off the phone: fingerprints, the three generations,
// refusing to back up damaged or lost files, deliberate deletions, restore onto a new phone.
// GPL-3.0-or-later.
package com.usaheliman.jetcatlogger

import org.json.JSONObject
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNotNull
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test
import java.io.ByteArrayOutputStream
import java.io.File
import java.nio.file.Files
import java.util.zip.GZIPOutputStream
import java.util.zip.ZipFile

class BackupsTest {
    private var now = 1_780_000_000_000L
    private val day = Backups.DAY
    private fun tmp(): File = Files.createTempDirectory("jcl").toFile()
    private fun store(root: File = tmp()) = FlightStore(root) { now }
    private fun gz(s: String): ByteArray = ByteArrayOutputStream().also { o -> GZIPOutputStream(o).use { it.write(s.toByteArray()) } }.toByteArray()

    private fun addFlight(s: FlightStore, key: String, raw: Boolean = true) {
        s.putJson(key, JSONObject().put("key", key).put("serial", key.substringBefore('-')).put("last_run", JSONObject().put("flight_s", 300)))
        s.putCsv(key, "t,rpm,egt\n1,1000,500\n2,2000,600\n".toByteArray())
        if (raw) s.putRaw(key, gz("DATA START\n1,2,3\nDATA END\n"))
    }

    @Test fun backupMadeAndOnlyWhenChanged() {
        val s = store(); val b = Backups(s, "test") { now }
        addFlight(s, "3934-0001"); addFlight(s, "3934-0002")
        val r = b.backupIfChanged()
        assertTrue(r.message, r.ok && r.made)
        ZipFile(b.file("daily")).use { z ->
            assertNotNull(z.getEntry("flights/3934-0001.csv"))
            assertNotNull(z.getEntry("flights/3934-0002.raw.gz"))
            assertNotNull(z.getEntry("backup.json"))
        }
        assertFalse(b.backupIfChanged().made)             // nothing new
        addFlight(s, "3934-0003")
        assertTrue(b.backupIfChanged().made)
    }

    @Test fun generationsSpreadOut() {
        val s = store(); val b = Backups(s, "test") { now }
        var n = 1
        fun flightAndBackup() { addFlight(s, "3934-%04d".format(n++)); assertTrue(b.backupIfChanged().made) }
        flightAndBackup()                                // day 0: daily only
        assertTrue(b.file("daily").isFile); assertFalse(b.file("weekly").isFile)
        now += 3600_000; flightAndBackup()               // weekly = first backup
        val weekly0 = b.status().getJSONObject("weekly").getLong("t")
        for (i in 1..6) { now += day; flightAndBackup() } // within the week: weekly kept
        assertEquals(weekly0, b.status().getJSONObject("weekly").getLong("t"))
        assertFalse(b.file("monthly").isFile)
        var days = 0                                     // a week on: weekly moves to monthly
        while (!b.file("monthly").isFile) { now += day; flightAndBackup(); assertTrue(++days <= 3) }
        assertEquals(weekly0, b.status().getJSONObject("monthly").getLong("t"))
        val monthly0 = weekly0
        for (i in 1..20) { now += day; flightAndBackup() }
        assertEquals(monthly0, b.status().getJSONObject("monthly").getLong("t"))   // < 30 days: kept
        for (i in 1..15) { now += day; flightAndBackup() }
        assertTrue(b.status().getJSONObject("monthly").getLong("t") > monthly0)
        val st = b.status()
        assertTrue(st.getJSONObject("daily").getLong("t") > st.getJSONObject("weekly").getLong("t"))
        assertTrue(st.getJSONObject("weekly").getLong("t") > st.getJSONObject("monthly").getLong("t"))
    }

    @Test fun damagedFileStopsBackups() {
        val root = tmp(); val s = store(root); val b = Backups(s, "test") { now }
        addFlight(s, "3934-0001"); addFlight(s, "3934-0002")
        assertTrue(b.backupIfChanged().made)
        val before = b.file("daily").readBytes()
        File(root, "flights/3934-0001.csv").writeText("t,rpm\n1,99999\n")   // changed behind the app's back
        addFlight(s, "3934-0003")
        val r = b.backupIfChanged()
        assertFalse(r.ok)
        assertTrue(r.message, r.message.contains("3934-0001.csv"))
        assertTrue(before.contentEquals(b.file("daily").readBytes()))   // old backup untouched
        assertTrue(b.status().getString("problem").isNotEmpty())
        // the owner says the files are fine: fingerprinted again, backups resume
        assertTrue(b.acceptCurrentFiles().ok)
        assertEquals("", b.status().getString("problem"))
    }

    @Test fun lostFlightStopsBackupsButDeletionDoesNot() {
        val root = tmp(); val s = store(root); val b = Backups(s, "test") { now }
        addFlight(s, "3934-0001"); addFlight(s, "3934-0002")
        assertTrue(b.backupIfChanged().made)
        s.deleteFlight("3934-0001")                       // deliberate
        assertTrue(b.backupIfChanged().ok)
        s.putJson("3934-0001", JSONObject().put("key", "3934-0001"))   // logger lists it again: ignored
        assertFalse(s.hasJson("3934-0001"))
        File(root, "flights/3934-0002.json").delete()     // lost
        File(root, "flights/3934-0002.csv").delete()
        val r = b.backupIfChanged(force = true)
        assertFalse(r.ok)
        assertTrue(r.message, r.message.contains("3934-0002"))
    }

    @Test fun damagedGzipIsCaught() {
        val root = tmp(); val s = store(root); val b = Backups(s, "test") { now }
        s.putJson("1-1", JSONObject().put("key", "1-1"))
        s.putRaw("1-1", "not gzip at all".toByteArray())  // fingerprint matches, contents don't read
        assertFalse(b.backupIfChanged().ok)
    }

    @Test fun phoneOwnershipTravelsWithTheBackup() {
        val key = "0123456789abcdef0123456789abcdef"
        val s = store(); val b = Backups(s, "1.4.0", phone = {
            JSONObject().put("key", key).put("owned", org.json.JSONArray().put("A3F7")) }) { now }
        addFlight(s, "3934-0001")
        assertTrue(b.backupIfChanged().made)
        val out = b.exportCopy(tmp())!!
        val r = Backups(store(), "1.4.0") { now }.restore(out.inputStream())
        assertTrue(r.message, r.ok)
        assertEquals(key, r.phone!!.getString("key"))
        assertEquals("A3F7", r.phone!!.getJSONArray("owned").getString(0))
    }

    @Test fun notesTravelWithTheBackup() {
        fun notes(vararg f: Pair<String, String>) = JSONObject().put("turbines", JSONObject().put("3934", "JetCat PHT3"))
            .put("flights", JSONObject().also { o -> f.forEach { (k, t) -> o.put(k, JSONObject().put("flight", JSONObject().put("t", t))) } })
        fun text(s: FlightStore, k: String) = s.notes().getJSONObject("flights").getJSONObject(k).getJSONObject("flight").getString("t")
        val s = store(); val b = Backups(s, "test") { now }
        addFlight(s, "3934-0001"); addFlight(s, "3934-0002")
        assertTrue(b.backupIfChanged().made)
        s.putNotes(notes("3934-0001" to "windy", "3934-0002" to "calm"))
        assertTrue(b.backupIfChanged().made)               // a note alone makes a new backup
        s.putNotes(notes("3934-0001" to "windy", "3934-0002" to "calm"))
        assertFalse(b.backupIfChanged().made)              // unchanged
        val out = b.exportCopy(tmp())!!

        val s2 = store(); val b2 = Backups(s2, "test") { now }
        s2.putNotes(JSONObject().put("flights", JSONObject().put("3934-0002", JSONObject().put("flight", JSONObject().put("t", "mine")))))
        val r = b2.restore(out.inputStream())
        assertTrue(r.message, r.ok && r.message.endsWith("Notes added for 1 flight."))
        assertEquals("windy", text(s2, "3934-0001"))
        assertEquals("mine", text(s2, "3934-0002"))        // this phone's own note is kept
        assertEquals("JetCat PHT3", s2.notes().getJSONObject("turbines").getString("3934"))
        assertTrue(b2.backupIfChanged().ok)
    }

    @Test fun restoreOntoNewPhone() {
        val s = store(); val b = Backups(s, "1.2.0") { now }
        addFlight(s, "3934-0001"); addFlight(s, "3934-0002"); addFlight(s, "1111-0007", raw = false)
        s.putHelis(JSONObject().put("3934", "BO 105"))
        s.putHeliInfo(JSONObject().put("3934", JSONObject().put("service_h", 44.0).put("photo_len", 8)))
        s.putPhoto("3934", "QUJDREVGR0g=".toByteArray())
        assertTrue(b.backupIfChanged().made)
        val out = b.exportCopy(tmp())!!
        assertTrue(out.name.startsWith("JetTraceRC-backup-"))

        val s2 = store(); val b2 = Backups(s2, "1.2.0") { now }
        addFlight(s2, "3934-0002")                         // already on the new phone
        val r = b2.restore(out.inputStream())
        assertTrue(r.message, r.ok)
        assertEquals(2, r.flightsAdded)
        assertTrue(s2.hasCsv("3934-0001") && s2.hasRaw("3934-0001"))
        assertEquals("BO 105", s2.helis().getString("3934"))
        assertEquals(44.0, s2.heliInfo().getJSONObject("3934").getDouble("service_h"), 0.0)
        assertEquals("QUJDREVGR0g=", String(s2.photo("3934")!!))
        assertTrue(b2.backupIfChanged().ok)

        // restoring the same file again adds nothing
        val r2 = b2.restore(out.inputStream())
        assertTrue(r2.ok); assertEquals(0, r2.flightsAdded)
    }

    @Test fun damagedBackupFileIsRefused() {
        val s = store(); val b = Backups(s, "t") { now }
        addFlight(s, "3934-0001")
        assertTrue(b.backupIfChanged().made)
        val good = b.file("daily").readBytes()
        val s2 = store(); val b2 = Backups(s2, "t") { now }
        // Damage the stored data of a flight file, then of the README: a byte in the middle of the
        // entry, found from its local header (30 bytes, name, extra field). A fixed place in the
        // file can land on a header field nobody reads, such as a timestamp.
        for (name in listOf("flights/3934-0001.raw.gz", "README.txt")) {
            val at = String(good, Charsets.ISO_8859_1).indexOf(name) - 30
            val u16 = { i: Int -> (good[i].toInt() and 255) or ((good[i + 1].toInt() and 255) shl 8) }
            val csize = ZipFile(b.file("daily")).use { it.getEntry(name).compressedSize.toInt() }
            val bytes = good.copyOf()
            val i = at + 30 + u16(at + 26) + u16(at + 28) + csize / 2
            bytes[i] = (bytes[i].toInt() xor 0x55).toByte()
            assertFalse(name, b2.restore(bytes.inputStream()).ok)
            assertEquals(0, s2.count())
        }
        assertFalse(b2.restore("hello".byteInputStream()).ok)
    }

    @Test fun reminderAfterTwentyFlightsOrThirtyDays() {
        val s = store(); val b = Backups(s, "t") { now }
        addFlight(s, "1-1"); b.backupIfChanged()
        assertNull(b.reminderText())
        for (i in 2..20) addFlight(s, "1-$i")
        assertNotNull(b.reminderText())                    // 20 flights, never copied
        b.markCopied("shared")
        assertNull(b.reminderText())
        now += 1000; addFlight(s, "1-21")
        assertEquals(1, b.newSinceCopy())
        assertNull(b.reminderText())
        now += 31 * day
        assertNotNull(b.reminderText())                    // 30 days and something new
        b.snooze(3)
        assertNull(b.reminderText())
        now += 4 * day
        assertNotNull(b.reminderText())
    }

    @Test fun manifestSurvivesRestartAndJournalCompaction() {
        val root = tmp()
        val s = store(root)
        for (i in 1..600) addFlight(s, "9-$i")             // > 2000 journal lines: folded into the snapshot
        s.deleteFlight("9-5")
        s.flush()
        val s2 = store(root)
        assertEquals(s.manifest.seq, s2.manifest.seq)
        assertTrue(s2.isDeleted("9-5"))
        assertNotNull(s2.manifest.entry("flights/9-7.raw.gz"))
        assertEquals(0, s2.adoptUntracked())
        assertTrue(Backups(s2, "t") { now }.check().isEmpty())
    }

    @Test fun existingFilesAdoptedOnUpgrade() {
        val root = tmp()
        File(root, "flights").mkdirs()
        File(root, "flights/3934-0555.json").writeText("{\"key\":\"3934-0555\"}")
        File(root, "flights/3934-0555.csv").writeText("t,rpm\n1,2\n")
        val s = store(root)
        assertTrue(s.holds("3934-0555").not())             // no raw yet, and not known absent
        s.markAbsent("3934-0555", "raw")
        assertTrue(s.holds("3934-0555"))
        val r = Backups(s, "t") { now }.backupIfChanged()
        assertTrue(r.message, r.made)
    }
}
