#include "gz.h"
#include <stdlib.h>
#include <string.h>

#if defined(ESP_PLATFORM)
#include "esp32s3/rom/miniz.h"     // deflate in the chip's ROM: no code space used
#include "esp_heap_caps.h"
static void* bigAlloc(size_t n) {   // the compressor state is ~150 KB: put it in PSRAM
    void* p = heap_caps_malloc(n, MALLOC_CAP_SPIRAM | MALLOC_CAP_8BIT);
    return p ? p : malloc(n);
}
#else
#include "miniz.h"                  // host unit test: the same API from the miniz sources
static void* bigAlloc(size_t n) { return malloc(n); }
#endif

namespace gz {

uint32_t crc32(uint32_t crc, const uint8_t* p, size_t len) {
    crc = ~crc;
    while (len--) {
        crc ^= *p++;
        for (int k = 0; k < 8; ++k) crc = (crc >> 1) ^ (0xEDB88320u & (0u - (crc & 1u)));
    }
    return ~crc;
}

static void put32(std::string& s, uint32_t v) {
    for (int i = 0; i < 4; ++i) s.push_back((char)((v >> (8 * i)) & 0xFF));
}
static uint32_t get32(const uint8_t* p) {
    return (uint32_t)p[0] | ((uint32_t)p[1] << 8) | ((uint32_t)p[2] << 16) | ((uint32_t)p[3] << 24);
}

bool compress(const uint8_t* in, size_t len, std::string& out) {
    out.clear();
    tdefl_compressor* d = (tdefl_compressor*)bigAlloc(sizeof(tdefl_compressor));
    if (!d) return false;
    // 128 probes = miniz's default level (about zlib level 6).
    if (tdefl_init(d, nullptr, nullptr, TDEFL_DEFAULT_MAX_PROBES) != TDEFL_STATUS_OKAY) { free(d); return false; }
    static const uint8_t hdr[10] = {0x1f, 0x8b, 8, 0, 0, 0, 0, 0, 0, 3};   // gzip, deflate, no name, OS=Unix
    out.assign((const char*)hdr, sizeof(hdr));
    const size_t CH = 4096;
    uint8_t* buf = (uint8_t*)malloc(CH);
    if (!buf) { free(d); return false; }
    size_t pos = 0;
    tdefl_status st = TDEFL_STATUS_OKAY;
    for (int guard = 0; guard < 100000; ++guard) {
        size_t inSize = len - pos, outSize = CH;
        st = tdefl_compress(d, in + pos, &inSize, buf, &outSize, TDEFL_FINISH);
        pos += inSize;
        out.append((const char*)buf, outSize);
        if (st != TDEFL_STATUS_OKAY) break;     // DONE, or an error
    }
    free(buf);
    free(d);
    if (st != TDEFL_STATUS_DONE || pos != len) { out.clear(); return false; }
    put32(out, crc32(0, in, len));
    put32(out, (uint32_t)len);
    return true;
}

bool decompress(const uint8_t* in, size_t len, std::string& out) {
    out.clear();
    if (!isGzip(in, len)) return false;
    uint8_t flg = in[3];
    size_t p = 10;
    if (flg & 4) { if (p + 2 > len) return false; p += 2 + (in[p] | (in[p + 1] << 8)); }   // FEXTRA
    if (flg & 8) { while (p < len && in[p]) ++p; ++p; }                                       // FNAME
    if (flg & 16) { while (p < len && in[p]) ++p; ++p; }                                      // FCOMMENT
    if (flg & 2) p += 2;                                                                      // FHCRC
    if (p + 8 > len) return false;
    uint32_t wantCrc = get32(in + len - 8), wantLen = get32(in + len - 4);
    if (wantLen > 4u * 1024 * 1024) return false;     // nothing we store is that big
    tinfl_decompressor* r = (tinfl_decompressor*)bigAlloc(sizeof(tinfl_decompressor));
    if (!r) return false;
    tinfl_init(r);
    out.resize(wantLen ? wantLen : 1);
    size_t inSize = len - 8 - p, outSize = wantLen;
    tinfl_status st = tinfl_decompress(r, in + p, &inSize, (mz_uint8*)&out[0], (mz_uint8*)&out[0], &outSize,
                                       TINFL_FLAG_USING_NON_WRAPPING_OUTPUT_BUF);
    free(r);
    if (st != TINFL_STATUS_DONE || outSize != wantLen) { out.clear(); return false; }
    out.resize(wantLen);
    if (crc32(0, (const uint8_t*)out.data(), out.size()) != wantCrc) { out.clear(); return false; }
    return true;
}

bool compressChecked(const uint8_t* in, size_t len, std::string& out) {
    if (!compress(in, len, out)) return false;
    std::string back;
    if (!decompress((const uint8_t*)out.data(), out.size(), back) || back.size() != len ||
        memcmp(back.data(), in, len) != 0) {
        out.clear();
        return false;
    }
    return true;
}

}  // namespace gz
