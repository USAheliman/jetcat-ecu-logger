// JetTrace RC iPhone app :: AppModel.swift
//
// Swift twin of the Android app's MainActivity logic. The logger's own web pages
// (data/index.html, bundled in the app) run in a WKWebView; every fetch() they make goes
// through a small JavaScript shim to request(...) below:
//   - logger connected: the request crosses Bluetooth (Malcolm Messiter's HTTP-over-BLE
//     framing, LoggerBle.swift), and flight lists, logs, model names, service details and
//     photos are copied to the phone on the way past;
//   - logger not connected: the request is answered from the copies on the phone, so Fleet,
//     Flights and Trends still work.
// After each connection every flight the phone hasn't got is copied (summary, log and the
// raw ECU dump), the logger is told which flights the phone holds (its rolling store removes
// those first when it runs out of room), and a backup is made (Backups.swift).
// GPL-3.0-or-later.

import Foundation
import SwiftUI
import UIKit
import WebKit
import UniformTypeIdentifiers

final class AppModel: NSObject, ObservableObject {
    static let shared = AppModel()

    let ble = LoggerBle()
    let store: FlightStore
    let backups: Backups
    lazy var updates = Updates(model: self)

    @Published var showingWeb = false
    /// The demo: the bundled web demo (real flights from a BO105 and an Alouette) with no logger.
    @Published var demo = false
    /// App Store and TestFlight builds (JTRC_DISTRIBUTION=appstore) update through Apple, so
    /// the "check for app update" (meant for Sideloadly installs) is left out.
    static let isAppStore = (Bundle.main.object(forInfoDictionaryKey: "JTRCDistribution") as? String) == "appstore"
    @Published var toastText: String?
    weak var web: WKWebView?
    private var syncing = false
    private var reminderShown = false
    private var toastSeq = 0

    var connected: Bool { if case .ready = ble.state { return true }; return false }
    var appVersion: String { Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "?" }

    override init() {
        let support = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("JetTraceRC")
        try? FileManager.default.createDirectory(at: support, withIntermediateDirectories: true)
        // Keep the flights out of iCloud device backups' way? No: the opposite - an iPhone
        // backup (iCloud or a computer) includes Application Support, which is one more copy.
        store = FlightStore(root: support)
        backups = Backups(store: store, appVersion: Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "?")
        super.init()
        // Fingerprint files from before, and back up anything not yet backed up.
        DispatchQueue.global(qos: .utility).async { [weak self] in
            self?.backups.backupIfChanged()
            DispatchQueue.main.async { self?.pageRefresh() }
        }
    }

    // MARK: screens

    func showWeb() {
        ble.stopScan()
        demo = false
        showingWeb = true
    }

    func showDemo() {
        ble.stopScan()
        demo = true
        showingWeb = true
    }

    func goHome() {
        showingWeb = false
        demo = false
        if connected { ble.disconnect() }   // home = leave the logger; it can go back to sleep
        ble.scannerAutoDone = true          // and don't jump straight back onto it
        ble.startScan()
    }

    func bleStateChanged(_ s: LoggerBle.State) {
        switch s {
        case .ready:
            showWeb()
            syncInBackground()
        case .idle, .failed:
            if showingWeb && !demo { toast("Logger disconnected - showing the flights on this phone") }
        default: break
        }
    }

    func toast(_ m: String) {
        DispatchQueue.main.async {
            self.toastSeq += 1
            let n = self.toastSeq
            self.toastText = m
            DispatchQueue.main.asyncAfter(deadline: .now() + 3.5) { if self.toastSeq == n { self.toastText = nil } }
        }
    }

    // MARK: fetch() bridge

