// VBar telemetry sniffer for the ESP32-S3 DevKitC-1 (JetTrace RC, Dec 2026)
//
// Listens, and only listens, to the JR lead between the JetCat telemetry adapter and the
// Mikado VBar (tap on GPIO15). On start-up it measures the line with the RMT peripheral to
// find the bit rate and polarity, then captures with UART1 and logs every message with a
// time stamp to the console and to a file in flash.
//
// Optional: read-only "1,RAC,1" polling of the ECU on GPIO18 (RX) / GPIO17 (TX), 9600 8N1,
// the same pins and command as the logger, for time-aligned EGT / rpm / pump V.
// Only use it if the ECU ground and the JR ground are already joined (see README).
//
// Line types in the log (time = seconds since boot):
//   I  info            F  message: end time, length, gap before it (us), hex bytes
//   M  marker (BOOT button or "m" command)      E  ECU RAC reply
//   X  UART error counts                        R  raw edges (level:microseconds)
//   S  scan result
//
// REPLAY TEST ("replay on"): the board pretends to be the JetCat telemetry adapter. After each
// VBar request (A, 14 bytes "55 DC ...") it answers with the next recorded pair of adapter
// replies (B, C) from replay_data.h. Only with the real adapter UNPLUGGED. The pin then drives
// low only (open drain) through the series resistor; it never drives high. Off at every boot.

#include <Arduino.h>
#include <LittleFS.h>
#include <vector>
#include <algorithm>
#include "driver/rmt.h"
#include "driver/uart.h"
#include "driver/gpio.h"
#include "freertos/ringbuf.h"
#include "esp_timer.h"
#include "esp_rom_gpio.h"
#include "rom/ets_sys.h"
#include "soc/uart_periph.h"
#include "replay_data.h"

// ------------------------------------------------------------------ pins and settings
static const int PIN_TAP = 15;           // VBar lead signal, through 4.7k or a divider
static const int PIN_ECU_RX = 18;        // ECU phone socket pin 1 (TxD)
static const int PIN_ECU_TX = 17;        // ECU phone socket pin 6 (RxD)
static const int PIN_BOOT = 0;           // BOOT button = marker
static const int PIN_LED_POWER = 4;      // red
static const int PIN_LED_CONNECTED = 5;  // yellow: flashes on each message
static const int PIN_LED_TRANSFER = 6;   // green: ECU polling on

static const uart_port_t TAP_UART = UART_NUM_1;
static const rmt_channel_t TAP_RMT = RMT_CHANNEL_4;   // first RX channel on the S3
static const uint32_t RMT_TICKS_PER_US = 10;          // 80 MHz / 8
static const int FULL_THR = 100;                      // UART RX FIFO full threshold

// ------------------------------------------------------------------ output (any task -> console + file)
static RingbufHandle_t outRb;
static volatile uint32_t outDrops = 0;
static File capFile;
static String capName;
static uint32_t lastFlush = 0;

static void out(const char* fmt, ...) {
    char buf[1800];
    va_list ap;
    va_start(ap, fmt);
    int n = vsnprintf(buf, sizeof(buf) - 2, fmt, ap);
    va_end(ap);
    if (n < 0) return;
    if (n > (int)sizeof(buf) - 3) n = sizeof(buf) - 3;
    buf[n++] = '\r';
    buf[n++] = '\n';
    if (xRingbufferSend(outRb, buf, n, 0) != pdTRUE) outDrops++;
}

static void ts(char* s, size_t len, int64_t us) {
    snprintf(s, len, "%lld.%06lld", (long long)(us / 1000000), (long long)(us % 1000000));
}

static void drainOutput() {
    for (int i = 0; i < 64; ++i) {
        size_t sz;
        char* p = (char*)xRingbufferReceive(outRb, &sz, 0);
        if (!p) break;
        Serial.write((const uint8_t*)p, sz);
        if (capFile) capFile.write((const uint8_t*)p, sz);
        vRingbufferReturnItem(outRb, p);
    }
    if (capFile && millis() - lastFlush > 1000) {
        capFile.flush();
        lastFlush = millis();
    }
}

