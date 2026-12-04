// JetCat ECU Logger iPhone app :: Deflate.swift
//
// Raw deflate (RFC 1951) through Apple's Compression framework, plus the gzip (RFC 1952)
// wrapper the logger uses for stored logs and the CRC-32 that gzip and zip share.
// GPL-3.0-or-later.

import Foundation
import Compression

enum Deflate {
    private static let table: [UInt32] = (0..<256).map { i -> UInt32 in
        var c = UInt32(i)
        for _ in 0..<8 { c = (c & 1) != 0 ? (0xEDB88320 ^ (c >> 1)) : (c >> 1) }
        return c
    }

    /// CRC-32 as used by gzip and zip (same as zlib's crc32()).
    static func crc32(_ data: Data, _ start: UInt32 = 0) -> UInt32 {
        var c = ~start
        data.withUnsafeBytes { (p: UnsafeRawBufferPointer) in
            for b in p { c = table[Int((c ^ UInt32(b)) & 0xFF)] ^ (c >> 8) }
        }
        return ~c
    }

    /// Raw deflate, or nil if it didn't help (caller stores the bytes as they are).
    static func compress(_ data: Data) -> Data? {
        if data.isEmpty { return nil }
        let cap = data.count + data.count / 8 + 1024
        var out = Data(count: cap)
        let n = out.withUnsafeMutableBytes { (dst: UnsafeMutableRawBufferPointer) -> Int in
            data.withUnsafeBytes { (src: UnsafeRawBufferPointer) -> Int in
                compression_encode_buffer(dst.bindMemory(to: UInt8.self).baseAddress!, cap,
                                          src.bindMemory(to: UInt8.self).baseAddress!, data.count,
                                          nil, COMPRESSION_ZLIB)
            }
        }
        if n == 0 || n >= data.count { return nil }
        out.count = n
        return out
    }

    /// Raw inflate to exactly `size` bytes; nil if the data is damaged or the size is wrong.
    static func decompress(_ data: Data, size: Int) -> Data? {
        if size == 0 { return Data() }
        if data.isEmpty || size < 0 || size > 512 * 1024 * 1024 { return nil }
        // One spare byte: a stream that is longer than it claims is caught too.
        var out = Data(count: size + 1)
        let n = out.withUnsafeMutableBytes { (dst: UnsafeMutableRawBufferPointer) -> Int in
            data.withUnsafeBytes { (src: UnsafeRawBufferPointer) -> Int in
                compression_decode_buffer(dst.bindMemory(to: UInt8.self).baseAddress!, size + 1,
                                          src.bindMemory(to: UInt8.self).baseAddress!, data.count,
                                          nil, COMPRESSION_ZLIB)
            }
        }
        if n != size { return nil }
        out.count = size
        return out
    }

    private static func le32(_ d: Data, _ i: Int) -> UInt32 {
        var v: UInt32 = 0
        for k in 0..<4 { v |= UInt32(d[i + k]) << UInt32(8 * k) }
        return v
    }

    static func isGzip(_ d: Data) -> Bool {
        d.count >= 18 && d[d.startIndex] == 0x1f && d[d.startIndex + 1] == 0x8b && d[d.startIndex + 2] == 8
    }

    /// gzip -> original bytes, checking the stored length and CRC-32. nil if damaged.
    static func gunzip(_ input: Data) -> Data? {
        let d = Data(input)       // index from 0
        guard isGzip(d) else { return nil }
        let flg = d[3]
        var p = 10
        if flg & 4 != 0 {
            guard p + 2 <= d.count else { return nil }
            let xlen: Int = Int(d[p]) | (Int(d[p + 1]) << 8)
            p += 2 + xlen
        }
        if flg & 8 != 0 { while p < d.count && d[p] != 0 { p += 1 }; p += 1 }
        if flg & 16 != 0 { while p < d.count && d[p] != 0 { p += 1 }; p += 1 }
        if flg & 2 != 0 { p += 2 }
        guard p + 8 <= d.count else { return nil }
        let t = d.count - 8
        let crc = le32(d, t)
        let size = Int(le32(d, t + 4))
        guard let out = decompress(d.subdata(in: p..<t), size: size), crc32(out) == crc else { return nil }
        return out
    }

    /// Bytes -> gzip (stored deflate block if compression doesn't help is not needed here:
    /// only used by the tests and for logs, which always compress).
    static func gzip(_ data: Data) -> Data? {
        guard let z = compress(data) else { return nil }
        var out = Data([0x1f, 0x8b, 8, 0, 0, 0, 0, 0, 0, 3])
        out.append(z)
        out.appendLE32(crc32(data))
        out.appendLE32(UInt32(truncatingIfNeeded: data.count))
        return out
    }
}

extension Data {
    mutating func appendLE16(_ v: UInt16) { append(UInt8(v & 0xFF)); append(UInt8(v >> 8)) }
    mutating func appendLE32(_ v: UInt32) {
        append(UInt8(v & 0xFF)); append(UInt8((v >> 8) & 0xFF)); append(UInt8((v >> 16) & 0xFF)); append(UInt8(v >> 24))
    }
}