    /// From the page's shim: one fetch(). Always answered with resolve(id, ...).
    func request(id: Int, method m0: String, url: String, body: String) {
        let m = m0.uppercased()
        guard let comps = URLComponents(string: url.hasPrefix("http") || url.hasPrefix("jcl:") ? url : "jcl://app" + (url.hasPrefix("/") ? url : "/" + url)) else {
            resolve(id, 400, "application/json", JSON.data(["error": "bad url"])); return
        }
        let path = comps.path.isEmpty ? "/" : comps.path
        var pq = comps.percentEncodedPath.isEmpty ? "/" : comps.percentEncodedPath
        if let q = comps.percentEncodedQuery, !q.isEmpty { pq += "?" + q }
        let query: [String: String] = Dictionary((comps.queryItems ?? []).map { ($0.name, $0.value ?? "") }, uniquingKeysWith: { a, _ in a })
        if !connected { answerFromPhone(id, m, path, query); return }
        ble.request(method: m, path: pq, body: body.isEmpty ? nil : Data(body.utf8)) { [weak self] result in
            guard let self else { return }
            guard case .success(let r) = result, r.code < 500 else {
                self.answerFromPhone(id, m, path, query); return     // link dropped mid-request
            }
            let code = r.code == 0 ? 200 : r.code
            var out = r.body
            if code == 200 {
                switch (m, path) {
                case ("GET", "/api/flights.json"):
                    if let arr = JSON.array(r.body) { self.keepFlights(arr); out = JSON.data(self.store.merged(arr)) }
                case ("GET", "/api/helis.json"):
                    if let o = JSON.dict(r.body) { self.store.putHelis(o); out = JSON.data(self.store.helis()) }
                case ("POST", "/api/heli"):
                    if let o = JSON.dict(r.body) { self.store.putHelis(o) }
                case ("GET", "/api/flight.csv"):
                    if let k = query["key"] { self.store.putCsv(k, r.body) }
                case ("GET", "/api/heliinfo.json"):
                    if let o = JSON.dict(r.body) { self.store.putHeliInfo(o); out = JSON.data(self.store.heliInfo()) }
                case ("POST", "/api/heliinfo"):
                    if let o = JSON.dict(r.body) { self.store.putHeliInfo(o, changed: query["serial"]) }
                case ("POST", "/api/photo") where query["delete"] == "1":
                    let serial = query["serial"] ?? ""
                    if let o = JSON.dict(r.body) { self.store.putHeliInfo(o, changed: serial) }
                    self.store.removePhoto(serial)
                case ("GET", "/api/photo"):
                    if let s = query["serial"] { self.store.putPhoto(s, r.body) }
                default: break
                }
            }
            // Deleting a flight removes the phone's copy too (and it is not copied back).
            if m == "POST" && path == "/api/delete" {
                if self.store.deleteFlight(query["key"] ?? "") || code == 200 {
                    self.resolve(id, 200, "application/json", JSON.data(["ok": true])); return
                }
            }
            // Rolling store: the logger may no longer have an old flight's log, or a photo of a
            // model restored from a backup - the phone's copy answers instead.
            if code == 404 && m == "GET" && (path == "/api/flight.csv" || path == "/api/photo") {
                self.answerFromPhone(id, m, path, query); return
            }
            self.resolve(id, code, r.contentType.isEmpty ? "application/json" : r.contentType, out)
        }
    }

    /// The logger isn't connected: answer from the copies kept on the phone.
    private func answerFromPhone(_ id: Int, _ m: String, _ path: String, _ q: [String: String]) {
        let j = "application/json"
        switch (m, path) {
        case ("GET", "/api/flights.json"): resolve(id, 200, j, JSON.data(store.allFlights()))
        case ("GET", "/api/helis.json"): resolve(id, 200, j, JSON.data(store.helis()))
        case ("GET", "/api/heliinfo.json"): resolve(id, 200, j, JSON.data(store.heliInfo()))
        case ("GET", "/api/photo"):
            if let b = store.photo(q["serial"] ?? "") { resolve(id, 200, "text/plain", b) }
            else { resolve(id, 404, j, JSON.data(["error": "no photo on the phone"])) }
        case ("GET", "/api/flight.csv"):
            if let c = store.csv(q["key"] ?? "") { resolve(id, 200, "text/csv", c) }
            else { resolve(id, 404, j, JSON.data(["error": "this flight's log isn't on the phone"])) }
        case ("GET", "/api/status.json"):
            resolve(id, 200, j, JSON.data(["fw": "", "state": "Idle", "downloading": false, "dump_bytes": 0,
                                           "flights": store.count(), "via": "phone", "last": "", "rtc": false]))
        case ("GET", "/api/console"):
            resolve(id, 200, j, JSON.data(["first": 0, "next": 0, "total": 0, "text": "(logger not connected)\n"]))
        case ("POST", "/api/time"): resolve(id, 200, j, JSON.data(["ok": true]))
        case ("POST", "/api/delete"):
            store.deleteFlight(q["key"] ?? "")
            resolve(id, 200, j, JSON.data(["ok": true]))
        default:
            resolve(id, 503, j, JSON.data(["error": "the logger isn't connected - showing the flights on this phone"]))
        }
    }

