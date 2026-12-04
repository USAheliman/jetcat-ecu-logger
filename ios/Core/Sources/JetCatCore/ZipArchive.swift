// JetCat ECU Logger iPhone app :: ZipArchive.swift
//
// Minimal .zip writing and reading for the backup files: deflated (or stored) entries,
// UTF-8 names, no zip64. Reading goes by the central directory, so zips written with data
// descriptors (Android's ZipOutputStream, which writes the Android app's backups) read too.
// GPL-3.0-or-later.

import Foundation

struct ZipWriter {
    private(set) var data = Data()
    private var central = Data()
    private var count = 0

    mutating func add(name: String, bytes: Data, date: Date = Date()) {
        let nameData = Data(name.utf8)
        let crc = Deflate.crc32(bytes)
        let z = Deflate.compress(bytes)
        let method: UInt16 = z == nil ? 0 : 8
        let stored = z ?? bytes
        let (time, day) = Self.dos(date)
        let offset = UInt32(data.count)

        data.appendLE32(0x04034b50)
        data.appendLE16(20); data.appendLE16(0x0800); data.appendLE16(method)
        data.appendLE16(time); data.appendLE16(day)
        data.appendLE32(crc); data.appendLE32(UInt32(stored.count)); data.appendLE32(UInt32(bytes.count))
        data.appendLE16(UInt16(nameData.count)); data.appendLE16(0)
        data.append(nameData); data.append(stored)

        central.appendLE32(0x02014b50)
        central.appendLE16(20); central.appendLE16(20); central.appendLE16(0x0800); central.appendLE16(method)
        central.appendLE16(time); central.appendLE16(day)
        central.appendLE32(crc); central.appendLE32(UInt32(stored.count)); central.appendLE32(UInt32(bytes.count))
        central.appendLE16(UInt16(nameData.count)); central.appendLE16(0); central.appendLE16(0)
        central.appendLE16(0); central.appendLE16(0); central.appendLE32(0)
        central.appendLE32(offset)
        central.append(nameData)
        count += 1
    }

    mutating func finish() -> Data {
        let cdOffset = UInt32(data.count)
        data.append(central)
        data.appendLE32(0x06054b50)
        data.appendLE16(0); data.appendLE16(0)
        data.appendLE16(UInt16(count)); data.appendLE16(UInt16(count))
        data.appendLE32(UInt32(central.count)); data.appendLE32(cdOffset)
        data.appendLE16(0)
        return data
    }

    private static func dos(_ d: Date) -> (UInt16, UInt16) {
        let c = Calendar(identifier: .gregorian).dateComponents(in: TimeZone.current, from: d)
        let hour: Int = c.hour ?? 0, minute: Int = c.minute ?? 0, second: Int = c.second ?? 0
        let year: Int = max(0, (c.year ?? 1980) - 1980), month: Int = c.month ?? 1, dayOfMonth: Int = c.day ?? 1
        var t: Int = hour << 11
        t |= minute << 5
        t |= second / 2
        var dd: Int = year << 9
        dd |= month << 5
        dd |= dayOfMonth
        return (UInt16(truncatingIfNeeded: t), UInt16(truncatingIfNeeded: dd))
    }
}

struct ZipReader {
    struct Entry { let name: String; let method: Int; let crc: UInt32; let csize: Int; let usize: Int; let dataStart: Int }
    private let b: [UInt8]
    private(set) var entries: [String: Entry] = [:]
    private(set) var names: [String] = []

    /// nil if the bytes are not a readable zip.
    init?(_ data: Data) {
        b = [UInt8](data)
        let n = b.count
        guard n >= 22 else { return nil }
        var eocd = -1
        var i = n - 22
        let lowest = max(0, n - 22 - 65535)
        while i >= lowest {
            if b[i] == 0x50 && b[i + 1] == 0x4b && b[i + 2] == 5 && b[i + 3] == 6 { eocd = i; break }
            i -= 1
        }
        guard eocd >= 0 else { return nil }
        let total = Int(u16(eocd + 10)), cdOffset = Int(u32(eocd + 16))
        var p = cdOffset
        for _ in 0..<total {
            guard p + 46 <= n, u32(p) == 0x02014b50 else { return nil }
            let method = Int(u16(p + 10)), crc = u32(p + 16)
            let csize = Int(u32(p + 20)), usize = Int(u32(p + 24))
            let nl = Int(u16(p + 28)), xl = Int(u16(p + 30)), cl = Int(u16(p + 32))
            let local = Int(u32(p + 42))
            guard p + 46 + nl <= n, local + 30 <= n, u32(local) == 0x04034b50 else { return nil }
            let name = String(decoding: b[(p + 46)..<(p + 46 + nl)], as: UTF8.self)
            let start = local + 30 + Int(u16(local + 26)) + Int(u16(local + 28))
            guard start + csize <= n else { return nil }
            entries[name] = Entry(name: name, method: method, crc: crc, csize: csize, usize: usize, dataStart: start)
            names.append(name)
            p += 46 + nl + xl + cl
        }
    }

    /// An entry's bytes, checked against its CRC; nil if missing or damaged.
    func read(_ name: String) -> Data? {
        guard let e = entries[name] else { return nil }
        let raw = Data(b[e.dataStart..<(e.dataStart + e.csize)])
        let out: Data?
        switch e.method {
        case 0: out = raw
        case 8: out = Deflate.decompress(raw, size: e.usize)
        default: out = nil
        }
        guard let d = out, d.count == e.usize, Deflate.crc32(d) == e.crc else { return nil }
        return d
    }

    private func u16(_ i: Int) -> UInt16 {
        let lo = UInt16(b[i]), hi = UInt16(b[i + 1])
        return lo | (hi << 8)
    }
    private func u32(_ i: Int) -> UInt32 {
        let lo = UInt32(u16(i)), hi = UInt32(u16(i + 2))
        return lo | (hi << 16)
    }
}
