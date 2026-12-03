#pragma once
// gzip (RFC 1952) compression of stored flight files, using the deflate compressor and
// decompressor built into the ESP32-S3's ROM (miniz). The files stay standard .gz files,
// so the phone app and a PC can open them with any unzip tool.
//
// Every compression is checked by decompressing it again and comparing with the original
// before it is used (gz::compressChecked), so a fault in the compressor can never cost a log:
// the caller keeps the uncompressed file instead.
#include <stddef.h>
#include <stdint.h>
#include <string>

namespace gz {
// Whole buffer -> gzip bytes. false if out of memory or the compressor failed.
bool compress(const uint8_t* in, size_t len, std::string& out);
// gzip bytes -> original bytes. Checks the stored length and CRC-32. false if damaged.
bool decompress(const uint8_t* in, size_t len, std::string& out);
// compress() then decompress() and compare. false = do not use the result.
bool compressChecked(const uint8_t* in, size_t len, std::string& out);
// CRC-32 as used by gzip and zip (same as zlib's crc32()).
uint32_t crc32(uint32_t crc, const uint8_t* p, size_t len);
// Looks like a gzip file (magic bytes)?
inline bool isGzip(const uint8_t* p, size_t len) { return len >= 18 && p[0] == 0x1f && p[1] == 0x8b && p[2] == 8; }
}  // namespace gz