// ------------------------------------------------------------------ capture state
struct CapCfg {
    uint32_t baud = 0;
    uart_parity_t parity = UART_PARITY_DISABLE;
    uart_stop_bits_t stop = UART_STOP_BITS_1;
    bool inverted = false;
    int gapChars = 2;   // a pause longer than this many characters ends a message
};
static CapCfg cfg;
static volatile bool capRunning = false;
static volatile bool capStopReq = false;
static volatile bool capTaskIdle = true;
static QueueHandle_t uartQ = nullptr;
static volatile uint32_t nFrames = 0, nBytes = 0, nFerr = 0, nPerr = 0, nBrk = 0, nOvf = 0;
static volatile int64_t lastFrameUs = 0;

// replay test state
static volatile bool replayOn = false;
static volatile uint32_t replayIdx = 0, replaySent = 0, replayA = 0;
static int64_t replayLastA = 0;
static volatile uint32_t replayLoops = 0;
// "flip" test: XOR a mask into one byte of the replayed replies (B, C or both)
static volatile int flipByte = -1;        // -1 = off; 2..19 are the payload bytes
static volatile uint8_t flipMask = 0;
static volatile uint8_t flipWhich = 3;    // 1 = B, 2 = C, 3 = both

static void replayPins(bool on) {
    if (on) {
        // one pin for both directions: open-drain output (pulls low only) + input
        gpio_set_direction((gpio_num_t)PIN_TAP, GPIO_MODE_INPUT_OUTPUT_OD);
        gpio_set_pull_mode((gpio_num_t)PIN_TAP, GPIO_PULLUP_ONLY);
        esp_rom_gpio_connect_out_signal(PIN_TAP, UART_PERIPH_SIGNAL(TAP_UART, SOC_UART_TX_PIN_IDX), false, false);
        esp_rom_gpio_connect_in_signal(PIN_TAP, UART_PERIPH_SIGNAL(TAP_UART, SOC_UART_RX_PIN_IDX), false);
    } else {
        gpio_set_direction((gpio_num_t)PIN_TAP, GPIO_MODE_INPUT);   // output off: listen only
        gpio_set_pull_mode((gpio_num_t)PIN_TAP, GPIO_FLOATING);
        esp_rom_gpio_connect_in_signal(PIN_TAP, UART_PERIPH_SIGNAL(TAP_UART, SOC_UART_RX_PIN_IDX), false);
    }
}

static const char* fmtName(const CapCfg& c) {
    static char s[8];
    char p = c.parity == UART_PARITY_EVEN ? 'E' : c.parity == UART_PARITY_ODD ? 'O' : 'N';
    snprintf(s, sizeof(s), "8%c%d", p, c.stop == UART_STOP_BITS_2 ? 2 : 1);
    return s;
}

static float charTimeUs(const CapCfg& c) {
    int bits = 1 + 8 + (c.parity != UART_PARITY_DISABLE ? 1 : 0) + (c.stop == UART_STOP_BITS_2 ? 2 : 1);
    return c.baud ? bits * 1e6f / c.baud : 0;
}

// message assembly (capture task only)
static uint8_t frame[4096];
static size_t frameLen = 0;
static int64_t frameLastRx = 0;
static int64_t prevFrameEnd = 0;

static void out(const char* fmt, ...);

// Answer one VBar request with the next recorded adapter reply pair (capture task only).
static void replyToA(int64_t seenUs) {
    float ct = charTimeUs(cfg);
    int64_t aEnd = seenUs - (int64_t)(cfg.gapChars * ct);   // RX timeout fires gapChars after the end
    replayA++;
    if (replayLastA == 0 || aEnd - replayLastA > 1000000) {
        replayIdx = 0;
        out("I replay: VBar requests (re)started, playing recorded replies from the beginning");
    }
    replayLastA = aEnd;
    if (replayIdx >= REPLAY_N) {                            // loop: start the recording again
        replayIdx = 0;
        replayLoops++;
        out("I replay: end of recording, starting again (loop %u)", (unsigned)replayLoops);
    }
    static uint8_t b[21], c[21];
    memcpy(b, REPLAY[replayIdx][0], 21);
    memcpy(c, REPLAY[replayIdx][1], 21);
    int fb = flipByte;
    if (fb >= 0 && fb < 21) {
        if (flipWhich & 1) b[fb] ^= flipMask;
        if (flipWhich & 2) c[fb] ^= flipMask;
    }
    int64_t target = aEnd + 2300;                           // the adapter answers ~2.3 ms after A
    while (esp_timer_get_time() < target) { }
    uart_write_bytes(TAP_UART, (const char*)b, 21);
    uart_wait_tx_done(TAP_UART, pdMS_TO_TICKS(20));
    ets_delay_us(300);                                      // then ~0.3 ms gap before C
    uart_write_bytes(TAP_UART, (const char*)c, 21);
    uart_wait_tx_done(TAP_UART, pdMS_TO_TICKS(20));
    replayIdx++;
    replaySent++;
    if (replayIdx % 50 == 0) out("I replay: %u cycles answered", (unsigned)replayIdx);
}

