// JetTrace RC app :: Backups.kt
//
// Automatic backups of everything the app keeps (flights, logs, raw ECU dumps, model names,
// service details, photos), each one a normal .zip file, plus getting a copy off the phone.
//
// Three backups are kept, spread out in time, so one problem can't spoil all of them:
//   daily    the newest; replaced whenever flights change (after a sync)
//   weekly   the previous daily moves here when it is 7 days newer than the weekly
//   monthly  the outgoing weekly moves here when the monthly is 30 days old
// Before any backup is written every file is checked against the fingerprint it got when it
// arrived (FlightStore's manifest), every flight in the last backup must still be on the phone
// (unless the owner deleted it), and every file must read. If anything fails no backup is
// replaced and the owner is told what is wrong.
//
// Getting it off the phone: Share (system share sheet: Drive, OneDrive, iCloud, email,
// WhatsApp...) or Save to (a folder the owner picks), and a reminder after 20 new flights or
// 30 days. Restore reads a backup file back in and adds what the phone hasn't got.
//
// Plain JVM code (no Android classes) so it is covered by the unit tests.
// GPL-3.0-or-later.

package com.usaheliman.jetcatlogger

import org.json.JSONArray
import org.json.JSONObject
import java.io.ByteArrayOutputStream
import java.io.File
import java.io.InputStream
import java.text.SimpleDateFormat
import java.util.Date
import java.util.Locale
import java.util.TimeZone
import java.util.zip.GZIPInputStream
import java.util.zip.ZipEntry
import java.util.zip.ZipFile
import java.util.zip.ZipInputStream
import java.util.zip.ZipOutputStream

