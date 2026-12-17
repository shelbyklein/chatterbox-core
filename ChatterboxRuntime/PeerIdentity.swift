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
    static func trustedUI(_ fd:Int32, root:URL,allowDaemon:Bool=false) -> Bool {
        #if DEBUG
        if ProcessInfo.processInfo.environment["CHATTERBOX_TEST_TRUST_UI"] == "1",root.path.hasPrefix("/tmp/chatterbox-test-") {return true}
        #endif
        guard let info = verify(fd), info.valid, info.teamID == Flavor.teamID else { return false }
        return info.bundleID == Flavor.current.appBundleID || (allowDaemon && info.bundleID == Flavor.current.daemonBundleID)
    }
}
