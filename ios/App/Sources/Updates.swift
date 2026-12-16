// JetTrace RC iPhone app :: Updates.swift
//
// Swift twin of the Android app's Updates.kt. Both apps and the logger firmware are published
// as GitHub releases (github.com/USAheliman/jetcat-ecu-logger/releases):
//   - Firmware: the phone downloads firmware-<board>.bin with its own internet and sends it
//     to the logger over Bluetooth (/api/bleota/begin, raw 0xA5 chunks, /status, /end,
//     /reboot) - Malcolm Messiter's RXV2 flow.
//   - App: an iPhone app installed with Sideloadly can't update itself. "Check for app update"
//     says when a newer version is published and how to install it.
// GPL-3.0-or-later.

import Foundation
import UIKit

final class Updates {
    static let releasesApi = "https://api.github.com/repos/USAheliman/jetcat-ecu-logger/releases"
    static let iphoneLink = "https://github.com/USAheliman/jetcat-ecu-logger/releases/download/ios-latest/JetTraceRC.ipa"

    struct Release { let tag: String; let version: String; let notes: String; let date: String; let assets: [String: String] }

    private unowned let model: AppModel
    private(set) var busy = false        // a firmware install owns the Bluetooth link

    init(model: AppModel) { self.model = model }

    // MARK: GitHub

    private func httpGet(_ url: String, maxBytes: Int = 8 * 1024 * 1024, progress: ((Int, Int) -> Void)? = nil) throws -> Data {
        guard let u = URL(string: url) else { throw err("bad address") }
        var req = URLRequest(url: u, timeoutInterval: 30)
        req.setValue("JetTraceRC-iphone", forHTTPHeaderField: "User-Agent")
        if url.contains("api.github.com") { req.setValue("application/vnd.github+json", forHTTPHeaderField: "Accept") }
        let sem = DispatchSemaphore(value: 0)
        var out: Data?, failure: Error?, code = 0
        URLSession.shared.dataTask(with: req) { d, r, e in
            out = d; failure = e; code = (r as? HTTPURLResponse)?.statusCode ?? 0
            sem.signal()
        }.resume()            // URLSession follows GitHub's redirect to its download host
        if sem.wait(timeout: .now() + 120) == .timedOut { throw err("no answer from \(u.host ?? "the internet")") }
        if let failure { throw failure }
        guard code == 200, let d = out else { throw err("HTTP \(code) from \(u.host ?? "")") }
        if d.count > maxBytes { throw err("download too large") }
        progress?(d.count, d.count)
        return d
    }

    private func err(_ m: String) -> NSError { NSError(domain: "Updates", code: 1, userInfo: [NSLocalizedDescriptionKey: m]) }

    /// Published releases, newest first (drafts and the dev pre-releases left out).
    /// The latest test build (firmware.yml): a pre-release named dev-<commit>.
    static let testTag = "firmware-test"

    /// Published releases, newest first. test = also the firmware-test pre-release
    /// (Settings > Updates > Show test builds).
    private func releases(test: Bool = false) throws -> [Release] {
        guard let arr = JSON.array(try httpGet(Self.releasesApi + "?per_page=20")) else { throw err("unreadable release list") }
        var out: [Release] = []
        for case let r as JSONDict in arr {
            let isTest = (r["tag_name"] as? String) == Self.testTag
            if r["draft"] as? Bool == true || (r["prerelease"] as? Bool == true && !(test && isTest)) { continue }
            var assets: [String: String] = [:]
            for case let a as JSONDict in r["assets"] as? [Any] ?? [] {
                if let n = a["name"] as? String, let u = a["browser_download_url"] as? String { assets[n] = u }
            }
            let tag = r["tag_name"] as? String ?? ""
            out.append(Release(tag: tag, version: isTest ? (r["name"] as? String ?? "test build") : tag.hasPrefix("v") ? String(tag.dropFirst()) : tag,
                               notes: r["body"] as? String ?? "", date: String((r["published_at"] as? String ?? "").prefix(10)),
                               assets: assets))
        }
        return out
    }

    // MARK: app

    /// "1.2.10" > "1.2.9": compares the numbers, not the text.
    static func newer(_ a: String, than b: String) -> Bool {
        let x = a.split(separator: ".").map { Int($0.prefix { $0.isNumber }) ?? 0 }
        let y = b.split(separator: ".").map { Int($0.prefix { $0.isNumber }) ?? 0 }
        for i in 0..<max(x.count, y.count) {
            let p = i < x.count ? x[i] : 0, q = i < y.count ? y[i] : 0
            if p != q { return p > q }
        }
        return false
    }

    func checkApp(manual: Bool) {
        if AppModel.isAppStore {      // App Store / TestFlight: Apple delivers updates
            if manual { model.toast("Updates come through the App Store.") }
            return
        }
        DispatchQueue.global(qos: .utility).async { [self] in
            do {
                let mine = model.appVersion
                guard let latest = try releases().first else {
                    if manual { model.toast("No releases published yet.") }
                    return
                }
                if !Self.newer(latest.version, than: mine) {
                    if manual { model.toast("This app (\(mine)) is up to date. Latest release: \(latest.version).") }
                    return
                }
                DispatchQueue.main.async {
                    let a = UIAlertController(title: "App update \(latest.version)",
                        message: (latest.notes.isEmpty ? "A newer version of the app is available." : latest.notes) +
                            "\n\nInstalled: \(mine).\n\nTo update, download the new iPhone app file on your computer and install it with Sideloadly, as before. Your flights stay on the phone.",
                        preferredStyle: .alert)
                    a.addAction(UIAlertAction(title: "Copy download link", style: .default) { _ in
                        UIPasteboard.general.string = Self.iphoneLink
                        self.model.toast("Link copied")
                    })
                    a.addAction(UIAlertAction(title: "OK", style: .cancel))
                    self.model.present(a)
                }
            } catch {
                if manual { model.toast("Could not check for updates: \(error.localizedDescription)") }
            }
        }
    }

