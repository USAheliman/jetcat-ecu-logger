#pragma once
// Shared state between the download state machine (main.cpp) and the API (api.cpp).
#include <Arduino.h>
#include <time.h>

extern String   g_lastResult;          // last download result, for status
extern int      g_trendLevel;          // trend flag on the last flight: 0 none, 1 note, 2 check
extern String   g_trendKey;            // the flight that flag belongs to
extern volatile bool g_trendOffRequested;   // "Seen it" on a phone, or a short button press: lights off
extern bool     g_faultLatched;        // the last download failed; fault lights until cleared
extern String   g_failKey;             // the flight it was for (serial-run), if known
extern volatile bool g_faultClearRequested; // button press or the app's OK: fault lights off
extern volatile bool g_downloading;    // true while talking to the ECU
extern volatile bool g_downloadRequested;
extern size_t   g_dumpBytes;           // bytes received so far in the current XLO dump
extern const char* FW;

const char* stateName();
bool clockValid();
void setClock(time_t epoch, const char* source);   // system clock + RTC if fitted
bool rtcPresent();
