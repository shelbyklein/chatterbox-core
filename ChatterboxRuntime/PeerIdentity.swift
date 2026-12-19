import Foundation
import Darwin
import Security
import CryptoKit

/// Only signed user-facing apps can obtain approval/answer capabilities.
/// Other same-user peers receive the agent role and can never approve.
enum RuntimePeerIdentity {
    private struct AuditKey: Hashable {
        let v0, v1, v2, v3, v4, v5, v6, v7: UInt32
        init(_ token: audit_token_t) {
            v0 = token.val.0; v1 = token.val.1; v2 = token.val.2; v3 = token.val.3
            v4 = token.val.4; v5 = token.val.5; v6 = token.val.6; v7 = token.val.7
        }
    }
    private struct VerifiedInfo {
        let valid: Bool
        let bundleID: String
        let teamID: String
    }
    private static let cacheLock = NSLock()
    private nonisolated(unsafe) static var verifiedCache: [AuditKey: VerifiedInfo] = [:]

    private static func peerAuditToken(_ fd: Int32) -> audit_token_t? {
        var token = audit_token_t()
        var size = socklen_t(MemoryLayout<audit_token_t>.size)
        guard getsockopt(fd, SOL_LOCAL, LOCAL_PEERTOKEN, &token, &size) == 0,
              size == socklen_t(MemoryLayout<audit_token_t>.size) else { return nil }
        return token
    }

    private static func verify(_ fd: Int32) -> VerifiedInfo? {
        let token = peerAuditToken(fd)
        let key = token.map(AuditKey.init)
        if let key {
            cacheLock.lock()
            if let hit = verifiedCache[key] {
                cacheLock.unlock()
                return hit
            }
            cacheLock.unlock()
        }
        var pid: pid_t = 0
        var size = socklen_t(MemoryLayout<pid_t>.size)
        guard getsockopt(fd, SOL_LOCAL, LOCAL_PEERPID, &pid, &size) == 0 else { return nil }
        var code: SecCode?
        let attrs: CFDictionary = if var token {
            [kSecGuestAttributeAudit: Data(bytes: &token, count: MemoryLayout<audit_token_t>.size)] as CFDictionary
        } else {
            [kSecGuestAttributePid: pid] as CFDictionary
        }
        guard SecCodeCopyGuestWithAttributes(nil, attrs, [], &code) == errSecSuccess, let code else { return nil }
        let validity = SecCodeCheckValidity(code, [], nil)
        var staticCode: SecStaticCode?
        let extraction = SecCodeCopyStaticCode(code, [], &staticCode)
        guard let staticCode else { return nil }
        var info: CFDictionary?
        let signing = SecCodeCopySigningInformation(staticCode, SecCSFlags(rawValue: kSecCSSigningInformation), &info)
        guard extraction == errSecSuccess, signing == errSecSuccess,
              let data = info as? [String: Any],
              let id = data[kSecCodeInfoIdentifier as String] as? String else { return nil }
        let team = data[kSecCodeInfoTeamIdentifier as String] as? String ?? ""
        let result = VerifiedInfo(valid: validity == errSecSuccess, bundleID: id, teamID: team)
        if let key {
            cacheLock.lock()
            if verifiedCache.count > 64 { verifiedCache.removeAll(keepingCapacity: true) }
            verifiedCache[key] = result
            cacheLock.unlock()
        }
        return result
    }

    static func permitsUIRole(_ role:String,fd:Int32,root:URL)->Bool {
        #if DEBUG
        if ProcessInfo.processInfo.environment["CHATTERBOX_TEST_TRUST_UI"]=="1",root.path.hasPrefix("/tmp/chatterbox-test-"){return true}
        #endif
        guard role == "ui", let info = verify(fd) else { return false }
        return info.bundleID == Flavor.current.appBundleID
    }
    /// Matches signed app and (when permitted) background service identifiers for this flavor.
    /// Production `chatterboxd` signs with its bare executable identifier (`chatterboxd`), while
    /// Dev signs with `com.shelbyklein.Chatterbox.dev.Daemon`.
    static func isTrustedIdentifier(_ identifier: String, allowDaemon: Bool = false, flavor: Flavor = .current) -> Bool {
        if identifier == flavor.appBundleID { return true }
        guard allowDaemon else { return false }
        return identifier == flavor.daemonBundleID || (!flavor.isDev && identifier == flavor.daemonName)
    }

    static func trustedUI(_ fd:Int32, root:URL,allowDaemon:Bool=false) -> Bool {
        #if DEBUG
        if ProcessInfo.processInfo.environment["CHATTERBOX_TEST_TRUST_UI"] == "1",root.path.hasPrefix("/tmp/chatterbox-test-") {return true}
        #endif
        guard let info = verify(fd), info.valid, info.teamID == Flavor.teamID else { return false }
        return isTrustedIdentifier(info.bundleID, allowDaemon: allowDaemon)
    }

    /// Scoped Agent management role for the signed Mac app OR the authenticated MacBook
    /// StudioLink / Agent-forwarding SSH peer on Mac Studio (which connects via `sshd` → `/usr/bin/nc`).
    /// Never grants session approval, answer, shell, or preference privileges.
    static func permitsAgentUIRole(_ fd: Int32, root: URL) -> Bool {
        if trustedUI(fd, root: root, allowDaemon: true) { return true }
        guard ProcessInfo.processInfo.environment[Flavor.current.studioServiceMarker] == "1" else { return false }
        var pid: pid_t = 0
        var size = socklen_t(MemoryLayout<pid_t>.size)
        guard getsockopt(fd, SOL_LOCAL, LOCAL_PEERPID, &pid, &size) == 0, pid > 1 else { return false }
        return isSSHNetcatPeer(pid)
    }

    private static func processBSDInfo(_ pid: pid_t) -> proc_bsdinfo? {
        var info = proc_bsdinfo()
        let expected = Int32(MemoryLayout<proc_bsdinfo>.stride)
        let got = proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, &info, expected)
        return got == expected ? info : nil
    }

    private static func processComm(_ info: proc_bsdinfo) -> String {
        withUnsafeBytes(of: info.pbi_comm) { raw in
            let bytes = raw.prefix { $0 != 0 }
            return String(decoding: bytes, as: UTF8.self)
        }
    }

    private static func isSSHNetcatPeer(_ pid: pid_t) -> Bool {
        guard let first = processBSDInfo(pid) else { return false }
        guard processComm(first) == "nc" else { return false }
        var current = pid_t(first.pbi_ppid)
        var sawSSH = false
        for _ in 0..<10 {
            guard current > 1, let info = processBSDInfo(current) else { break }
            let comm = processComm(info).lowercased()
            if comm.contains("chatterboxhost") || comm == "claude" || comm == "codex" || comm == "gemini" || comm == "agy" {
                return false
            }
            if comm == "sshd" || comm.hasPrefix("sshd-") {
                sawSSH = true
            }
            let parent = pid_t(info.pbi_ppid)
            if parent == current { break }
            current = parent
        }
        return sawSSH
    }
}