static void flushFrame(int64_t endUs) {
    if (!frameLen) return;
    float ct = charTimeUs(cfg);
    int64_t startUs = endUs - (int64_t)(frameLen * ct) - (int64_t)(cfg.gapChars * ct);
    int64_t gap = prevFrameEnd ? startUs - prevFrameEnd : 0;
    prevFrameEnd = endUs;
    char t[24];
    ts(t, sizeof(t), endUs);
    // up to 512 bytes per line; longer messages continue on "F+" lines
    for (size_t off = 0; off < frameLen; off += 512) {
        size_t n = std::min((size_t)512, frameLen - off);
        static char hex[512 * 3 + 1];
        char* h = hex;
        for (size_t i = 0; i < n; ++i) h += sprintf(h, "%02X ", frame[off + i]);
        if (h > hex) h[-1] = 0; else *h = 0;
        if (off == 0) out("F %s %u %lld | %s", t, (unsigned)frameLen, (long long)gap, hex);
        else out("F+ %s | %s", t, hex);
    }
    nFrames++;
    nBytes += frameLen;
    lastFrameUs = endUs;
    bool isA = frameLen == 14 && frame[0] == 0x55 && frame[1] == 0xDC;
    frameLen = 0;
    if (replayOn && isA) replyToA(endUs);
}

static void captureTask(void*) {
    uint8_t tmp[256];
    uint32_t lastErrReport = 0, rFerr = 0, rPerr = 0, rBrk = 0, rOvf = 0;
    for (;;) {
        if (!capRunning || capStopReq) {
            if (frameLen) flushFrame(frameLastRx);
            capTaskIdle = true;
            vTaskDelay(pdMS_TO_TICKS(10));
            continue;
        }
        capTaskIdle = false;
        uart_event_t ev;
        if (xQueueReceive(uartQ, &ev, pdMS_TO_TICKS(5))) {
            switch (ev.type) {
                case UART_DATA: {
                    int64_t now = esp_timer_get_time();
                    size_t left = ev.size;
                    while (left) {
                        int r = uart_read_bytes(TAP_UART, tmp, std::min(left, sizeof(tmp)), 0);
                        if (r <= 0) break;
                        for (int i = 0; i < r; ++i) {
                            if (frameLen < sizeof(frame)) frame[frameLen++] = tmp[i];
                        }
                        left -= r;
                    }
                    frameLastRx = now;
                    // A chunk smaller than the FIFO threshold came from the RX timeout,
                    // i.e. the line went quiet: the message is complete.
                    if (ev.size < FULL_THR) flushFrame(now);
                    break;
                }
                case UART_FIFO_OVF:
                case UART_BUFFER_FULL:
                    nOvf++;
                    uart_flush_input(TAP_UART);
                    xQueueReset(uartQ);
                    break;
                case UART_FRAME_ERR: nFerr++; break;
                case UART_PARITY_ERR: nPerr++; break;
                case UART_BREAK: nBrk++; break;
                default: break;
            }
        } else if (frameLen && esp_timer_get_time() - frameLastRx > 5000) {
            flushFrame(frameLastRx);
        }
        if (millis() - lastErrReport > 5000) {
            lastErrReport = millis();
            if (nFerr != rFerr || nPerr != rPerr || nBrk != rBrk || nOvf != rOvf) {
                rFerr = nFerr; rPerr = nPerr; rBrk = nBrk; rOvf = nOvf;
                char t[24];
                ts(t, sizeof(t), esp_timer_get_time());
                out("X %s framing=%u parity=%u break=%u overflow=%u", t,
                    (unsigned)rFerr, (unsigned)rPerr, (unsigned)rBrk, (unsigned)rOvf);
            }
        }
    }
}

static void stopCapture() {
    if (!capRunning) return;
    if (replayOn) { replayOn = false; replayPins(false); out("I replay off"); }
    capStopReq = true;
    for (int i = 0; i < 100 && !capTaskIdle; ++i) delay(5);
    capRunning = false;
    uart_driver_delete(TAP_UART);
    uartQ = nullptr;
    capStopReq = false;
    out("I capture stopped");
}