    private func resolve(_ id: Int, _ code: Int, _ type: String, _ body: Data) {
        let args = JSON.text([id, code, type, body.base64EncodedString()] as [Any])
        js("window.__bleResolve&&window.__bleResolve.apply(null,\(args))")
    }

    func js(_ code: String) {
        DispatchQueue.main.async { self.web?.evaluateJavaScript(code, completionHandler: nil) }
    }

    /// Copies flight summaries from a list the logger sent.
    private func keepFlights(_ arr: [Any]) {
        for case let f as JSONDict in arr {
            guard let k = f["key"] as? String, !k.isEmpty, !store.isDeleted(k) else { continue }
            if let old = store.json(k), JSON.text([old["last_run"] ?? NSNull()]) != JSON.text([f["last_run"] ?? NSNull()]) {
                store.dropCsv(k)   // the logger rebuilt this flight: fetch its log again
            }
            store.putJson(k, f)
        }
    }

    // MARK: sync after connecting

    /// A Bluetooth request from a background thread, waiting for the reply (nil = no reply).
    func bleSync(_ method: String, _ path: String, body: Data? = nil) -> (Int, Data)? {
        let sem = DispatchSemaphore(value: 0)
        var out: (Int, Data)?
        DispatchQueue.main.async {
            self.ble.request(method: method, path: path, headers: body != nil ? ["Content-Type": "application/json"] : [:], body: body) { r in
                if case .success(let resp) = r { out = (resp.code == 0 ? 200 : resp.code, resp.body) }
                sem.signal()
            }
        }
        _ = sem.wait(timeout: .now() + 40)
        return out
    }

    private func enc(_ s: String) -> String { s.addingPercentEncoding(withAllowedCharacters: .alphanumerics) ?? s }

    func syncInBackground() {
        if syncing || updates.busy { return }
        syncing = true
        DispatchQueue.global(qos: .userInitiated).async { [self] in
            defer { syncing = false }
            guard let list = bleSync("GET", "/api/flights.json"), list.0 == 200, let arr = JSON.array(list.1) else { return }
            keepFlights(arr)
            if let h = bleSync("GET", "/api/helis.json"), h.0 == 200, let o = JSON.dict(h.1) { store.putHelis(o) }
            // service details + photos (fetch a photo only when its size changed)
            if let r = bleSync("GET", "/api/heliinfo.json"), r.0 == 200, let info = JSON.dict(r.1) {
                store.putHeliInfo(info)
                for (serial, v) in info {
                    let len = ((v as? JSONDict)?["photo_len"] as? NSNumber)?.intValue ?? 0
                    if len > 0 && len != store.photoLen(serial) && connected,
                       let p = bleSync("GET", "/api/photo?serial=" + enc(serial)), p.0 == 200 {
                        store.putPhoto(serial, p.1)
                    }
                }
            }
            // Firmware 1.2+ sends logs compressed, the raw ECU dump too, and runs the rolling store.
            let rolling = bleSync("GET", "/api/store.json")?.0 == 200
            var copied = 0
            var loggerKeys: [String] = []
            for case let f as JSONDict in arr {
                if !connected { break }
                guard let k = f["key"] as? String, FlightStore.safeKey(k) else { continue }
                loggerKeys.append(k)
                if store.isDeleted(k) {          // deleted on the phone while the logger was off
                    _ = bleSync("POST", "/api/delete?key=" + enc(k)); continue
                }
                if !store.hasCsv(k) && !store.isAbsent(k, "csv") {
                    var got: Data? = rolling ? fetchGz(k, "csv").flatMap { Deflate.gunzip($0) } : nil
                    if got == nil, let r = bleSync("GET", "/api/flight.csv?key=" + enc(k)) {
                        if r.0 == 404 { store.markAbsent(k, "csv") }
                        if r.0 == 200 && !r.1.isEmpty { got = r.1 }
                    }
                    if let c = got, !c.isEmpty { store.putCsv(k, c); copied += 1 }
                }
                if rolling && !store.hasRaw(k) && !store.isAbsent(k, "raw") && connected,
                   let z = fetchGz(k, "raw"), Deflate.gunzip(z) != nil {
                    store.putRaw(k, z)
                }
            }
            // Tell the logger which of its flights the phone now holds in full.
            if rolling && connected {
                _ = bleSync("POST", "/api/held", body: JSON.data(loggerKeys.filter { store.holds($0) }))
            }
            store.flush()
            if copied > 0 { toast("\(copied) new flight(s) copied to the phone") }
            let b = backups.backupIfChanged()
            DispatchQueue.main.async {
                if !b.ok { self.toast("Backup not made: \(b.message)") }
                self.pageRefresh()
                self.maybeRemind()
            }
        }
    }

