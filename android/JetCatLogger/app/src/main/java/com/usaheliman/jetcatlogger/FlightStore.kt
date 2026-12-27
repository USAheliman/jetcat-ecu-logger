// JetTrace RC app :: FlightStore.kt
//
// The phone is the master copy of every flight. The logger keeps recent flights in full and,
// when its memory gets full, removes the oldest flights the phone has confirmed it holds
// (rolling store, see the firmware's store.h). Files live in the app's private storage:
//   flights/<key>.json     the flight's summary, exactly as /api/flights.json lists it
//   flights/<key>.csv      the last run, exactly as /api/flight.csv?key=<key> returns it
//   flights/<key>.raw.gz   the complete ECU log dump, gzip (from firmware 1.2)
//   helis.json             ECU serial -> model name, as /api/helis.json returns it
//   heliinfo.json          service details per model (copy of the logger's)
//   photos/<serial>.b64    model photos, base64 JPEG as the logger sends them
//
// Every file written here is fingerprinted (SHA-256) in a manifest, so a backup is only made
// when every file still matches its fingerprint (Backups.kt). Deliberate deletions are
// recorded too, so they are not mistaken for lost files.
// GPL-3.0-or-later.

package com.usaheliman.jetcatlogger

import android.content.Context
import org.json.JSONArray
import org.json.JSONObject
import java.io.File
import java.security.MessageDigest

class FlightStore(val root: File, val clock: () -> Long = { System.currentTimeMillis() }) {
    constructor(context: Context) : this(context.filesDir)
    private val dir = File(root, "flights").apply { mkdirs() }
    private val helisFile = File(root, "helis.json")
    // Copies of the logger's per-model service details and photos (Fleet page), for viewing
    // with the logger off. Kept for models the logger doesn't know (e.g. after a restore).
    private val heliInfoFile = File(root, "heliinfo.json")
    // The pilot's own notes and the turbine types typed on the pages (Ask an AI):
    // {"flights": {key: {"start"|"flight": {"c": [choices], "t": text}}}, "turbines": {serial: type}}
    private val notesFile = File(root, "notes.json")
    private val photoDir = File(root, "photos").apply { mkdirs() }
    val manifest = Manifest(root, clock)

    private fun safeSerial(s: String) = s.isNotEmpty() && s.length <= 10 && s.all { it.isDigit() }

    /** Flight keys are "<serial>-<runs>", digits and a dash; anything else is refused. */
    fun safeKey(key: String) = key.isNotEmpty() && key.length <= 32 &&
        key.all { it.isLetterOrDigit() || it == '-' || it == '_' }

    @Synchronized fun hasJson(key: String) = safeKey(key) && File(dir, "$key.json").isFile
    @Synchronized fun hasCsv(key: String) = safeKey(key) && File(dir, "$key.csv").isFile
    @Synchronized fun hasRaw(key: String) = safeKey(key) && File(dir, "$key.raw.gz").isFile

    @Synchronized fun putJson(key: String, flight: JSONObject) {
        if (!safeKey(key) || manifest.isDeleted(key)) return
        val bytes = flight.toString(1).toByteArray()
        val f = File(dir, "$key.json")
        if (f.isFile && f.readBytes().contentEquals(bytes)) return     // unchanged: no rewrite
        val isNew = !f.isFile
        writeTracked("flights/$key.json", bytes)
        if (isNew) manifest.arrived(key)
    }
    @Synchronized fun putCsv(key: String, csv: ByteArray) {
        if (!safeKey(key) || csv.isEmpty() || manifest.isDeleted(key)) return
        writeTracked("flights/$key.csv", csv)
    }
    /** The raw ECU dump as gzip bytes (already checked by the caller). */
    @Synchronized fun putRaw(key: String, gz: ByteArray) {
        if (!safeKey(key) || gz.isEmpty() || manifest.isDeleted(key)) return
        writeTracked("flights/$key.raw.gz", gz)
    }
    /** Forget the phone's copy of a flight's log, so the next sync fetches it again
     *  (used when the logger has rebuilt that flight's summary, e.g. console "reparse"). */
    @Synchronized fun dropCsv(key: String) { if (safeKey(key)) deleteTracked("flights/$key.csv") }
    @Synchronized fun csv(key: String): ByteArray? =
        if (hasCsv(key)) File(dir, "$key.csv").readBytes() else null
    @Synchronized fun raw(key: String): ByteArray? =
        if (hasRaw(key)) File(dir, "$key.raw.gz").readBytes() else null
    @Synchronized fun json(key: String): JSONObject? =
        if (hasJson(key)) runCatching { JSONObject(File(dir, "$key.json").readText()) }.getOrNull() else null

