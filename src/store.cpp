#include "store.h"
#include "gz.h"
#include "console.h"
#include <LittleFS.h>
#include <algorithm>
#include <time.h>

namespace store {

static const char* DIR = "/flights";

bool begin() {
    if (!LittleFS.begin(true)) return false;   // formats on first use
    if (!LittleFS.exists(DIR)) LittleFS.mkdir(DIR);
    return true;
}

bool exists(const String& key) {
    return LittleFS.exists(String(DIR) + "/" + key + ".json");
}

// The flight list is cached: walking the folder opens every file (~75 files, about 1.4 s on
// 31 Dec), and status.json counted flights every 3 s. Any write or remove in the store clears it.
static std::vector<String> keyCache;
static bool keyCacheOk = false;
static void keysChanged() { keyCacheOk = false; }

bool write(const String& path, const uint8_t* data, size_t len) {
    keysChanged();
    String tmp = path + ".tmp";
    File f = LittleFS.open(tmp, "w");
    if (!f) return false;
    size_t n = f.write(data, len);
    f.close();
    if (n != len) { LittleFS.remove(tmp); return false; }
    LittleFS.remove(path);
    return LittleFS.rename(tmp, path);   // a flight is never left half-written
}

std::vector<String> listKeys() {
    if (keyCacheOk) return keyCache;
    std::vector<String> keys;
    File d = LittleFS.open(DIR);
    if (!d) return keys;
    for (File f = d.openNextFile(); f; f = d.openNextFile()) {
        String n = f.name();
        int slash = n.lastIndexOf('/');
        if (slash >= 0) n = n.substring(slash + 1);
        if (n.endsWith(".json")) keys.push_back(n.substring(0, n.length() - 5));
    }
    keyCache = keys;
    keyCacheOk = true;
    return keys;
}

bool printFile(const String& path, Print& out) {
    File f = LittleFS.open(path, "r");
    if (!f) return false;
    uint8_t buf[512];
    while (f.available()) {
        size_t n = f.read(buf, sizeof(buf));
        out.write(buf, n);
    }
    f.close();
    return true;
}

bool removeFlight(const String& key) {
    keysChanged();
    bool any = false;
    for (const char* ext : {".json", ".csv", ".raw", ".csv.gz", ".raw.gz"}) {
        String p = String(DIR) + "/" + key + ext;
        if (LittleFS.exists(p)) { LittleFS.remove(p); any = true; }
    }
    return any;
}

void removeAll() {
    for (const String& k : listKeys()) removeFlight(k);
}

size_t usedBytes() { return LittleFS.usedBytes(); }
size_t totalBytes() { return LittleFS.totalBytes(); }
size_t freeBytes() { size_t t = totalBytes(), u = usedBytes(); return u < t ? t - u : 0; }
// For the status reply only: LittleFS.usedBytes() walks the whole file system (about 1 s on
// 10 MB), and status.json asked for it twice every 3 s, holding loop() up for ~2 s each time
// (31 Dec). The figure is display-only, so a value up to 60 s old is fine.
size_t usedBytesCached() {
    static size_t cached = 0;
    static uint32_t at = 0;
    if (!at || millis() - at > 60000) { cached = usedBytes(); at = millis() | 1; }
    return cached;
}

// ---------------------------------------------------------------- compressed parts
static String partPath(const String& key, const char* part, bool gzip) {
    return String(DIR) + "/" + key + "." + part + (gzip ? ".gz" : "");
}
static bool validPart(const char* part) { return !strcmp(part, "csv") || !strcmp(part, "raw"); }

static size_t fileSize(const String& path) {
    File f = LittleFS.open(path, "r");
    if (!f) return 0;
    size_t n = f.size();
    f.close();
    return n;
}

static bool readBytes(const String& path, std::string& out) {
    out.clear();
    File f = LittleFS.open(path, "r");
    if (!f) return false;
    out.resize(f.size());
    size_t n = out.empty() ? 0 : f.read((uint8_t*)&out[0], out.size());
    f.close();
    if (n != out.size()) { out.clear(); return false; }
    return true;
}

bool hasPart(const String& key, const char* part) {
    return validPart(part) && (LittleFS.exists(partPath(key, part, true)) || LittleFS.exists(partPath(key, part, false)));
}
bool partIsGz(const String& key, const char* part) { return validPart(part) && LittleFS.exists(partPath(key, part, true)); }
size_t partFileBytes(const String& key, const char* part) {
    if (!validPart(part)) return 0;
    size_t n = fileSize(partPath(key, part, true));
    return n ? n : fileSize(partPath(key, part, false));
}

bool readPart(const String& key, const char* part, std::string& out) {
    out.clear();
    if (!validPart(part)) return false;
    String gp = partPath(key, part, true);
    if (LittleFS.exists(gp)) {
        std::string z;
        if (!readBytes(gp, z)) return false;
        return gz::decompress((const uint8_t*)z.data(), z.size(), out);
    }
    return readBytes(partPath(key, part, false), out);
}

bool readPartGz(const String& key, const char* part, std::string& out) {
    out.clear();
    if (!validPart(part)) return false;
    String gp = partPath(key, part, true);
    if (LittleFS.exists(gp)) return readBytes(gp, out);
    std::string plain;
    if (!readBytes(partPath(key, part, false), plain)) return false;
    return gz::compressChecked((const uint8_t*)plain.data(), plain.size(), out);
}

bool writePartPrepared(const String& key, const char* part, const std::string& bytes, bool isGz) {
    if (!validPart(part)) return false;
    if (!write(partPath(key, part, isGz), (const uint8_t*)bytes.data(), bytes.size())) return false;
    LittleFS.remove(partPath(key, part, !isGz));    // only one form of each part
    return true;
}

bool writePart(const String& key, const char* part, const uint8_t* data, size_t len) {
    std::string z;
    if (gz::compressChecked(data, len, z)) return writePartPrepared(key, part, z, true);
    return writePartPrepared(key, part, std::string((const char*)data, len), false);
}

bool removePart(const String& key, const char* part) {
    if (!validPart(part)) return false;
    bool a = LittleFS.remove(partPath(key, part, true));
    bool b = LittleFS.remove(partPath(key, part, false));
    return a || b;
}

static bool compactOne(const String& key, const char* part) {
    String pp = partPath(key, part, false);
    if (!LittleFS.exists(pp) || LittleFS.exists(partPath(key, part, true))) return false;
    std::string plain, z;
    if (!readBytes(pp, plain) || !gz::compressChecked((const uint8_t*)plain.data(), plain.size(), z)) return false;
    if (z.size() + 4096 >= plain.size()) return false;              // no saving worth having
    if (!write(partPath(key, part, true), (const uint8_t*)z.data(), z.size())) return false;
    LittleFS.remove(pp);
    return true;
}

// ---------------------------------------------------------------- rolling store
static const char* HELD = "/config/held.txt";
static std::vector<String> g_held;
static bool g_heldLoaded = false;

static void loadHeld() {
    if (g_heldLoaded) return;
    g_heldLoaded = true;
    g_held.clear();
    String t = readText(HELD);
    int start = 0;
    while (start < (int)t.length()) {
        int nl = t.indexOf('\n', start);
        String k = nl < 0 ? t.substring(start) : t.substring(start, nl);
        k.trim();
        if (validKey(k)) g_held.push_back(k);
        if (nl < 0) break;
        start = nl + 1;
    }
    std::sort(g_held.begin(), g_held.end());
}

void setHeld(const std::vector<String>& keys) {
    g_held.clear();
    String out;
    for (auto& k : keys) if (validKey(k)) { g_held.push_back(k); out += k + "\n"; }
    std::sort(g_held.begin(), g_held.end());
    g_heldLoaded = true;
    if (!LittleFS.exists("/config")) LittleFS.mkdir("/config");
    write(HELD, out);
}
bool isHeld(const String& key) { loadHeld(); return std::binary_search(g_held.begin(), g_held.end(), key); }
size_t heldCount() { loadHeld(); return g_held.size(); }

size_t flashCost(std::initializer_list<size_t> sizes) {
    size_t blocks = 0;
    for (size_t n : sizes) if (n) blocks += (n + 4095) / 4096 + 1;   // data blocks + metadata
    return blocks * 4096;
}

// Settings, photos (~25 KB each), the held list and temporary files must always fit.
static const size_t RESERVE = 256 * 1024;

// When a flight was downloaded (epoch), from the start of its summary; 0 if unknown.
static time_t downloadedAt(const String& key) {
    File f = LittleFS.open(String(DIR) + "/" + key + ".json", "r");
    if (!f) return 0;
    char buf[200];
    size_t n = f.read((uint8_t*)buf, sizeof(buf) - 1);
    f.close();
    buf[n] = 0;
    const char* p = strstr(buf, "\"downloaded_at\": \"");
    if (!p) return 0;
    int y, mo, d, h, mi, se;
    if (sscanf(p + 18, "%d-%d-%dT%d:%d:%dZ", &y, &mo, &d, &h, &mi, &se) != 6) return 0;
    struct tm t = {};
    t.tm_year = y - 1900; t.tm_mon = mo - 1; t.tm_mday = d; t.tm_hour = h; t.tm_min = mi; t.tm_sec = se;
    return mktime(&t);      // the logger runs on UTC, so this is the UTC epoch
}

// Oldest first: by download time, then by key (flights with no clock first - they are old).
static std::vector<String> keysOldestFirst() {
    std::vector<std::pair<time_t, String>> v;
    for (auto& k : listKeys()) v.push_back({downloadedAt(k), k});
    std::sort(v.begin(), v.end(), [](const std::pair<time_t, String>& a, const std::pair<time_t, String>& b) {
        return a.first != b.first ? a.first < b.first : a.second < b.second;
    });
    std::vector<String> out;
    for (auto& p : v) out.push_back(p.second);
    return out;
}

bool makeRoom(size_t need, String& summary) {
    size_t want = need + RESERVE;
    if (freeBytes() >= want) return true;
    // 0. Leftovers of a flight whose summary was never written (a failed save before 1.2).
    {
        std::vector<String> orphans;
        File d = LittleFS.open(DIR);
        if (d) for (File f = d.openNextFile(); f; f = d.openNextFile()) {
            String n = f.name();
            int slash = n.lastIndexOf('/');
            if (slash >= 0) n = n.substring(slash + 1);
            int dot = n.indexOf('.');
            if (dot <= 0 || n.endsWith(".json")) continue;
            if (!exists(n.substring(0, dot))) orphans.push_back(String(DIR) + "/" + n);
        }
        for (auto& p : orphans) { LittleFS.remove(p); Con.println("[store] removed leftover " + p); }
    }
    std::vector<String> keys = keysOldestFirst();
    unsigned compacted = 0, rawGone = 0, logGone = 0, flightsGone = 0, unheld = 0;
    auto enough = [&]() { return freeBytes() >= want; };
    auto say = [&](const String& what) { Con.println("[store] making room: " + what); };

    // 1. Compress old uncompressed files (frees about three quarters of each).
    for (auto& k : keys) {
        for (const char* part : {"raw", "csv"}) {
            if (enough()) break;
            if (compactOne(k, part)) { compacted++; say("compressed " + k + "." + part); }
        }
        if (enough()) break;
    }
    // 2-4: flights the phone holds - raw dumps, then logs, then summaries; oldest first.
    // 5-7: the same for flights the phone hasn't got (last resort).
    for (int pass = 0; pass < 2 && !enough(); ++pass) {
        bool wantHeld = (pass == 0);
        for (int step = 0; step < 3 && !enough(); ++step) {
            for (auto& k : keys) {
                if (enough()) break;
                if (isHeld(k) != wantHeld) continue;
                if (step == 0 && hasPart(k, "raw")) { removePart(k, "raw"); rawGone++; say(k + " raw dump removed"); }
                else if (step == 1 && hasPart(k, "csv")) { removePart(k, "csv"); logGone++; say(k + " log removed"); }
                else if (step == 2 && exists(k)) { removeFlight(k); flightsGone++; say(k + " removed"); }
                else continue;
                if (!wantHeld) unheld++;
            }
        }
    }
    summary = "";
    auto add = [&](unsigned n, const char* what) {
        if (!n) return;
        if (summary.length()) summary += ", ";
        summary += String(n) + " " + what;
    };
    add(compacted, "old files compressed");
    add(rawGone, "old raw dumps removed");
    add(logGone, "old logs removed");
    add(flightsGone, "old flights removed");
    if (unheld) summary += String(" (") + unheld + " not yet on a phone)";
    return enough();
}

int compactOld(int maxFiles) {
    int n = 0;
    for (auto& k : keysOldestFirst()) {
        for (const char* part : {"raw", "csv"}) {
            if (n >= maxFiles) return n;
            if (compactOne(k, part)) n++;
        }
    }
    return n;
}

String storeJson() {
    unsigned flights = 0, full = 0, logOnly = 0, summaryOnly = 0, plain = 0;
    for (auto& k : listKeys()) {
        flights++;
        bool r = hasPart(k, "raw"), c = hasPart(k, "csv");
        if (r && c) full++; else if (c) logOnly++; else summaryOnly++;
        if (LittleFS.exists(partPath(k, "raw", false)) || LittleFS.exists(partPath(k, "csv", false))) plain++;
    }
    String j = "{\"total_kb\":" + String((unsigned)(totalBytes() / 1024));
    j += ",\"free_kb\":" + String((unsigned)(freeBytes() / 1024));
    j += ",\"flights\":" + String(flights) + ",\"full\":" + String(full) + ",\"log_only\":" + String(logOnly);
    j += ",\"summary_only\":" + String(summaryOnly) + ",\"held\":" + String((unsigned)heldCount());
    j += ",\"plain\":" + String(plain) + "}";
    return j;
}

String readText(const String& path) {
    File f = LittleFS.open(path, "r");
    if (!f) return String();
    String s;
    s.reserve(f.size() + 1);
    uint8_t buf[512];
    while (f.available()) {
        size_t n = f.read(buf, sizeof(buf));
        s.concat((const char*)buf, n);
    }
    f.close();
    return s;
}

bool validKey(const String& key) {
    int dash = key.indexOf('-');
    if (dash <= 0 || dash == (int)key.length() - 1 || key.length() > 24) return false;
    for (int i = 0; i < (int)key.length(); ++i)
        if (i != dash && !isDigit(key[i])) return false;
    return true;
}

static const char* HELIS = "/config/helis.txt";

static std::vector<std::pair<String, String>> loadHelis() {
    std::vector<std::pair<String, String>> v;
    String t = readText(HELIS);
    int start = 0;
    while (start < (int)t.length()) {
        int nl = t.indexOf('\n', start);
        String line = nl < 0 ? t.substring(start) : t.substring(start, nl);
        int eq = line.indexOf('=');
        if (eq > 0) v.push_back({line.substring(0, eq), line.substring(eq + 1)});
        if (nl < 0) break;
        start = nl + 1;
    }
    return v;
}

static String jsonEsc(const String& s) {
    String o;
    for (char c : s) {
        if (c == '"' || c == '\\') { o += '\\'; o += c; }
        else if ((uint8_t)c >= 0x20) o += c;
    }
    return o;
}

String helisJson() {
    String j = "{";
    bool first = true;
    for (auto& p : loadHelis()) {
        if (!first) j += ",";
        j += "\"" + jsonEsc(p.first) + "\":\"" + jsonEsc(p.second) + "\"";
        first = false;
    }
    return j + "}";
}

String heliName(const String& serial) {
    for (auto& p : loadHelis()) if (p.first == serial) return p.second;
    return String();
}

bool setHeliName(const String& serial, const String& name) {
    for (char c : serial) if (!isDigit(c)) return false;
    if (!serial.length() || name.length() > 40) return false;
    String clean;
    for (char c : name) if (c != '\n' && c != '\r' && c != '=') clean += c;
    auto v = loadHelis();
    bool found = false;
    for (auto it = v.begin(); it != v.end(); ++it) {
        if (it->first == serial) {
            if (clean.length()) it->second = clean; else v.erase(it);
            found = true;
            break;
        }
    }
    if (!found && clean.length()) v.push_back({serial, clean});
    String out;
    for (auto& p : v) out += p.first + "=" + p.second + "\n";
    if (!LittleFS.exists("/config")) LittleFS.mkdir("/config");
    return write(HELIS, out);
}

// ---------------------------------------------------------------- service details + photos
static const char* PHOTOS = "/photos";

bool validSerial(const String& serial) {
    if (!serial.length() || serial.length() > 10) return false;
    for (char c : serial) if (!isDigit(c)) return false;
    return true;
}

static String infoPath(const String& serial) { return "/config/heli_" + serial + ".txt"; }
String photoPath(const String& serial) { return String(PHOTOS) + "/" + serial + ".b64"; }

static String infoValue(const String& text, const char* key) {
    String k = String(key) + "=";
    int start = 0;
    while (start < (int)text.length()) {
        int nl = text.indexOf('\n', start);
        String line = nl < 0 ? text.substring(start) : text.substring(start, nl);
        if (line.startsWith(k)) return line.substring(k.length());
        if (nl < 0) break;
        start = nl + 1;
    }
    return String();
}

static bool cleanNumber(const String& in, String& out) {   // "" or a plain non-negative number
    out = "";
    for (char c : in) {
        if (isDigit(c) || c == '.') out += c;
        else if (c != ' ') return false;
    }
    return out.length() < 12;
}

String heliInfoJson() {
    std::vector<String> serials;
    auto addSerial = [&](const String& s) {
        if (!validSerial(s)) return;
        for (auto& x : serials) if (x == s) return;
        serials.push_back(s);
    };
    for (const char* dirName : {"/config", PHOTOS}) {
        File d = LittleFS.open(dirName);
        if (!d) continue;
        for (File f = d.openNextFile(); f; f = d.openNextFile()) {
            String n = f.name();
            int slash = n.lastIndexOf('/');
            if (slash >= 0) n = n.substring(slash + 1);
            if (n.startsWith("heli_") && n.endsWith(".txt")) addSerial(n.substring(5, n.length() - 4));
            else if (n.endsWith(".b64")) addSerial(n.substring(0, n.length() - 4));
        }
    }
    String j = "{";
    bool first = true;
    for (auto& s : serials) {
        String t = readText(infoPath(s));
        String sh = infoValue(t, "service_h"), sd = infoValue(t, "service_date"), iv = infoValue(t, "interval_h");
        size_t plen = 0;
        File pf = LittleFS.open(photoPath(s), "r");
        if (pf) { plen = pf.size(); pf.close(); }
        if (!first) j += ",";
        first = false;
        j += "\"" + s + "\":{";
        j += "\"service_h\":" + (sh.length() ? sh : String("null"));
        j += ",\"service_date\":" + (sd.length() ? "\"" + jsonEsc(sd) + "\"" : String("null"));
        j += ",\"interval_h\":" + (iv.length() ? iv : String("null"));
        j += ",\"photo_len\":" + String((unsigned)plen) + "}";
    }
    return j + "}";
}

bool setHeliInfo(const String& serial, const String& serviceH, const String& serviceDate, const String& intervalH) {
    if (!validSerial(serial)) return false;
    String sh, iv;
    if (!cleanNumber(serviceH, sh) || !cleanNumber(intervalH, iv)) return false;
    String sd;
    for (char c : serviceDate) if (isDigit(c) || c == '-') sd += c;
    if (sd.length() > 10) return false;
    if (!LittleFS.exists("/config")) LittleFS.mkdir("/config");
    if (!sh.length() && !sd.length() && !iv.length()) { LittleFS.remove(infoPath(serial)); return true; }
    String t = "service_h=" + sh + "\nservice_date=" + sd + "\ninterval_h=" + iv + "\n";
    return write(infoPath(serial), t);
}

bool photoChunk(const String& serial, int idx, int total, const String& b64) {
    if (!validSerial(serial) || idx < 0 || total < 1 || idx >= total || total > 64) return false;
    for (char c : b64) if (!(isAlphaNumeric(c) || c == '+' || c == '/' || c == '=')) return false;
    if (!LittleFS.exists(PHOTOS)) LittleFS.mkdir(PHOTOS);
    String tmp = photoPath(serial) + ".part";
    File f = LittleFS.open(tmp, idx == 0 ? "w" : "a");
    if (!f) return false;
    size_t n = f.print(b64);
    f.close();
    if (n != b64.length()) { LittleFS.remove(tmp); return false; }
    if (idx == total - 1) {
        LittleFS.remove(photoPath(serial));
        return LittleFS.rename(tmp, photoPath(serial));
    }
    return true;
}

bool removePhoto(const String& serial) {
    if (!validSerial(serial)) return false;
    LittleFS.remove(photoPath(serial) + ".part");
    return LittleFS.remove(photoPath(serial)) || true;
}

}  // namespace store