    /// GET /api/flight.gz: a flight's log or raw dump as gzip (sent as base64). nil if the
    /// logger hasn't got it (then it is remembered as absent) or the transfer failed.
    private func fetchGz(_ k: String, _ part: String) -> Data? {
        guard let r = bleSync("GET", "/api/flight.gz?key=\(enc(k))&part=\(part)") else { return nil }
        if r.0 == 404 { store.markAbsent(k, part); return nil }
        guard r.0 == 200 else { return nil }
        return Data(base64Encoded: r.1, options: .ignoreUnknownCharacters)
    }

    // MARK: things the pages ask of the app (window.AndroidApp, see WebScreen)

    /// State the page reads synchronously (pushed into window.__jclApp).
    func appState() -> JSONDict {
        ["version": appVersion,
         "appStore": Self.isAppStore,
         "backup": backups.status(),
         "onedrive": ["ios": true, "configured": false, "flights": store.count()]]
    }

    func pageRefresh() {
        let st = JSON.text(appState())
        js("window.__jclApp=\(st);if(window.onBackupChanged)onBackupChanged()")
    }

    func appCall(_ fn: String, _ args: [Any]) {
        func s(_ i: Int) -> String { i < args.count ? (args[i] as? String ?? "\(args[i])") : "" }
        switch fn {
        case "home": goHome()
        case "checkAppUpdate": updates.checkApp(manual: true)
        case "firmwareReleases": updates.firmwareList()
        case "installFirmware":
            if !connected { toast("Connect to the logger first."); return }
            updates.installFirmware(tag: s(0), board: s(1))
        case "backupShare": shareBackup()
        case "backupSave": saveBackup()
        case "backupRestore": pickRestore()
        case "backupNow":
            DispatchQueue.global().async { let r = self.backups.backupIfChanged(force: true); self.toast(r.message); DispatchQueue.main.async { self.pageRefresh() } }
        case "backupAccept":
            DispatchQueue.global().async { let r = self.backups.acceptCurrentFiles(); self.toast(r.message); DispatchQueue.main.async { self.pageRefresh() } }
        case "saveFile": shareData(name: s(0), data: Data(s(1).utf8))
        case "saveFileB64":
            if let d = Data(base64Encoded: s(1), options: .ignoreUnknownCharacters) { shareData(name: s(0), data: d) }
            else { toast("Could not export the file") }
        case "oneDriveSignIn", "oneDriveUploadNow", "oneDriveSignOut":
            toast("Use Share backup to copy your flights to OneDrive or iCloud.")
        default: break
        }
    }

    // MARK: backups: share / save / restore, reminder

    /// After 20 new flights or 30 days: ask the owner to copy the flights off the phone.
    func maybeRemind() {
        guard !reminderShown, showingWeb, !demo, let text = backups.reminderText() else { return }
        reminderShown = true
        let a = UIAlertController(title: "Copy your flights off this phone",
            message: text + "\n\nIf this phone is lost or broken, a backup saved somewhere else (iCloud Drive, Google Drive, OneDrive, email, a PC...) is the only way to get them back.",
            preferredStyle: .alert)
        a.addAction(UIAlertAction(title: "Share backup", style: .default) { _ in self.shareBackup() })
        a.addAction(UIAlertAction(title: "Save to Files…", style: .default) { _ in self.saveBackup() })
        a.addAction(UIAlertAction(title: "Later", style: .cancel) { _ in self.backups.snooze(days: 3) })
        present(a)
    }

