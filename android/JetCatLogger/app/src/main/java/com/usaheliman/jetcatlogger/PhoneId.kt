// JetTrace RC app :: PhoneId.kt
//
// Who this phone is to a logger (firmware 1.4+, src/owner.h). Every request carries
//   X-Phone:      a random 32-hex key made once for this app install (kept in backups, so a
//                 restored backup keeps the ownership)
//   X-Phone-Name: the phone's name, shown in the logger's owner list.
// The app also remembers which loggers this phone owns (by their 4-hex id, the "A3F7" in
// "JetTrace-A3F7"), to list them first and to auto-connect only to them.

package com.usaheliman.jetcatlogger

import android.content.Context
import android.os.Build
import android.provider.Settings
import org.json.JSONArray
import org.json.JSONObject
import java.security.SecureRandom

object PhoneId {
    private const val PREFS = "phone"

    fun key(c: Context): String {
        val p = c.getSharedPreferences(PREFS, Context.MODE_PRIVATE)
        p.getString("key", null)?.let { if (valid(it)) return it }
        val b = ByteArray(16).also { SecureRandom().nextBytes(it) }
        val k = b.joinToString("") { "%02x".format(it) }
        p.edit().putString("key", k).apply()
        return k
    }

    fun valid(k: String) = k.length == 32 && k.all { it in '0'..'9' || it in 'a'..'f' || it in 'A'..'F' }

    /** A restored backup brings its key: taken over if this phone owns no logger yet. */
    fun adoptFromBackup(c: Context, k: String): Boolean {
        if (!valid(k) || owned(c).isNotEmpty() || k.equals(key(c), true)) return false
        c.getSharedPreferences(PREFS, Context.MODE_PRIVATE).edit().putString("key", k.lowercase()).apply()
        return true
    }

    fun name(c: Context): String {
        val n = runCatching { Settings.Global.getString(c.contentResolver, "device_name") }.getOrNull()
            ?: "${Build.MANUFACTURER} ${Build.MODEL}"
        return n.filter { it >= ' ' && it != '"' && it != '\\' }.trim().take(30).ifEmpty { "Android phone" }
    }

    fun headers(c: Context): Map<String, String> = mapOf("X-Phone" to key(c), "X-Phone-Name" to name(c))

    // ── loggers this phone owns ──
    fun owned(c: Context): Set<String> =
        c.getSharedPreferences(PREFS, Context.MODE_PRIVATE).getStringSet("owned", emptySet())!!.toSet()

    private fun setOwned(c: Context, s: Set<String>) =
        c.getSharedPreferences(PREFS, Context.MODE_PRIVATE).edit().putStringSet("owned", s).apply()

    /** A logger whose advert says it has no owner (button held, console unclaim): not ours. */
    fun forget(c: Context, id: String) {
        val s = owned(c).toMutableSet()
        if (s.remove(id.uppercase())) setOwned(c, s)
    }

    /** Ours: we claimed it and its advert still says claimed (older firmware has no flags). */
    fun mine(c: Context, d: LoggerBle.Discovered): Boolean {
        val id = d.id ?: return false
        if (!owned(c).contains(id)) return false
        if (d.flags >= 0 && !d.claimed) { forget(c, id); return false }
        return true
    }

    /** From the logger's owner object ({"id":"A3F7","you":"owner"|"other"|"unclaimed",...}). */
    fun noteOwner(c: Context, id: String, you: String) {
        if (id.length != 4) return
        val s = owned(c).toMutableSet()
        val changed = if (you == "owner") s.add(id.uppercase()) else s.remove(id.uppercase())
        if (changed) setOwned(c, s)
        c.getSharedPreferences("scanner", Context.MODE_PRIVATE).edit().putString("lastId", id.uppercase()).apply()
    }

    /** For backup.json: this phone's key and the loggers it owns. */
    fun backupInfo(c: Context): JSONObject =
        JSONObject().put("key", key(c)).put("owned", JSONArray(owned(c).sorted()))

    /** After a restore: take over the backed-up phone's ownership if this phone owns nothing yet. */
    fun restore(c: Context, o: JSONObject?): Boolean {
        val k = o?.optString("key") ?: return false
        if (!adoptFromBackup(c, k)) return false
        val ids = o.optJSONArray("owned") ?: JSONArray()
        setOwned(c, (0 until ids.length()).map { ids.optString(it).uppercase() }.filter { it.length == 4 }.toSet())
        return true
    }
}
