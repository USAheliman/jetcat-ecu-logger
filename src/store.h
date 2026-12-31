#pragma once
// Flight storage on LittleFS. Each flight = up to three files in /flights:
//   <key>.json     summary + every HS reply as received (always plain text)
//   <key>.csv.gz   most recent run from the log, oldest row first   ("part" csv)
//   <key>.raw.gz   the complete XLO dump exactly as received          ("part" raw)
// The two parts are gzip-compressed (gz.h) - about a quarter of the size. Flights saved by
// firmware before 1.2 have them uncompressed (<key>.csv, <key>.raw); both are read the same,
// and "compact" (or the rolling store, when it needs room) compresses the old ones.
// key = "<ECU serial>-<runs OK>", e.g. "3934-0555". A key already present = duplicate.
//
// Rolling store: the logger never refuses a new flight for lack of space. Before a flight is
// saved, makeRoom() frees what it needs, oldest flights first: flights the phone app has said
// it holds (setHeld) lose their raw dump, then their log, then their summary; a flight the
// phone hasn't got is only touched if nothing else is left.
#include <Arduino.h>
#include <string>
#include <vector>

namespace store {
bool begin();
bool exists(const String& key);
bool write(const String& path, const uint8_t* data, size_t len);
inline bool write(const String& path, const String& text) { return write(path, (const uint8_t*)text.c_str(), text.length()); }
std::vector<String> listKeys();
bool printFile(const String& path, Print& out);
bool removeFlight(const String& key);
void removeAll();
size_t usedBytes();
size_t totalBytes();
size_t freeBytes();
size_t usedBytesCached();   // the same as usedBytes(), up to 60 s old: for status replies

// Flight parts ("csv", "raw"), compressed or not.
bool hasPart(const String& key, const char* part);
bool partIsGz(const String& key, const char* part);
size_t partFileBytes(const String& key, const char* part);    // size on flash (0 = none)
bool readPart(const String& key, const char* part, std::string& out);   // the original bytes
bool readPartGz(const String& key, const char* part, std::string& out); // gzip (compresses old plain files on the fly)
// Compress (checked) and write; keeps it uncompressed if compression fails. Removes the other form.
bool writePart(const String& key, const char* part, const uint8_t* data, size_t len);
// Already prepared bytes (gzip if isGz). Lets the caller compress first and make room for the result.
bool writePartPrepared(const String& key, const char* part, const std::string& bytes, bool isGz);
bool removePart(const String& key, const char* part);
int compactOld(int maxFiles);    // compress up to maxFiles old uncompressed parts; returns how many

// Rolling store.
void setHeld(const std::vector<String>& keys);   // the phone's complete list (replaces the last one)
bool isHeld(const String& key);
size_t heldCount();
// Free at least `need` bytes (plus a reserve for settings and photos). Each step is printed to
// the console and summed up in `summary`. false = could not free enough.
bool makeRoom(size_t need, String& summary);
// Bytes a set of new files will take on flash (4 KB blocks plus file overhead).
size_t flashCost(std::initializer_list<size_t> fileSizes);
String storeJson();     // {"total_kb":..,"free_kb":..,"flights":N,"full":N,"log_only":N,"summary_only":N,"held":N,"plain":N}

// Whole file as text ("" if missing). For files up to ~200 KB.
String readText(const String& path);
// Key looks like "<digits>-<digits>" (guards file paths built from API input).
bool validKey(const String& key);

// Heli names: ECU serial -> name, kept in /config/helis.txt as "serial=name" lines.
String helisJson();                                  // {"3934":"BO 105", ...}
bool setHeliName(const String& serial, const String& name);   // empty name = remove
String heliName(const String& serial);                       // "" if not named

// Per-heli service details and photo (Fleet page). Service: engine hours (ECU total run time)
// at the last service, its date and an optional service interval, kept in
// /config/heli_<serial>.txt as "key=value" lines. Photo: a small JPEG, kept base64-encoded in
// /photos/<serial>.b64 (sent to the pages as text, which works the same over WiFi and Bluetooth).
bool validSerial(const String& serial);
String heliInfoJson();     // {"3934":{"service_h":44.0,"service_date":"2026-11-01","interval_h":25,"photo_len":27000},...}
bool setHeliInfo(const String& serial, const String& serviceH, const String& serviceDate, const String& intervalH);
String photoPath(const String& serial);
bool photoChunk(const String& serial, int idx, int total, const String& b64);   // idx 0 starts a new photo
bool removePhoto(const String& serial);
}  // namespace store
