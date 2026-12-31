// JetTrace Logger :: owner.cpp - see owner.h for the rules.
#include "owner.h"
#include "logger.h"

#include <Preferences.h>
#include <driver/gpio.h>

#include "config.h"
#include "console.h"
#include "net.h"
#include "store.h"

namespace owner {

static Preferences prefs;
static String keys[MAX_OWNERS], phones[MAX_OWNERS];
static int count = 0;
static String customName;
static String ecuSerial;           // last ECU read (kept, so the advert shows the model after a wake)
static bool ecuOn = false;
static bool claimEver = false;     // a claim window has been opened since boot
static uint32_t claimStart = 0;
static bool inviteEver = false;
static uint32_t inviteStart = 0;
static bool releasedByHold = false;
static uint32_t flashUntil = 0;
static String modelName;           // the model name for ecuSerial (store::heliName), cached
static uint32_t modelReadMs = 0;
static String advName;             // last values put on the air
static uint8_t advFlags = 0xFF;

static String hex4(uint8_t a, uint8_t b) {
    char s[5];
    snprintf(s, sizeof(s), "%02X%02X", a, b);
    return String(s);
}

String shortId() {
    static String id;
    if (!id.length()) {
        uint64_t mac = ESP.getEfuseMac();             // factory MAC, byte 0 in the lowest bits
        id = hex4((uint8_t)(mac >> 32), (uint8_t)(mac >> 40));
    }
    return id;
}

String defaultName() { return "JetTrace-" + shortId(); }
String name() { return customName.length() ? customName : defaultName(); }

// Cut to at most `max` bytes without splitting a UTF-8 character.
static String cutUtf8(const String& s, size_t max) {
    if (s.length() <= max) return s;
    size_t n = max;
    while (n > 0 && ((uint8_t)s[n] & 0xC0) == 0x80) --n;
    String o = s.substring(0, n);
    o.trim();
    return o;
}

String advertName() {
    // A name the owner chose is shown exactly as set (a logger may move between models);
    // the default name gets the model name of the ECU it last read.
    if (customName.length()) return cutUtf8(customName, 29);
    String n = defaultName();
    String model = modelName;
    model.trim();
    String lowN = n, lowM = model;
    lowN.toLowerCase(); lowM.toLowerCase();
    // The scan response holds 31 bytes: 2 for the field header, so 29 for the name.
    if (!model.length() || lowN.indexOf(lowM) >= 0) return cutUtf8(n, 29);
    const char* dot = " \xC2\xB7 ";            // " · "
    size_t room = 29 - n.length() - 4;
    if (n.length() + 4 >= 29 || room < 3) return cutUtf8(n, 29);
    return n + dot + cutUtf8(model, room);
}

bool claimed() { return count > 0; }

bool claimOpen() { return !claimed() && claimEver && millis() - claimStart < CLAIM_WINDOW_MS; }
uint32_t claimSecondsLeft() { return claimOpen() ? (CLAIM_WINDOW_MS - (millis() - claimStart)) / 1000 : 0; }
bool inviteOpen() { return claimed() && count < MAX_OWNERS && inviteEver && millis() - inviteStart < INVITE_WINDOW_MS; }
uint32_t inviteSecondsLeft() { return inviteOpen() ? (INVITE_WINDOW_MS - (millis() - inviteStart)) / 1000 : 0; }

uint8_t advertFlags() {
    return (claimed() ? 1 : 0) | (claimOpen() ? 2 : 0) | (ecuOn ? 4 : 0) | (inviteOpen() ? 8 : 0);
}

static void openClaimWindow() { claimEver = true; claimStart = millis(); }

static void save() {
    prefs.putUChar("n", (uint8_t)count);
    for (int i = 0; i < MAX_OWNERS; ++i) {
        String k = "k" + String(i), p = "p" + String(i);
        if (i < count) { prefs.putString(k.c_str(), keys[i]); prefs.putString(p.c_str(), phones[i]); }
        else { prefs.remove(k.c_str()); prefs.remove(p.c_str()); }
    }
}

static void attachButton();
void begin(bool physicalWake) {
    attachButton();
    prefs.begin("owner", false);
    count = min((int)prefs.getUChar("n", 0), MAX_OWNERS);
    int good = 0;
    for (int i = 0; i < count; ++i) {
        String k = prefs.getString(("k" + String(i)).c_str(), "");
        String p = prefs.getString(("p" + String(i)).c_str(), "");
        if (validKey(k)) { keys[good] = k; phones[good] = p; ++good; }
    }
    if (good != count) { count = good; save(); }
    customName = prefs.getString("name", "");
    ecuSerial = prefs.getString("ecu", "");
    if (ecuSerial.length()) modelName = store::heliName(ecuSerial);
    if (physicalWake) openClaimWindow();
    Con.printf("[owner] %s, %s\n", name().c_str(),
               claimed() ? (String(count) + " owner phone" + (count == 1 ? "" : "s")).c_str()
                         : (claimOpen() ? "unclaimed - a phone can claim it for 5 min" : "unclaimed"));
}

void ecuConnected(bool on) {
    if (on && !ecuOn) openClaimWindow();
    ecuOn = on;
}

void noteEcuSerial(const String& serial) {
    if (!store::validSerial(serial) || serial == ecuSerial) return;
    ecuSerial = serial;
    prefs.putString("ecu", serial);
    modelName = store::heliName(serial);
}

bool setName(const String& raw) {
    String n = raw;
    n.trim();
    if (n.length() > LOGGER_NAME_MAX) return false;
    for (char c : n) if ((uint8_t)c < 0x20 || (uint8_t)c > 0x7E) return false;
    if (n == defaultName()) n = "";
    customName = n;
    if (n.length()) prefs.putString("name", n); else prefs.remove("name");
    Con.println("[owner] name: " + name());
    return true;
}

bool validKey(const String& k) {
    if (k.length() != 32) return false;
    for (char c : k) if (!isxdigit((unsigned char)c)) return false;
    return true;
}

static int indexOf(const String& k) {
    if (!validKey(k)) return -1;
    for (int i = 0; i < count; ++i) if (keys[i].equalsIgnoreCase(k)) return i;
    return -1;
}

Role roleOf(const String& k) {
    if (!claimed()) return Role::Unclaimed;
    return indexOf(k) >= 0 ? Role::Owner : Role::Other;
}

static String cleanPhoneName(const String& raw) {
    String o;
    for (char c : raw) if ((uint8_t)c >= 0x20 && c != '"' && c != '\\') o += c;
    o.trim();
    return cutUtf8(o.length() ? o : String("Phone"), 30);
}

String claim(const String& k, const String& phoneName) {
    if (!validKey(k)) return "bad_key";
    int i = indexOf(k);
    if (i >= 0) {                                   // already an owner: just refresh the name
        String pn = cleanPhoneName(phoneName);
        if (pn != phones[i]) { phones[i] = pn; save(); }
        return "already";
    }
    if (!claimOpen() && !inviteOpen()) return "window_closed";
    if (count >= MAX_OWNERS) return "full";
    keys[count] = k;
    phones[count] = cleanPhoneName(phoneName);
    ++count;
    save();
    inviteEver = false;                             // one phone per invitation
    Con.printf("[owner] %s claimed by %s (%d owner phone%s)\n", name().c_str(), phones[count - 1].c_str(),
               count, count == 1 ? "" : "s");
    return "ok";
}

void openInvite() {
    inviteEver = true;
    inviteStart = millis();
    Con.println("[owner] add a phone: open for 2 min");
}

bool removePhone(const String& prefix) {
    if (prefix.length() < 8) return false;
    for (int i = 0; i < count; ++i) {
        if (keys[i].substring(0, 8).equalsIgnoreCase(prefix)) {
            Con.println("[owner] removed " + phones[i]);
            for (int j = i; j < count - 1; ++j) { keys[j] = keys[j + 1]; phones[j] = phones[j + 1]; }
            --count;
            save();
            if (!claimed()) openClaimWindow();
            return true;
        }
    }
    return false;
}

void release(const char* why, bool resetName) {
    count = 0;
    save();
    if (resetName && customName.length()) { customName = ""; prefs.remove("name"); }
    inviteEver = false;
    openClaimWindow();
    Con.printf("[owner] released (%s): unclaimed, a phone can claim it for 5 min\n", why);
}

bool flashing() { return (int32_t)(flashUntil - millis()) > 0; }

static bool buttonDown() {
    for (int p : {cfg::PIN_WAKE_BUTTON, cfg::PIN_BOOT_BUTTON})
        if (p >= 0 && digitalRead(p) == LOW) return true;
    return false;
}

// Button: a press opens the claim window and stops any trend or fault lights; held for 10 s it
// clears the owners. Presses are caught by an interrupt on both edges, so none is missed while
// loop() is busy. 31 Dec: with the app connected, loop() and even the ECU wait hook were held up
// for 2-3 s at a time, and polling the pin missed whole presses (Mehul needed 3 presses; the
// console showed one "down" for three). A press counts when down for over 50 ms (bounce is shorter).
static volatile uint32_t isrDownAt = 0;
static volatile bool isrDown = false;
static volatile uint32_t isrPresses = 0, isrLastHeld = 0;
static void IRAM_ATTR buttonIsr() {
    bool down = false;
    for (int p : {cfg::PIN_WAKE_BUTTON, cfg::PIN_BOOT_BUTTON})
        if (p >= 0 && gpio_get_level((gpio_num_t)p) == 0) down = true;
    uint32_t now = millis();
    if (down && !isrDown) { isrDown = true; isrDownAt = now; }
    else if (!down && isrDown) {
        isrDown = false;
        if (now - isrDownAt > 50) { isrLastHeld = now - isrDownAt; isrPresses++; }
    }
}
static void attachButton() {
    for (int p : {cfg::PIN_WAKE_BUTTON, cfg::PIN_BOOT_BUTTON})
        if (p >= 0) attachInterrupt(digitalPinToInterrupt(p), buttonIsr, CHANGE);
    if (buttonDown()) { isrDown = true; isrDownAt = millis(); }   // held through the wake
}

void pollButton() {
    static uint32_t seenPresses = 0;
    // Held 10 s: release the owners (checked from the level, as before).
    if (isrDown && !releasedByHold && millis() - isrDownAt >= RELEASE_HOLD_MS && buttonDown()) {
        releasedByHold = true;
        release("button held 10 s");
        flashUntil = millis() + 3000;
    }
    if (!isrDown && !buttonDown()) {
        uint32_t n = isrPresses;
        if (n != seenPresses) {
            uint32_t got = n - seenPresses;
            seenPresses = n;
            if (releasedByHold) { releasedByHold = false; return; }   // that was the 10 s hold
            Con.printf("[button] press (%lu ms)%s\n", (unsigned long)isrLastHeld,
                       got > 1 ? (" x" + String((unsigned long)got)).c_str() : "");
            openClaimWindow();
            g_trendOffRequested = true;   // a short press also stops the trend lights (main.cpp)
            g_faultClearRequested = true; // and the fault lights
        } else if (releasedByHold) releasedByHold = false;
    }
}

void poll() {
    pollButton();

    // Keep the advert in step with the name, the model and the flags.
    static uint32_t lastCheck = 0;
    if (millis() - lastCheck < 500) return;
    lastCheck = millis();
    if (ecuSerial.length() && millis() - modelReadMs > 5000) {   // the model may have been renamed
        modelReadMs = millis();
        modelName = store::heliName(ecuSerial);
    }
    String n = advertName();
    uint8_t f = advertFlags();
    if (n != advName || f != advFlags) {
        advName = n;
        advFlags = f;
        net::refreshAdvert(n, f, shortId());
    }
}

static String esc(const String& s) {
    String o;
    for (char c : s) {
        if (c == '"' || c == '\\') { o += '\\'; o += c; }
        else if ((uint8_t)c >= 0x20) o += c;
    }
    return o;
}

String json(const String& forKey, bool trusted) {
    Role r = trusted ? (claimed() ? Role::Owner : Role::Unclaimed) : roleOf(forKey);
    const char* you = r == Role::Owner ? "owner" : r == Role::Other ? "other" : "unclaimed";
    String j = "{\"id\":\"" + shortId() + "\",\"name\":\"" + esc(name()) + "\",\"default_name\":\"" + defaultName() +
               "\",\"advert\":\"" + esc(advertName()) + "\",\"claimed\":" + (claimed() ? "true" : "false") +
               ",\"you\":\"" + you + "\",\"claim_open\":" + (claimOpen() ? "true" : "false") +
               ",\"claim_s\":" + String(claimSecondsLeft()) + ",\"invite_open\":" + (inviteOpen() ? "true" : "false") +
               ",\"invite_s\":" + String(inviteSecondsLeft()) + ",\"count\":" + String(count) +
               ",\"max\":" + String(MAX_OWNERS);
    if (r == Role::Owner) {
        j += ",\"owners\":[";
        for (int i = 0; i < count; ++i) {
            if (i) j += ",";
            j += "{\"id\":\"" + keys[i].substring(0, 8) + "\",\"name\":\"" + esc(phones[i]) + "\",\"you\":" +
                 (!trusted && keys[i].equalsIgnoreCase(forKey) ? "true" : "false") + "}";
        }
        j += "]";
    }
    return j + "}";
}

String consoleText() {
    String t = "name: " + name();
    if (customName.length()) t += " (default " + defaultName() + ")";
    t += "\nadvertised as: " + advertName() + "\n";
    if (!claimed()) {
        t += "owner: none (unclaimed)";
        if (claimOpen()) t += ", claim window open " + String(claimSecondsLeft()) + " s\n";
        else t += ", claim window closed - press the button or plug in the ECU\n";
    }
    for (int i = 0; i < count; ++i) t += "owner " + String(i + 1) + ": " + phones[i] + " (" + keys[i].substring(0, 8) + ")\n";
    if (inviteOpen()) t += "add a phone: open " + String(inviteSecondsLeft()) + " s\n";
    return t;
}

}  // namespace owner