class Backups(
    private val store: FlightStore,
    private val appVersion: String,
    // This phone's owner key and the loggers it owns (PhoneId), so a restored backup keeps them.
    private val phone: () -> JSONObject? = { null },
    private val clock: () -> Long = { System.currentTimeMillis() },
) {
    private val dir = File(store.root, "backups").apply { mkdirs() }
    private val stateFile = File(dir, "state.json")
    private var state = JSONObject()
    val generations = listOf("daily", "weekly", "monthly")

    init { state = runCatching { JSONObject(stateFile.readText()) }.getOrElse { JSONObject() } }

    fun file(gen: String) = File(dir, "$gen.zip")

    class Result(val ok: Boolean, val made: Boolean, val message: String)

    // ── Making a backup ─────────────────────────────────────────────
    /** Make a new daily backup if anything changed since the last one (or `force`). */
    @Synchronized fun backupIfChanged(force: Boolean = false): Result = synchronized(store) {
        // The store is locked throughout, so no file can change between the check and the zip.
        val adopted = store.adoptUntracked()
        val seq = store.manifest.seq
        val last = state.optJSONObject("daily")
        if (!force && adopted == 0 && file("daily").isFile && last != null && last.optLong("seq") == seq &&
            state.optString("problem").isEmpty())
            return Result(true, false, "Backup is up to date")
        if (store.count() == 0 && !file("daily").isFile) return Result(true, false, "No flights to back up yet")

        val problems = check()
        state.put("last_check", clock())
        if (problems.isNotEmpty()) {
            state.put("problem", problems.first() + if (problems.size > 1) " (and ${problems.size - 1} more)" else "")
            state.put("problem_list", JSONArray(problems.take(30)))
            state.put("problem_t", clock())
            save()
            return Result(false, false, state.optString("problem"))
        }

        val tmp = File(dir, "new.zip.tmp")
        val expected = runCatching { writeZip(tmp) }.getOrElse { e ->
            tmp.delete(); return fail("Could not write the backup: ${e.message}")
        }
        if (!verifyZip(tmp, expected)) { tmp.delete(); return fail("The new backup did not read back correctly - kept the old ones") }

        rotate()
        val daily = file("daily")
        daily.delete()
        if (!tmp.renameTo(daily)) return fail("Could not store the new backup")
        state.put("daily", JSONObject().put("t", clock()).put("seq", seq).put("flights", store.count()).put("size", daily.length()))
        if (!state.has("first_t")) state.put("first_t", clock())
        state.remove("problem"); state.remove("problem_list"); state.remove("problem_t")
        save()
        return Result(true, true, "Backup made: ${store.count()} flights")
    }

    private fun fail(msg: String): Result {
        state.put("problem", msg).put("problem_list", JSONArray().put(msg)).put("problem_t", clock())
        save()
        return Result(false, false, msg)
    }

    /** Everything that must be true before a backup may replace an older one. */
    @Synchronized fun check(): List<String> {
        val out = ArrayList<String>()
        // 1. every file matches the fingerprint it got when it arrived
        for ((rel, e) in store.manifest.entries()) {
            val f = store.file(rel)
            if (!f.isFile) { out.add("$rel is missing from the phone"); continue }
            val bytes = runCatching { f.readBytes() }.getOrNull()
            if (bytes == null) { out.add("$rel can't be read"); continue }
            if (bytes.size.toLong() != e.size || FlightStore.sha256(bytes) != e.sha) { out.add("$rel has changed since it arrived"); continue }
            // 2. and reads as what it should be
            val bad = when {
                rel.endsWith(".json") -> runCatching { JSONObject(String(bytes)) }.isFailure
                rel.endsWith(".csv") -> bytes.isEmpty() || !String(bytes, 0, minOf(bytes.size, 4096)).contains('\n')
                rel.endsWith(".gz") -> runCatching { GZIPInputStream(bytes.inputStream()).use { it.readBytes() } }.isFailure
                else -> false
            }
            if (bad) out.add("$rel is damaged")
        }
        // 3. every flight in the last backup is still here, unless the owner deleted it
        val prev = runCatching { readBackupInfo(file("daily")) }.getOrNull()
        if (prev != null) {
            val have = store.keys().toHashSet()
            val deleted = store.deletedKeys()
            val when_ = prev.optString("created")
            val keys = prev.optJSONArray("flights") ?: JSONArray()
            for (i in 0 until keys.length()) {
                val k = keys.optString(i)
                if (k !in have && k !in deleted) out.add("flight $k (in the backup of $when_) is missing from the phone")
            }
        }
        return out
    }

    /** Writes the zip; returns path -> SHA-256 of every file in it (for the read-back check). */
    private fun writeZip(out: File): Map<String, String> {
        val expected = LinkedHashMap<String, String>()
        val entries = store.manifest.entries().toSortedMap()
        val keys = store.keys()
        ZipOutputStream(out.outputStream().buffered()).use { z ->
            fun put(name: String, bytes: ByteArray) {
                z.putNextEntry(ZipEntry(name).apply { time = clock() }); z.write(bytes); z.closeEntry()
                expected[name] = FlightStore.sha256(bytes)
            }
            put("README.txt", README.toByteArray())
            val files = JSONObject()
            for ((rel, _) in entries) {
                val bytes = store.file(rel).readBytes()
                put(rel, bytes)
                files.put(rel, JSONObject().put("sha256", expected[rel]).put("size", bytes.size))
            }
            val info = JSONObject()
                .put("format", 1).put("app", "JetTrace RC").put("app_version", appVersion)
                .put("created", iso(clock()))
                .put("flights", JSONArray(keys))
                .put("deleted", JSONArray(store.deletedKeys().sorted()))
                .put("files", files)
            phone()?.let { info.put("phone", it) }
            put(INFO, info.toString(1).toByteArray())
        }
        return expected
    }

    private fun verifyZip(f: File, expected: Map<String, String>): Boolean = runCatching {
        ZipFile(f).use { z ->
            for ((name, sha) in expected) {
                val e = z.getEntry(name) ?: return false
                val bytes = z.getInputStream(e).use { it.readBytes() }
                if (FlightStore.sha256(bytes) != sha) return false
            }
            JSONObject(String(z.getInputStream(z.getEntry(INFO)).use { it.readBytes() }))
        }
        true
    }.getOrDefault(false)

    private fun readBackupInfo(f: File): JSONObject? {
        if (!f.isFile) return null
        ZipFile(f).use { z ->
            val e = z.getEntry(INFO) ?: return null
            return JSONObject(String(z.getInputStream(e).use { it.readBytes() }))
        }
    }

    /** Move the outgoing daily on to weekly (and weekly on to monthly) when they are due. */
    private fun rotate() {
        val now = clock()
        val d = state.optJSONObject("daily"); val w = state.optJSONObject("weekly"); val m = state.optJSONObject("monthly")
        if (d == null || !file("daily").isFile) return
        val weeklyDue = w == null || !file("weekly").isFile || d.optLong("t") - w.optLong("t") >= WEEK
        if (!weeklyDue) return
        if (w != null && file("weekly").isFile && (m == null || !file("monthly").isFile || now - m.optLong("t") >= MONTH)) {
            file("monthly").delete()
            if (file("weekly").renameTo(file("monthly"))) state.put("monthly", w)
        }
        file("weekly").delete()
        if (file("daily").renameTo(file("weekly"))) state.put("weekly", d)
    }

    // ── Status, reminder, getting it off the phone ─────────────────
    @Synchronized fun status(): JSONObject {
        val o = JSONObject()
        for (g in generations) {
            val s = state.optJSONObject(g)
            if (s != null && file(g).isFile) o.put(g, JSONObject().put("t", s.optLong("t")).put("date", pretty(s.optLong("t")))
                .put("flights", s.optInt("flights")).put("kb", file(g).length() / 1024))
        }
        val copied = state.optLong("copied_t")
        o.put("copied_t", copied).put("copied", if (copied > 0) pretty(copied) else "")
        o.put("copied_how", state.optString("copied_how"))
        o.put("new_since_copy", newSinceCopy())
        o.put("flights", store.count())
        o.put("up_to_date", state.optJSONObject("daily")?.optLong("seq") == store.manifest.seq)
        o.put("problem", state.optString("problem"))
        o.put("problem_list", state.optJSONArray("problem_list") ?: JSONArray())
        o.put("problem_date", state.optLong("problem_t").let { if (it > 0) pretty(it) else "" })
        o.put("reminder", reminderText() ?: "")
        return o
    }

    @Synchronized fun newSinceCopy(): Int = store.manifest.arrivedSince(state.optLong("copied_t"))

    /** Text for the "copy your flights off this phone" prompt, or null if not due. */
    @Synchronized fun reminderText(): String? {
        val now = clock()
        if (now < state.optLong("snooze_until")) return null
        val n = newSinceCopy()
        if (n == 0) return null
        val since = state.optLong("copied_t").takeIf { it > 0 } ?: state.optLong("first_t")
        val days = if (since > 0) ((now - since) / DAY).toInt() else 0
        val never = state.optLong("copied_t") == 0L
        if (n < REMIND_FLIGHTS && days < REMIND_DAYS) return null
        return when {
            never -> "Your flights have never been copied off this phone ($n flights)."
            n >= REMIND_FLIGHTS -> "$n flights have been added since you last copied your flights off this phone."
            else -> "It's $days days since you last copied your flights off this phone ($n new since)."
        }
    }
    @Synchronized fun snooze(days: Int) { state.put("snooze_until", clock() + days * DAY); save() }

    /** A dated copy of the newest backup for sharing or saving (made fresh first if due). */
    @Synchronized fun exportCopy(intoDir: File): File? {
        backupIfChanged()
        val src = file("daily").takeIf { it.isFile } ?: return null
        intoDir.mkdirs()
        val name = "JetTraceRC-backup-" + SimpleDateFormat("yyyy-MM-dd", Locale.UK).format(Date(state.optJSONObject("daily")?.optLong("t") ?: clock())) + ".zip"
        val out = File(intoDir, name)
        src.copyTo(out, overwrite = true)
        return out
    }
    @Synchronized fun markCopied(how: String) { state.put("copied_t", clock()).put("copied_how", how); state.remove("snooze_until"); save() }

    /** The owner looked at a reported problem and says the phone's files are right as they are:
     *  fingerprint them again, and count flights missing since the last backup as deleted. */
    @Synchronized fun acceptCurrentFiles(): Result {
        for ((rel, _) in store.manifest.entries()) {
            val f = store.file(rel)
            if (!f.isFile) store.manifest.forget(rel)
            else { val b = f.readBytes(); store.manifest.record(rel, FlightStore.sha256(b), b.size.toLong()) }
        }
        val prev = runCatching { readBackupInfo(file("daily")) }.getOrNull()
        val have = store.keys().toHashSet()
        prev?.optJSONArray("flights")?.let { a -> for (i in 0 until a.length()) if (a.optString(i) !in have) store.manifest.flightDeleted(a.optString(i)) }
        store.flush()
        state.remove("problem"); state.remove("problem_list"); state.remove("problem_t"); save()
        return backupIfChanged(force = true)
    }

    // ── Restore ─────────────────────────────────────────────────────
    /** phone: the backed-up phone's owner key and owned loggers ({"key":..,"owned":[..]}), if any. */
    class RestoreResult(val ok: Boolean, val message: String, val flightsAdded: Int = 0, val phone: JSONObject? = null)

    /** Reads a backup file and adds everything the phone hasn't got. Nothing on the phone is
     *  replaced. The whole file is checked against its own fingerprints first. */
    @Synchronized fun restore(input: InputStream): RestoreResult {
        val files = HashMap<String, ByteArray>()
        var total = 0L
        runCatching {
            ZipInputStream(input.buffered()).use { z ->
                while (true) {
                    val e = z.nextEntry ?: break
                    if (e.isDirectory) continue
                    val name = e.name
                    if (name.contains("..") || name.startsWith("/")) continue
                    val buf = ByteArrayOutputStream()
                    val b = ByteArray(16384)
                    while (true) {
                        val n = z.read(b); if (n < 0) break
                        buf.write(b, 0, n); total += n
                        if (total > 300L * 1024 * 1024) throw IllegalStateException("too big")
                    }
                    files[name] = buf.toByteArray()
                }
            }
        }.onFailure { return RestoreResult(false, "That file can't be read as a JetTrace RC backup (${it.message}).") }
        val info = files[INFO]?.let { runCatching { JSONObject(String(it)) }.getOrNull() }
            ?: return RestoreResult(false, "That isn't a JetTrace RC backup file.")
        val list = info.optJSONObject("files") ?: JSONObject()
        val damaged = ArrayList<String>()
        list.keys().forEach { rel ->
            val b = files[rel]
            if (b == null || FlightStore.sha256(b) != list.getJSONObject(rel).optString("sha256")) damaged.add(rel)
        }
        if (damaged.isNotEmpty())
            return RestoreResult(false, "The backup file is damaged (${damaged.size} files don't match, e.g. ${damaged.first()}). Nothing was changed - try another backup.")

        var added = 0; var already = 0
        val keys = info.optJSONArray("flights") ?: JSONArray()
        for (i in 0 until keys.length()) {
            val k = keys.optString(i)
            if (!store.safeKey(k)) continue
            val j = files["flights/$k.json"] ?: continue
            val wasThere = store.hasJson(k)
            store.manifest.undelete(k)       // restoring it = the owner wants it back
            if (!wasThere) runCatching { store.putJson(k, JSONObject(String(j))) }
            files["flights/$k.csv"]?.let { if (!store.hasCsv(k)) store.putCsv(k, it) }
            files["flights/$k.raw.gz"]?.let { if (!store.hasRaw(k)) store.putRaw(k, it) }
            if (wasThere) already++ else added++
        }
        files["helis.json"]?.let { b -> runCatching {
            val mine = store.helis(); val theirs = JSONObject(String(b)); val add = JSONObject()
            theirs.keys().forEach { s -> if (!mine.has(s)) add.put(s, theirs.get(s)) }
            if (add.length() > 0) store.putHelis(add)
        } }
        files["heliinfo.json"]?.let { b -> runCatching {
            val mine = store.heliInfo(); val theirs = JSONObject(String(b)); val add = JSONObject()
            theirs.keys().forEach { s -> if (!mine.has(s)) add.put(s, theirs.get(s)) }
            if (add.length() > 0) store.putHeliInfo(add)
        } }
        val notes = files["notes.json"]?.let { b -> runCatching { store.addNotes(JSONObject(String(b))) }.getOrNull() } ?: 0
        for ((rel, b) in files) if (rel.startsWith("photos/") && rel.endsWith(".b64")) {
            val serial = rel.removePrefix("photos/").removeSuffix(".b64")
            if (store.photoLen(serial) == 0L) store.putPhoto(serial, b)
        }
        store.flush()
        if (added > 0) backupIfChanged()
        val msg = when {
            added == 0 && already > 0 -> "All $already flights in that backup are already on this phone."
            already > 0 -> "Restored $added flights ($already were already on this phone)."
            else -> "Restored $added flights."
        }
        return RestoreResult(true, msg + if (notes > 0) " Notes added for $notes flight${if (notes == 1) "" else "s"}." else "", added, info.optJSONObject("phone"))
    }

    // ── helpers ─────────────────────────────────────────────────────
    private fun save() {
        val tmp = File(dir, "state.json.tmp")
        tmp.writeText(state.toString(1))
        if (!tmp.renameTo(stateFile)) { stateFile.delete(); tmp.renameTo(stateFile) }
    }
    private fun iso(t: Long) = SimpleDateFormat("yyyy-MM-dd'T'HH:mm:ss'Z'", Locale.UK).apply { timeZone = TimeZone.getTimeZone("UTC") }.format(Date(t))
    private fun pretty(t: Long) = SimpleDateFormat("d MMM yyyy HH:mm", Locale.UK).format(Date(t))

    companion object {
        const val INFO = "backup.json"
        const val DAY = 24L * 3600 * 1000
        const val WEEK = 7 * DAY
        const val MONTH = 30 * DAY
        const val REMIND_FLIGHTS = 20
        const val REMIND_DAYS = 30
        val README = """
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
            file. Flights already on the phone are kept; the rest are added.
        """.trimIndent() + "\n"
    }
}