static void startCapture() {
    stopCapture();
    uart_config_t uc = {};
    uc.baud_rate = (int)cfg.baud;
    uc.data_bits = UART_DATA_8_BITS;
    uc.parity = cfg.parity;
    uc.stop_bits = cfg.stop;
    uc.flow_ctrl = UART_HW_FLOWCTRL_DISABLE;
    uc.source_clk = UART_SCLK_APB;
    uart_driver_install(TAP_UART, 16384, 0, 64, &uartQ, 0);
    uart_param_config(TAP_UART, &uc);
    // RX only: TX is left unassigned, so this pin can never drive the VBar line.
    uart_set_pin(TAP_UART, UART_PIN_NO_CHANGE, PIN_TAP, UART_PIN_NO_CHANGE, UART_PIN_NO_CHANGE);
    gpio_set_pull_mode((gpio_num_t)PIN_TAP, GPIO_FLOATING);   // no pull: must not load the VBar line
    uart_set_line_inverse(TAP_UART, cfg.inverted ? UART_SIGNAL_RXD_INV : 0);
    uart_set_rx_timeout(TAP_UART, cfg.gapChars);
    uart_set_rx_full_threshold(TAP_UART, FULL_THR);
    frameLen = 0;
    prevFrameEnd = 0;
    nFrames = nBytes = nFerr = nPerr = nBrk = nOvf = 0;
    capRunning = true;
    out("I capture on GPIO%d: %u baud %s %s, message gap %d chars (%.0f us)", PIN_TAP,
        (unsigned)cfg.baud, fmtName(cfg), cfg.inverted ? "inverted" : "normal", cfg.gapChars,
        cfg.gapChars * charTimeUs(cfg));
}

// ------------------------------------------------------------------ RMT (edge timing)
static bool rmtStart() {
    rmt_config_t c = RMT_DEFAULT_CONFIG_RX((gpio_num_t)PIN_TAP, TAP_RMT);
    c.clk_div = 8;                              // 0.1 us per tick
    c.mem_block_num = 4;
    c.rx_config.filter_en = true;
    c.rx_config.filter_ticks_thresh = 10;       // ignore glitches < 125 ns
    c.rx_config.idle_threshold = 30000;         // 3 ms quiet ends a burst
    if (rmt_config(&c) != ESP_OK) return false;
    if (rmt_driver_install(TAP_RMT, 32768, 0) != ESP_OK) return false;
    gpio_set_pull_mode((gpio_num_t)PIN_TAP, GPIO_FLOATING);   // no pull: must not load the VBar line
    rmt_rx_start(TAP_RMT, true);
    return true;
}

static void rmtStop() {
    rmt_rx_stop(TAP_RMT);
    rmt_driver_uninstall(TAP_RMT);
    if (capRunning) {   // give the pin back to the UART
        uart_set_pin(TAP_UART, UART_PIN_NO_CHANGE, PIN_TAP, UART_PIN_NO_CHANGE, UART_PIN_NO_CHANGE);
        gpio_set_pull_mode((gpio_num_t)PIN_TAP, GPIO_FLOATING);   // no pull: must not load the VBar line
    }
}

static const uint32_t STD_BAUDS[] = {2400, 4800, 9600, 14400, 19200, 28800, 38400, 57600,
                                     76800, 100000, 115200, 125000, 128000, 153600, 200000,
                                     230400, 250000, 256000, 400000, 460800, 500000, 921600,
                                     1000000, 1500000, 2000000};