    /** The logger said it has no log / no raw dump for this flight: don't keep asking. */
    @Synchronized fun markAbsent(key: String, part: String) { if (safeKey(key)) manifest.absent("$key.$part") }
    @Synchronized fun isAbsent(key: String, part: String) = manifest.isAbsent("$key.$part")

    /** Everything about this flight the logger had is on the phone. */
    @Synchronized fun holds(key: String) = hasJson(key) &&
        (hasCsv(key) || isAbsent(key, "csv")) && (hasRaw(key) || isAbsent(key, "raw"))

    /** The owner deleted this flight: remove the phone's copy and remember it was deliberate. */
    @Synchronized fun deleteFlight(key: String): Boolean {
        if (!safeKey(key)) return false
        val had = hasJson(key)
        manifest.flightDeleted(key)
        for (ext in listOf("json", "csv", "raw.gz")) deleteTracked("flights/$key.$ext")
        return had
    }
    @Synchronized fun isDeleted(key: String) = manifest.isDeleted(key)
    @Synchronized fun deletedKeys(): Set<String> = manifest.deletedKeys()

    /** All stored flights, as the array /api/flights.json would return. */
    @Synchronized fun allFlights(): JSONArray {
        val out = JSONArray()
        dir.listFiles { f -> f.isFile && f.name.endsWith(".json") }
            ?.sortedBy { it.name }
            ?.forEach { f -> runCatching { out.put(JSONObject(f.readText())) } }
        return out
    }
    @Synchronized fun keys(): List<String> =
        dir.listFiles { f -> f.isFile && f.name.endsWith(".json") }?.map { it.name.removeSuffix(".json") }?.sorted() ?: emptyList()
    @Synchronized fun count() = dir.listFiles { f -> f.isFile && f.name.endsWith(".json") }?.size ?: 0

    /** The logger's list merged with the phone's copies: the logger's entry wins for a
     *  flight both have, flights only the phone still has are kept, deleted ones are hidden. */
    @Synchronized fun merged(fromLogger: JSONArray): JSONArray {
        val seen = HashSet<String>()
        val out = JSONArray()
        for (i in 0 until fromLogger.length()) {
            val f = fromLogger.optJSONObject(i) ?: continue
            val k = f.optString("key")
            if (manifest.isDeleted(k)) continue
            seen.add(k); out.put(f)
        }
        val mine = allFlights()
        for (i in 0 until mine.length()) {
            val f = mine.optJSONObject(i) ?: continue
            if (f.optString("key") !in seen) out.put(f)
        }
        return out
    }

    @Synchronized fun helis(): JSONObject =
        runCatching { JSONObject(helisFile.readText()) }.getOrElse { JSONObject() }
    @Synchronized fun putHelis(h: JSONObject) {
        // Names typed on the phone page go to the logger; keep any the logger no longer has.
        val merged = helis()
        h.keys().forEach { k -> merged.put(k, h.get(k)) }
        val bytes = merged.toString(1).toByteArray()
        if (helisFile.isFile && helisFile.readBytes().contentEquals(bytes)) return
        writeTracked("helis.json", bytes)
    }

    @Synchronized fun heliInfo(): JSONObject =
        runCatching { JSONObject(heliInfoFile.readText()) }.getOrElse { JSONObject() }
    /** The logger's service details: its entries replace the phone's; models only the phone
     *  knows (e.g. restored from a backup) are kept. `changed` = the model just edited: if the
     *  logger no longer lists it, its details were cleared. A photo is dropped only when the
     *  logger says that model has none. */
    @Synchronized fun putHeliInfo(o: JSONObject, changed: String? = null) {
        val merged = heliInfo()
        o.keys().forEach { k -> merged.put(k, o.get(k)) }
        if (changed != null && !o.has(changed)) merged.remove(changed)
        val bytes = merged.toString(1).toByteArray()
        if (!(heliInfoFile.isFile && heliInfoFile.readBytes().contentEquals(bytes))) writeTracked("heliinfo.json", bytes)
        photoDir.listFiles()?.forEach { f ->
            val serial = f.name.removeSuffix(".b64")
            val e = merged.optJSONObject(serial)
            if (f.name.endsWith(".b64") && ((e != null && e.optLong("photo_len", 0) <= 0L) || (e == null && serial == changed)))
                deleteTracked("photos/${f.name}")
        }
    }
    /** The owner removed a model's photo. */
    @Synchronized fun removePhoto(serial: String) { if (safeSerial(serial)) deleteTracked("photos/$serial.b64") }
    /** The photo as the logger sends it (base64 text), or null. */
    @Synchronized fun photo(serial: String): ByteArray? =
        if (safeSerial(serial)) File(photoDir, "$serial.b64").takeIf { it.isFile }?.readBytes() else null
    @Synchronized fun putPhoto(serial: String, b64: ByteArray) {
        if (safeSerial(serial) && b64.isNotEmpty()) writeTracked("photos/$serial.b64", b64)
    }
    @Synchronized fun photoLen(serial: String): Long =
        if (safeSerial(serial)) File(photoDir, "$serial.b64").let { if (it.isFile) it.length() else 0L } else 0L
    @Synchronized fun photoSerials(): List<String> =
        photoDir.listFiles { f -> f.isFile && f.name.endsWith(".b64") }?.map { it.name.removeSuffix(".b64") }?.sorted() ?: emptyList()

