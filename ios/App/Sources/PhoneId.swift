// JetTrace RC iPhone app :: PhoneId.swift
//
// Who this phone is to a logger (firmware 1.4+, src/owner.h). Every request carries
//   X-Phone:      a random 32-hex key made once for this app install (kept in backups, so a
//                 restored backup keeps the ownership)
//   X-Phone-Name: the phone's name, shown in the logger's owner list.
// The app also remembers which loggers this phone owns (by their 4-hex id, the "A3F7" in
// "JetTrace-A3F7"), to list them first and to auto-connect only to them.
// Twin of the Android app's PhoneId.kt. GPL-3.0-or-later.

import Foundation
import Security
import UIKit

enum PhoneId {
    private static let d = UserDefaults.standard

    static func valid(_ k: String) -> Bool {
        k.count == 32 && k.allSatisfy { $0.isHexDigit }
    }

    static var key: String {
        if let k = d.string(forKey: "phoneKey"), valid(k) { return k }
        var b = [UInt8](repeating: 0, count: 16)
        if SecRandomCopyBytes(kSecRandomDefault, b.count, &b) != errSecSuccess {
            for i in b.indices { b[i] = UInt8.random(in: 0...255) }
        }
        let k = b.map { String(format: "%02x", $0) }.joined()
        d.set(k, forKey: "phoneKey")
        return k
    }

    static var name: String {
        let n = UIDevice.current.name.filter { $0 >= " " && $0 != "\"" && $0 != "\\" }
            .trimmingCharacters(in: .whitespaces)
        return n.isEmpty ? "iPhone" : String(n.prefix(30))
    }

    static var headers: [String: String] { ["X-Phone": key, "X-Phone-Name": name] }

    // MARK: loggers this phone owns

    static var owned: Set<String> { Set(d.stringArray(forKey: "ownedLoggers") ?? []) }
    private static func setOwned(_ s: Set<String>) { d.set(Array(s).sorted(), forKey: "ownedLoggers") }

    /// A logger whose advert says it has no owner any more.
    static func forget(_ id: String) {
        var s = owned
        if s.remove(id.uppercased()) != nil { setOwned(s) }
    }

    /// From the logger's owner object ({"id":"A3F7","you":"owner"|"other"|"unclaimed",...}).
    static func noteOwner(id: String, you: String) {
        guard id.count == 4 else { return }
        let u = id.uppercased()
        var s = owned
        if you == "owner" { s.insert(u) } else { s.remove(u) }
        if s != owned { setOwned(s) }
        d.set(u, forKey: "lastLoggerId")
    }

    /// For backup.json: this phone's key and the loggers it owns.
    static func backupInfo() -> [String: Any] { ["key": key, "owned": Array(owned).sorted()] }

    /// After a restore: take over the backed-up phone's ownership if this phone owns nothing yet.
    @discardableResult
    static func restore(_ o: [String: Any]?) -> Bool {
        guard let k = o?["key"] as? String, valid(k), owned.isEmpty, k.lowercased() != key.lowercased() else { return false }
        d.set(k.lowercased(), forKey: "phoneKey")
        let ids = (o?["owned"] as? [Any] ?? []).compactMap { ($0 as? String)?.uppercased() }.filter { $0.count == 4 }
        setOwned(Set(ids))
        return true
    }
}