// Measure the line for up to ms; fills cfg.baud / cfg.inverted. Returns false if too few edges.
static bool scan(uint32_t ms) {
    if (!rmtStart()) { out("S RMT start failed"); return false; }
    RingbufHandle_t rb;
    rmt_get_ringbuf_handle(TAP_RMT, &rb);
    std::vector<uint32_t> d;
    d.reserve(6000);
    uint32_t bursts = 0, startLow = 0, startHigh = 0;
    struct B { uint32_t tMs; uint32_t ticks; uint8_t lvl; };
    std::vector<B> blist;
    uint32_t t0 = millis();
    while (millis() - t0 < ms && d.size() < 6000) {
        size_t sz = 0;
        rmt_item32_t* it = (rmt_item32_t*)xRingbufferReceive(rb, &sz, pdMS_TO_TICKS(50));
        if (!it) continue;
        size_t n = sz / sizeof(rmt_item32_t);
        if (n) {
            bursts++;
            if (it[0].level0) startHigh++; else startLow++;
            uint32_t tot = 0;
            for (size_t i = 0; i < n; ++i) {
                if (it[i].duration0) { d.push_back(it[i].duration0); tot += it[i].duration0; }
                if (it[i].duration1) { d.push_back(it[i].duration1); tot += it[i].duration1; }
            }
            if (blist.size() < 40) blist.push_back({millis() - t0, tot, (uint8_t)it[0].level0});
        }
        vRingbufferReturnItem(rb, it);
    }
    rmtStop();
    if (d.size() < 50) {
        out("S no signal on GPIO%d (%u edges in %u ms). Check the tap wiring and that the VBar is powered.",
            PIN_TAP, (unsigned)d.size(), (unsigned)ms);
        return false;
    }
    std::vector<uint32_t> s = d;
    std::sort(s.begin(), s.end());
    float w = s[s.size() / 50];   // 2nd percentile = shortest real pulse, about one bit
    float T = w;
    for (int pass = 0; pass < 3; ++pass) {
        double sumD = 0, sumN = 0;
        for (uint32_t v : d) {
            int k = (int)lroundf(v / T);
            if (k >= 1 && k <= 10 && fabsf(v - k * T) < 0.25f * T) { sumD += v; sumN += k; }
        }
        if (sumN > 0) T = sumD / sumN;
    }
    float baudRaw = RMT_TICKS_PER_US * 1e6f / T;
    uint32_t best = 0;
    float bestErr = 1;
    for (uint32_t b : STD_BAUDS) {
        float e = fabsf(baudRaw - b) / b;
        if (e < bestErr) { bestErr = e; best = b; }
    }
    bool inverted = startHigh > startLow;   // a normal UART start bit is low
    cfg.baud = bestErr < 0.04f ? best : (uint32_t)lroundf(baudRaw);
    cfg.inverted = inverted;
    out("S %u edges, %u bursts in %u ms; bit %.2f us = %.0f baud -> %u%s; start bits low %u / high %u -> %s",
        (unsigned)d.size(), (unsigned)bursts, (unsigned)ms, T / RMT_TICKS_PER_US, baudRaw,
        (unsigned)cfg.baud, bestErr < 0.04f ? "" : " (not a standard rate)", (unsigned)startLow,
        (unsigned)startHigh, inverted ? "INVERTED" : "normal (idle high)");
    // first bursts: arrival time and length in bit times, to show the request/reply rhythm
    String line = "S bursts (ms:bits) ";
    for (auto& b : blist) line += String(b.tMs) + ":" + String((uint32_t)lroundf(b.ticks / T)) + " ";
    out("%s", line.c_str());
    // pulse-width histogram in bit times
    uint32_t hist[12] = {0};
    for (uint32_t v : d) { int k = (int)lroundf(v / T); if (k >= 0 && k < 11) hist[k]++; else hist[11]++; }
    out("S widths (bits:count) 1:%u 2:%u 3:%u 4:%u 5:%u 6:%u 7:%u 8:%u 9:%u 10:%u >10:%u",
        (unsigned)hist[1], (unsigned)hist[2], (unsigned)hist[3], (unsigned)hist[4], (unsigned)hist[5],
        (unsigned)hist[6], (unsigned)hist[7], (unsigned)hist[8], (unsigned)hist[9], (unsigned)hist[10],
        (unsigned)hist[11]);
    return true;
}

