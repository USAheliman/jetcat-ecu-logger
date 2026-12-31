#pragma once
// JetTrace Logger :: owner.h - the logger's name and the phones that own it.
//
// Agreed with Mehul 14 Dec 2026 (pattern of Malcolm's LDRC receiver binding):
//  - Every logger has its own name: "JetTrace-A3F7" (last 4 hex digits of the chip's MAC),
//    renamable by an owner (up to 20 characters). The advert also carries the model name of
//    the ECU last read, e.g. "JetTrace-A3F7 · BO105", so the right one can be picked in the pits.
//  - A new (or released) logger is unclaimed: every phone has full access, as before
//    (older apps keep working). A phone claims it only while the claim window is open:
//    5 minutes after the logger powers up or wakes (ECU power or the button), after the ECU
//    is plugged in, or after the button is pressed. Switching on the model counts as being
//    there; nobody can claim someone else's logger from across the pits.
//  - Up to 4 owner phones. Further phones are added from an owner phone ("Add a phone"
//    opens a 2-minute window). An owner can remove a phone or release the logger (sale).
//  - Lost phone: hold the button for 10 seconds, or type "unclaim" in the USB console.
//  - Other phones may only look: status, flight list, a flight's figures and charts, models
//    and photos. Copying, deleting, settings, firmware updates and the console are refused.
//  - Requests over home WiFi and the USB console count as the owner (the owner set up the WiFi).
//
// Phones identify themselves with an "X-Phone" header (a random 32-hex key made once per app
// install and kept in its backups) and "X-Phone-Name" (shown in the owner list). Bluetooth
// sends it in the clear: this guards against mistakes and casual meddling, not a determined attacker.
#include <Arduino.h>

namespace owner {

enum class Role : uint8_t { Unclaimed, Owner, Other };

constexpr int      MAX_OWNERS     = 4;
constexpr uint32_t CLAIM_WINDOW_MS  = 5UL * 60 * 1000;
constexpr uint32_t INVITE_WINDOW_MS = 2UL * 60 * 1000;
constexpr uint32_t RELEASE_HOLD_MS  = 10000;
constexpr size_t   LOGGER_NAME_MAX = 20;

void begin(bool physicalWake);   // physicalWake: power-on, ECU or button (not the battery timer)
void poll();                      // from loop(): button, windows, advert updates
void pollButton();                // the button alone; also called while waiting on the ECU

// The ECU: called when it starts / stops answering, and with its serial once read.
void ecuConnected(bool on);
void noteEcuSerial(const String& serial);

String shortId();       // "A3F7"
String defaultName();   // "JetTrace-A3F7"
String name();          // custom name, or the default
String advertName();    // name plus the model name, at most 29 bytes
uint8_t advertFlags();  // bit0 claimed, bit1 claim window open, bit2 ECU connected, bit3 invite open
bool setName(const String& n);   // "" = back to the default; false = not allowed characters/length

bool validKey(const String& k);  // 32 hex digits
Role roleOf(const String& phoneKey);
bool claimed();
bool claimOpen();
uint32_t claimSecondsLeft();
bool inviteOpen();
uint32_t inviteSecondsLeft();

// Results: "ok", "already", "window_closed", "full", "bad_key"
String claim(const String& phoneKey, const String& phoneName);
void openInvite();
bool removePhone(const String& idPrefix);   // first 8 hex of the key
// Clears every owner and reopens the claim window. resetName (release from the app, e.g. a
// sale) also puts the name back to JetTrace-XXXX; the button and the console keep it.
void release(const char* why, bool resetName = false);

// LEDs: all three flash fast while this is true (owner cleared by the button).
bool flashing();

// JSON for /api/owner.json; `forKey` decides whether the owner list is included.
String json(const String& forKey, bool viaWifiOrSerial);
String consoleText();
}  // namespace owner