    private func exportBackup(_ then: @escaping (URL) -> Void) {
        DispatchQueue.global(qos: .userInitiated).async {
            let f = self.backups.exportCopy(into: FileManager.default.temporaryDirectory.appendingPathComponent("exports"))
            DispatchQueue.main.async {
                guard let f else {
                    let p = self.backups.status()["problem"] as? String ?? ""
                    self.toast(p.isEmpty ? "No backup to share yet" : p); return
                }
                then(f)
            }
        }
    }

    func shareBackup() {
        exportBackup { f in
            let vc = UIActivityViewController(activityItems: [f], applicationActivities: nil)
            // "Last copied" only when an app was chosen and finished.
            vc.completionWithItemsHandler = { type, completed, _, _ in
                if completed && type != nil { self.backups.markCopied("shared"); self.pageRefresh() }
            }
            self.present(vc)
        }
    }

    private var exportPickerDelegate: PickerDelegate?
    func saveBackup() {
        exportBackup { f in
            let picker = UIDocumentPickerViewController(forExporting: [f], asCopy: true)
            let d = PickerDelegate { urls in
                if !urls.isEmpty { self.backups.markCopied("saved"); self.toast("Backup saved"); self.pageRefresh() }
            }
            self.exportPickerDelegate = d
            picker.delegate = d
            self.present(picker)
        }
    }

    private var restorePickerDelegate: PickerDelegate?
    func pickRestore() {
        let picker = UIDocumentPickerViewController(forOpeningContentTypes: [.zip, .data], asCopy: true)
        let d = PickerDelegate { urls in
            guard let u = urls.first else { return }
            self.toast("Reading the backup…")
            DispatchQueue.global(qos: .userInitiated).async {
                let r: Backups.RestoreResult
                if let data = try? Data(contentsOf: u) { r = self.backups.restore(data) }
                else { r = Backups.RestoreResult(ok: false, message: "Could not read that file.") }
                DispatchQueue.main.async {
                    let a = UIAlertController(title: r.ok ? "Restore backup" : "Restore failed", message: r.message, preferredStyle: .alert)
                    a.addAction(UIAlertAction(title: "OK", style: .default))
                    self.present(a)
                    self.js("if(window.reloadAll)reloadAll()")
                    self.pageRefresh()
                }
            }
        }
        restorePickerDelegate = d
        picker.delegate = d
        present(picker)
    }

    /// The pages' exports (CSV, Excel): hand the file to the share sheet ("Save to Files" is in it).
    func shareData(name: String, data: Data) {
        let safe = String(name.map { $0.isLetter || $0.isNumber || $0 == "." || $0 == "-" || $0 == "_" ? $0 : "_" })
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("exports")
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let f = dir.appendingPathComponent(safe.isEmpty ? "export" : safe)
        do { try data.write(to: f, options: .atomic) } catch { toast("Could not export: \(error.localizedDescription)"); return }
        DispatchQueue.main.async { self.present(UIActivityViewController(activityItems: [f], applicationActivities: nil)) }
    }

    func present(_ vc: UIViewController) {
        // A little later: the page's own confirm() box may still be closing, and iOS will
        // not present over a view controller that is being dismissed.
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.35) {
            guard let scene = UIApplication.shared.connectedScenes.compactMap({ $0 as? UIWindowScene }).first,
                  let root = (scene.windows.first(where: { $0.isKeyWindow }) ?? scene.windows.first)?.rootViewController
            else { return }
            var top = root
            while let next = top.presentedViewController { top = next }
            if let pop = vc.popoverPresentationController {      // iPad: anchor the sheet
                pop.sourceView = top.view
                pop.sourceRect = CGRect(x: top.view.bounds.midX, y: top.view.bounds.midY, width: 1, height: 1)
                pop.permittedArrowDirections = []
            }
            top.present(vc, animated: true)
        }
    }
}

/// UIDocumentPicker delegate as a closure (the picker holds its delegate weakly).
final class PickerDelegate: NSObject, UIDocumentPickerDelegate {
    let done: ([URL]) -> Void
    init(_ done: @escaping ([URL]) -> Void) { self.done = done }
    func documentPicker(_ c: UIDocumentPickerViewController, didPickDocumentsAt urls: [URL]) { done(urls) }
    func documentPickerWasCancelled(_ c: UIDocumentPickerViewController) { done([]) }
}