// Raw edge dump for ms (capture keeps running).
static void edges(uint32_t ms) {
    if (replayOn) { out("I not during replay; type replay off first"); return; }
    if (!rmtStart()) { out("R RMT start failed"); return; }
    RingbufHandle_t rb;
    rmt_get_ringbuf_handle(TAP_RMT, &rb);
    uint32_t t0 = millis(), count = 0;
    while (millis() - t0 < ms) {
        size_t sz = 0;
        rmt_item32_t* it = (rmt_item32_t*)xRingbufferReceive(rb, &sz, pdMS_TO_TICKS(50));
        if (!it) continue;
        size_t n = sz / sizeof(rmt_item32_t);
        char t[24];
        ts(t, sizeof(t), esp_timer_get_time());
        String line = "R ";
        line += t;
        line += " ";
        for (size_t i = 0; i < n; ++i) {
            if (it[i].duration0) { line += String(it[i].level0) + ":" + String(it[i].duration0 / 10.0f, 1) + " "; }
            if (it[i].duration1) { line += String(it[i].level1) + ":" + String(it[i].duration1 / 10.0f, 1) + " "; }
            if (line.length() > 1500) { out("%s", line.c_str()); line = "R+ "; }
        }
        out("%s", line.c_str());
        vRingbufferReturnItem(rb, it);
        count++;
        drainOutput();
    }
    rmtStop();
    out("I edges: %u bursts in %u ms (bursts longer than ~190 edges are cut short)", (unsigned)count, (unsigned)ms);
}

// ------------------------------------------------------------------ ECU (read-only RAC)
static bool ecuOn = false;
static uint32_t ecuLastPoll = 0;
static String ecuLine;
static const uint32_t ECU_POLL_MS = 500;

static void ecuSet(bool on) {
    if (on == ecuOn) return;
    ecuOn = on;
    if (on) {
        Serial2.begin(9600, SERIAL_8N1, PIN_ECU_RX, PIN_ECU_TX);
        out("I ECU polling on: RAC every %u ms (read-only)", (unsigned)ECU_POLL_MS);
    } else {
        Serial2.end();
        pinMode(PIN_ECU_TX, INPUT);
        out("I ECU polling off");
    }
    digitalWrite(PIN_LED_TRANSFER, on);
}

static void ecuLoop() {
    if (!ecuOn) return;
    while (Serial2.available()) {
        char c = (char)Serial2.read();
        if (c == '\r' || c == '\n') {
            if (ecuLine.length()) {
                char t[24];
                ts(t, sizeof(t), esp_timer_get_time());
                out("E %s %s", t, ecuLine.c_str());
                ecuLine = "";
            }
        } else if (ecuLine.length() < 200) {
            ecuLine += c;
        }
    }
    if (millis() - ecuLastPoll >= ECU_POLL_MS) {
        ecuLastPoll = millis();
        Serial2.print("1,RAC,1\r");   // the only command this program ever sends
    }
}

// ------------------------------------------------------------------ files
static void openNewFile() {
    if (capFile) capFile.close();
    int maxN = 0;
    File root = LittleFS.open("/");
    for (File f = root.openNextFile(); f; f = root.openNextFile()) {
        int n = 0;
        if (sscanf(f.name(), "cap_%d.txt", &n) == 1 && n > maxN) maxN = n;
    }
    char name[24];
    snprintf(name, sizeof(name), "/cap_%04d.txt", maxN + 1);
    capName = name;
    capFile = LittleFS.open(name, "w");
    out("I logging to %s (%u KB free)", name,
        (unsigned)((LittleFS.totalBytes() - LittleFS.usedBytes()) / 1024));
}

static void listFiles() {
    File root = LittleFS.open("/");
    for (File f = root.openNextFile(); f; f = root.openNextFile())
        out("I   %s  %u bytes", f.name(), (unsigned)f.size());
    out("I %u KB used of %u KB", (unsigned)(LittleFS.usedBytes() / 1024), (unsigned)(LittleFS.totalBytes() / 1024));
}

static void dumpFile(int n) {
    char name[24];
    snprintf(name, sizeof(name), "/cap_%04d.txt", n);
    if (capFile && capName == name) capFile.flush();
    File f = LittleFS.open(name, "r");
    if (!f) { out("I no file %s", name); return; }
    drainOutput();
    Serial.printf("I ---- begin %s ----\r\n", name);
    uint8_t buf[512];
    while (f.available()) {
        size_t r = f.read(buf, sizeof(buf));
        Serial.write(buf, r);
    }
    Serial.printf("I ---- end %s ----\r\n", name);
}

// ------------------------------------------------------------------ console
static void help() {
    out("I commands:");
    out("I   status              counts, settings, file");
    out("I   scan [ms]           measure the line again (default 3000) and restart capture");
    out("I   cap <baud> [8N1|8E1|8N2|8E2|8O1] [norm|inv]   capture with fixed settings");
    out("I   gap <chars>         pause that ends a message (1-100, default 2)");
    out("I   stop                stop capturing");
    out("I   edges [ms]          raw edge timings for ms (default 1000), capture keeps running");
    out("I   m <text>            add a marker (the BOOT button adds a numbered one)");
    out("I   ecu on|off          read-only RAC polling of the ECU on GPIO18/17");
    out("I   replay on|off       TEST: answer the VBar with recorded adapter replies (adapter UNPLUGGED)");
    out("I   flip <byte> <hex> [b|c|both]   TEST: XOR hex into reply byte 2-19 while replaying; flip off");
    out("I   new                 start a new capture file");
    out("I   files | dump <n> | del all");
}