    @Synchronized fun notes(): JSONObject =
        runCatching { JSONObject(notesFile.readText()) }.getOrElse { JSONObject() }
    /** Replaces the notes with the pages' copy. */
    @Synchronized fun putNotes(o: JSONObject) {
        val bytes = o.toString(1).toByteArray()
        if (notesFile.isFile && notesFile.readBytes().contentEquals(bytes)) return
        writeTracked("notes.json", bytes)
    }
    /** Adds notes and turbine types this phone hasn't got (from a backup); returns how many flights' notes. */
    @Synchronized fun addNotes(theirs: JSONObject): Int {
        val mine = notes()
        var n = 0; var changed = false
        for (part in listOf("flights", "turbines")) {
            val from = theirs.optJSONObject(part) ?: continue
            val to = mine.optJSONObject(part) ?: JSONObject().also { mine.put(part, it) }
            from.keys().forEach { k -> if (!to.has(k)) { to.put(k, from.get(k)); changed = true; if (part == "flights") n++ } }
        }
        if (changed) putNotes(mine)
        return n
    }

    /** Every file the manifest tracks, relative to the app's storage. */
    @Synchronized fun file(rel: String) = File(root, rel)

    /** Files on the phone the manifest doesn't know yet (first run after this version is
     *  installed, or a write interrupted before it was recorded): fingerprint them now. */
    @Synchronized fun adoptUntracked(): Int {
        var n = 0
        val all = ArrayList<String>()
        dir.listFiles()?.forEach { f -> if (f.isFile && !f.name.endsWith(".tmp")) all.add("flights/${f.name}") }
        photoDir.listFiles()?.forEach { f -> if (f.isFile && f.name.endsWith(".b64")) all.add("photos/${f.name}") }
        if (helisFile.isFile) all.add("helis.json")
        if (heliInfoFile.isFile) all.add("heliinfo.json")
        if (notesFile.isFile) all.add("notes.json")
        for (rel in all) if (manifest.entry(rel) == null) {
            val k = rel.removePrefix("flights/").substringBefore('.')
            if (rel.startsWith("flights/") && manifest.isDeleted(k)) { File(root, rel).delete(); continue }
            val bytes = File(root, rel).readBytes()
            manifest.record(rel, sha256(bytes), bytes.size.toLong())
            if (rel.startsWith("flights/") && rel.endsWith(".json")) manifest.arrived(rel.removePrefix("flights/").removeSuffix(".json"))
            n++
        }
        manifest.flush()
        return n
    }

    @Synchronized fun flush() = manifest.flush()

    private fun writeTracked(rel: String, bytes: ByteArray) {
        writeAtomically(File(root, rel), bytes)
        manifest.record(rel, sha256(bytes), bytes.size.toLong())
    }
    private fun deleteTracked(rel: String) {
        manifest.forget(rel)                 // first: a file left behind is simply adopted again
        val f = File(root, rel)
        if (f.exists()) f.delete()
    }

    private fun writeAtomically(f: File, bytes: ByteArray) {
        f.parentFile?.mkdirs()
        val tmp = File(f.parentFile, f.name + ".tmp")
        tmp.writeBytes(bytes)
        if (!tmp.renameTo(f)) { f.delete(); tmp.renameTo(f) }
    }

    companion object {
        fun sha256(b: ByteArray): String =
            MessageDigest.getInstance("SHA-256").digest(b).joinToString("") { "%02x".format(it) }
    }
}

/** Fingerprints of every file the app keeps, plus deliberate deletions and when each flight
 *  arrived. Kept as a snapshot (manifest.json) plus an append-only journal (manifest.log), so
 *  each change costs one short line. */
class Manifest(root: File, private val clock: () -> Long = { System.currentTimeMillis() }) {
    class Entry(val sha: String, val size: Long, val t: Long)
    private val snap = File(root, "manifest.json")
    private val log = File(root, "manifest.log")
    private val files = HashMap<String, Entry>()
    private val deleted = HashMap<String, Long>()
    private val absent = HashSet<String>()
    private val arrivedAt = HashMap<String, Long>()
    private val pending = StringBuilder()
    private var journalLines = 0
    /** Goes up with every change: a backup is due when it differs from the last backup's. */
    @Volatile var seq = 0L; private set