    // MARK: firmware

    /// Release list for the Settings page: window.__fwReleases({releases:[...]}) or {error}.
    func firmwareList(test: Bool = false) {
        DispatchQueue.global(qos: .utility).async { [self] in
            var out: JSONDict = [:]
            do {
                var arr: [Any] = []
                for r in try releases(test: test) {
                    let boards = r.assets.keys.filter { $0.hasPrefix("firmware-") && $0.hasSuffix(".bin") }
                        .map { String($0.dropFirst("firmware-".count).dropLast(4)) }.sorted()
                    if boards.isEmpty { continue }
                    arr.append(["tag": r.tag, "version": r.version, "date": r.date, "notes": r.notes, "boards": boards,
                                "test": r.tag == Self.testTag])
                }
                out["releases"] = arr
            } catch {
                out["error"] = error.localizedDescription
            }
            model.js("window.__fwReleases&&window.__fwReleases(\(JSON.text(out)))")
        }
    }

    private func progress(_ phase: String, _ msg: String, _ done: Int = 0, _ total: Int = 0) {
        model.js("window.__fwProgress&&window.__fwProgress(\(JSON.text(["phase": phase, "msg": msg, "done": done, "total": total])))")
    }

    @discardableResult private func bleOk(_ method: String, _ path: String) throws -> JSONDict {
        guard let r = model.bleSync(method, path) else { throw err("no reply from the logger over Bluetooth") }
        let j = JSON.dict(r.1) ?? [:]
        if r.0 != 200 { throw err((j["error"] as? String).flatMap { $0.isEmpty ? nil : $0 } ?? "logger said HTTP \(r.0)") }
        return j
    }

    /// Download release `tag`'s firmware for `board` and send it to the logger over Bluetooth.
    func installFirmware(tag: String, board: String) {
        if busy { return }
        busy = true
        DispatchQueue.main.async { UIApplication.shared.isIdleTimerDisabled = true }
        DispatchQueue.global(qos: .userInitiated).async { [self] in
            defer {
                busy = false
                DispatchQueue.main.async { UIApplication.shared.isIdleTimerDisabled = false }
            }
            do {
                progress("download", "Downloading firmware with the phone's internet…")
                guard let rel = try releases(test: tag == Self.testTag).first(where: { $0.tag == tag }) else { throw err("release \(tag) not found") }
                guard let url = rel.assets["firmware-\(board).bin"] else { throw err("release \(rel.version) has no firmware for \(board)") }
                let fw = [UInt8](try httpGet(url))
                if fw.count < 100_000 || fw[0] != 0xE9 { throw err("downloaded file is not an ESP32 firmware image") }

                progress("send", "Sending firmware \(rel.version) over Bluetooth…", 0, fw.count)
                try bleOk("POST", "/api/bleota/begin?type=fw&size=\(fw.count)")
                var chunk = 64
                DispatchQueue.main.sync { chunk = model.ble.otaChunkSize() }
                var off = 0, stalls = 0
                while off < fw.count {
                    // A batch of raw chunks [0xA5][offset LE][data], then ask how far it got:
                    // anything lost is simply sent again from there.
                    var batch: [Data] = []
                    var o = off
                    while o < fw.count && batch.count < 32 {
                        let n = min(chunk, fw.count - o)
                        var b = Data([0xA5, UInt8(o & 0xFF), UInt8((o >> 8) & 0xFF), UInt8((o >> 16) & 0xFF), UInt8((o >> 24) & 0xFF)])
                        b.append(contentsOf: fw[o..<(o + n)])
                        batch.append(b)
                        o += n
                    }
                    let sem = DispatchSemaphore(value: 0)
                    var sendErr: Error?
                    model.ble.otaSend(batch) { r in
                        if case .failure(let e) = r { sendErr = e }
                        sem.signal()
                    }
                    if sem.wait(timeout: .now() + 60) == .timedOut { throw err("Bluetooth stopped accepting data") }
                    if let e = sendErr { throw err("Bluetooth: \(e.localizedDescription)") }
                    let st = try bleOk("GET", "/api/bleota/status")
                    if let e = st["error"] as? String, !e.isEmpty { throw err("logger: \(e)") }
                    let got = (st["got"] as? NSNumber)?.intValue ?? -1
                    if got < 0 { throw err("logger lost the transfer") }
                    stalls = got <= off ? stalls + 1 : 0
                    if stalls >= 5 { throw err("the transfer stopped moving") }
                    off = got
                    progress("send", "Sending firmware \(rel.version) over Bluetooth…", off, fw.count)
                }
                progress("finish", "Checking the new firmware…")
                try bleOk("POST", "/api/bleota/end")
                _ = model.bleSync("POST", "/api/bleota/reboot")     // the reply may die with the restart
                progress("done", "Installed \(rel.version). The logger is restarting - tap it in the list to reconnect.")
                Thread.sleep(forTimeInterval: 4)
                DispatchQueue.main.async { self.model.goHome() }
            } catch {
                progress("error", "Firmware update failed: \(error.localizedDescription). The logger keeps its current firmware.")
            }
        }
    }
}