static uint32_t markerNo = 0;

static void marker(const char* text) {
    char t[24];
    ts(t, sizeof(t), esp_timer_get_time());
    out("M %s %u %s", t, (unsigned)++markerNo, text);
}

static void command(String c) {
    c.trim();
    if (!c.length()) return;
    out("> %s", c.c_str());
    String a = c, rest;
    int sp = c.indexOf(' ');
    if (sp > 0) { a = c.substring(0, sp); rest = c.substring(sp + 1); rest.trim(); }
    a.toLowerCase();
    if (a == "help" || a == "?") help();
    else if (a == "status") {
        char t[24];
        ts(t, sizeof(t), lastFrameUs);
        out("I %s: %u baud %s %s gap %d | messages %u, bytes %u, last at %s | framing %u parity %u break %u overflow %u | output drops %u | ECU %s | file %s",
            capRunning ? "capturing" : "stopped", (unsigned)cfg.baud, fmtName(cfg),
            cfg.inverted ? "inv" : "norm", cfg.gapChars, (unsigned)nFrames, (unsigned)nBytes, t,
            (unsigned)nFerr, (unsigned)nPerr, (unsigned)nBrk, (unsigned)nOvf, (unsigned)outDrops,
            ecuOn ? "on" : "off", capName.c_str());
        if (replayOn) out("I replay on: %u requests seen, %u answered, next cycle %u of %u",
                          (unsigned)replayA, (unsigned)replaySent, (unsigned)replayIdx, (unsigned)REPLAY_N);
    } else if (a == "scan") {
        uint32_t ms = rest.length() ? rest.toInt() : 3000;
        stopCapture();
        if (scan(ms)) startCapture();
    } else if (a == "cap") {
        int b = rest.toInt();
        if (b < 300) { out("I usage: cap <baud> [8N1|8E1|8N2|8E2|8O1] [norm|inv]"); return; }
        cfg.baud = b;
        String r = rest;
        r.toUpperCase();
        cfg.parity = r.indexOf("8E") >= 0 ? UART_PARITY_EVEN : r.indexOf("8O") >= 0 ? UART_PARITY_ODD : UART_PARITY_DISABLE;
        cfg.stop = (r.indexOf("N2") >= 0 || r.indexOf("E2") >= 0 || r.indexOf("O2") >= 0) ? UART_STOP_BITS_2 : UART_STOP_BITS_1;
        if (r.indexOf("INV") >= 0) cfg.inverted = true;
        if (r.indexOf("NORM") >= 0) cfg.inverted = false;
        startCapture();
    } else if (a == "gap") {
        int g = rest.toInt();
        if (g >= 1 && g <= 100) { cfg.gapChars = g; if (capRunning) startCapture(); }
        else out("I gap must be 1-100");
    } else if (a == "stop") stopCapture();
    else if (a == "edges") edges(rest.length() ? rest.toInt() : 1000);
    else if (a == "m") marker(rest.c_str());
    else if (a == "ecu") ecuSet(rest.equalsIgnoreCase("on"));
    else if (a == "flip") {
        String r = rest; r.toLowerCase(); r.trim();
        if (r == "off" || r == "") { flipByte = -1; out("I flip off: replies sent exactly as recorded"); }
        else {
            int sp1 = r.indexOf(' ');
            int bi = r.substring(0, sp1 < 0 ? r.length() : sp1).toInt();
            String r2 = sp1 < 0 ? "" : r.substring(sp1 + 1); r2.trim();
            int sp2 = r2.indexOf(' ');
            String mh = sp2 < 0 ? r2 : r2.substring(0, sp2);
            String wh = sp2 < 0 ? "both" : r2.substring(sp2 + 1); wh.trim();
            long m = strtol(mh.c_str(), nullptr, 16);
            if (bi < 2 || bi > 19 || m <= 0 || m > 255) out("I usage: flip <byte 2-19> <hex 01-FF> [b|c|both], or flip off");
            else {
                flipWhich = wh == "b" ? 1 : wh == "c" ? 2 : 3;
                flipMask = (uint8_t)m;
                flipByte = bi;
                out("I flip: byte %d XOR %02X in %s from the next reply%s", bi, (unsigned)m,
                    flipWhich == 1 ? "B" : flipWhich == 2 ? "C" : "B and C", replayOn ? "" : " (replay is off)");
            }
        }
    }
    else if (a == "replay") {
        if (rest.equalsIgnoreCase("on")) {
            if (!(capRunning && cfg.baud == 38400 && cfg.parity == UART_PARITY_DISABLE && !cfg.inverted)) {
                cfg.baud = 38400; cfg.parity = UART_PARITY_DISABLE; cfg.stop = UART_STOP_BITS_1; cfg.inverted = false;
                startCapture();
            }
            replayIdx = 0; replaySent = 0; replayA = 0; replayLastA = 0; replayLoops = 0;
            replayPins(true);
            replayOn = true;
            out("I REPLAY ON: answering VBar requests with %u recorded cycles. The JetCat adapter must be UNPLUGGED.", (unsigned)REPLAY_N);
        } else if (replayOn) {
            replayOn = false;
            replayPins(false);
            out("I replay off: %u requests seen, %u answered. Listening only again.", (unsigned)replayA, (unsigned)replaySent);
        }
    }
    else if (a == "new") openNewFile();
    else if (a == "files") listFiles();
    else if (a == "dump") dumpFile(rest.toInt());
    else if (a == "del" && rest == "all") {
        if (capFile) capFile.close();
        File root = LittleFS.open("/");
        std::vector<String> names;
        for (File f = root.openNextFile(); f; f = root.openNextFile()) names.push_back(String("/") + f.name());
        for (auto& n : names) LittleFS.remove(n);
        out("I deleted %u files", (unsigned)names.size());
        openNewFile();
    } else out("I unknown command; type help");
}