    init { load() }

    @Synchronized private fun load() {
        runCatching {
            if (snap.isFile) {
                val o = JSONObject(snap.readText())
                seq = o.optLong("seq")
                o.optJSONObject("files")?.let { f -> f.keys().forEach { k ->
                    val e = f.getJSONObject(k); files[k] = Entry(e.getString("h"), e.getLong("n"), e.optLong("t")) } }
                o.optJSONObject("deleted")?.let { d -> d.keys().forEach { k -> deleted[k] = d.getLong(k) } }
                o.optJSONArray("absent")?.let { a -> for (i in 0 until a.length()) absent.add(a.getString(i)) }
                o.optJSONObject("arrived")?.let { d -> d.keys().forEach { k -> arrivedAt[k] = d.getLong(k) } }
            }
        }
        if (log.isFile) log.forEachLine { line -> runCatching { apply(JSONObject(line)); journalLines++ } }
    }

    private fun apply(o: JSONObject) {
        seq = maxOf(seq, o.optLong("s"))
        val t = o.optLong("t")
        when (o.optString("op")) {
            "put" -> files[o.getString("p")] = Entry(o.getString("h"), o.getLong("n"), t)
            "rm" -> files.remove(o.getString("p"))
            "del" -> deleted[o.getString("k")] = t
            "undel" -> deleted.remove(o.getString("k"))
            "abs" -> absent.add(o.getString("p"))
            "arr" -> arrivedAt.putIfAbsent(o.getString("k"), t)
        }
    }

    // Each change is appended straight away (no fsync per line; flush() syncs), so a file and
    // its fingerprint can only disagree if the phone loses power in the instant between them.
    private fun journal(o: JSONObject) {
        seq++
        if (!o.has("t")) o.put("t", clock())
        o.put("s", seq)
        apply(o)
        pending.append(o.toString()).append('\n')
        journalLines++
        runCatching { java.io.FileOutputStream(log, true).use { it.write(pending.toString().toByteArray()) }; pending.setLength(0) }
    }

    @Synchronized fun record(rel: String, sha: String, size: Long) {
        val old = files[rel]
        if (old != null && old.sha == sha && old.size == size) return
        journal(JSONObject().put("op", "put").put("p", rel).put("h", sha).put("n", size))
    }
    @Synchronized fun forget(rel: String) { if (files.containsKey(rel)) journal(JSONObject().put("op", "rm").put("p", rel)) }
    @Synchronized fun flightDeleted(key: String) { journal(JSONObject().put("op", "del").put("k", key)) }
    @Synchronized fun undelete(key: String) { if (deleted.containsKey(key)) journal(JSONObject().put("op", "undel").put("k", key)) }
    @Synchronized fun absent(p: String) { if (p !in absent) journal(JSONObject().put("op", "abs").put("p", p)) }
    @Synchronized fun arrived(key: String, t: Long = clock()) {
        if (!arrivedAt.containsKey(key)) journal(JSONObject().put("op", "arr").put("k", key).put("t", t))
    }

    @Synchronized fun entry(rel: String) = files[rel]
    @Synchronized fun entries(): Map<String, Entry> = HashMap(files)
    @Synchronized fun isDeleted(key: String) = deleted.containsKey(key)
    @Synchronized fun deletedKeys(): Set<String> = HashSet(deleted.keys)
    @Synchronized fun isAbsent(p: String) = p in absent
    @Synchronized fun arrivedSince(t: Long): Int = arrivedAt.count { (k, v) -> v > t && !deleted.containsKey(k) }
    @Synchronized fun arrivedTime(key: String): Long = arrivedAt[key] ?: 0L

    /** Write pending journal lines; fold the journal into the snapshot now and then. */
    @Synchronized fun flush() {
        runCatching {
            java.io.FileOutputStream(log, true).use { it.write(pending.toString().toByteArray()); it.fd.sync() }
            pending.setLength(0)
        }
        if (journalLines > 2000) compact()
    }

    @Synchronized private fun compact() {
        val o = JSONObject().put("seq", seq)
        val f = JSONObject(); files.forEach { (k, e) -> f.put(k, JSONObject().put("h", e.sha).put("n", e.size).put("t", e.t)) }
        val d = JSONObject(); deleted.forEach { (k, v) -> d.put(k, v) }
        val a = JSONObject(); arrivedAt.forEach { (k, v) -> a.put(k, v) }
        o.put("files", f).put("deleted", d).put("absent", JSONArray(absent.toList())).put("arrived", a)
        val tmp = File(snap.parentFile, snap.name + ".tmp")
        tmp.writeText(o.toString())
        if (!tmp.renameTo(snap)) { snap.delete(); tmp.renameTo(snap) }
        log.delete()
        journalLines = 0
    }
}