// ------------------------------------------------------------------ setup / loop
static String inLine;
static bool bootPrev = true;
static uint32_t bootChanged = 0;
static uint32_t ledOffAt = 0;
static uint32_t seenFrames = 0;
static uint32_t lastScanTry = 0;

void setup() {
    pinMode(PIN_LED_POWER, OUTPUT);
    pinMode(PIN_LED_CONNECTED, OUTPUT);
    pinMode(PIN_LED_TRANSFER, OUTPUT);
    digitalWrite(PIN_LED_POWER, HIGH);
    pinMode(PIN_BOOT, INPUT_PULLUP);
    pinMode(PIN_ECU_TX, INPUT);   // not driven unless "ecu on"
    Serial.begin(921600);
    outRb = xRingbufferCreate(96 * 1024, RINGBUF_TYPE_NOSPLIT);
    delay(200);
    if (!LittleFS.begin(true)) Serial.println("I LittleFS mount failed");
    out("I VBar sniffer (DevKitC) - listen only on GPIO%d. Type help.", PIN_TAP);
    openNewFile();
    xTaskCreatePinnedToCore(captureTask, "cap", 8192, nullptr, 10, nullptr, 0);
    drainOutput();
    if (scan(3000)) startCapture();
    lastScanTry = millis();
}

void loop() {
    drainOutput();
    while (Serial.available()) {
        char c = (char)Serial.read();
        if (c == '\r' || c == '\n') { command(inLine); inLine = ""; }
        else if (inLine.length() < 120) inLine += c;
    }
    // BOOT button: numbered marker
    bool b = digitalRead(PIN_BOOT);
    if (b != bootPrev && millis() - bootChanged > 50) {
        bootChanged = millis();
        bootPrev = b;
        if (!b) marker("button");
    }
    // yellow LED blinks on traffic
    if (nFrames != seenFrames) { seenFrames = nFrames; digitalWrite(PIN_LED_CONNECTED, HIGH); ledOffAt = millis() + 30; }
    if (ledOffAt && millis() > ledOffAt) { digitalWrite(PIN_LED_CONNECTED, LOW); ledOffAt = 0; }
    // no signal yet: keep trying every 5 s
    if (!capRunning && cfg.baud == 0 && millis() - lastScanTry > 5000) {
        lastScanTry = millis();
        if (scan(2000)) startCapture();
    }
    ecuLoop();
    delay(1);
}
