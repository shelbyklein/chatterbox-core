import Foundation
import Darwin
import Security
import CryptoKit

/// Only signed user-facing apps can obtain approval/answer capabilities.
/// Other same-user peers receive the agent role and can never approve.
enum RuntimePeerIdentity {
    static func permitsUIRole(_ role:String,fd:Int32,root:URL)->Bool {
        #if DEBUG
        if ProcessInfo.processInfo.environment["CHATTERBOX_TEST_TRUST_UI"]=="1",root.path.hasPrefix("/tmp/chatterbox-test-"){return true}
        #endif
        var pid:pid_t=0;var size=socklen_t(MemoryLayout<pid_t>.size)
        guard getsockopt(fd,SOL_LOCAL,LOCAL_PEERPID,&pid,&size)==0 else{return false}
        var code:SecCode?;var info:CFDictionary?;var staticCode:SecStaticCode?
        guard SecCodeCopyGuestWithAttributes(nil,[kSecGuestAttributePid:pid] as CFDictionary,[],&code)==errSecSuccess,let code,
              SecCodeCopyStaticCode(code,[],&staticCode)==errSecSuccess,let staticCode,
              SecCodeCopySigningInformation(staticCode,SecCSFlags(rawValue:kSecCSSigningInformation),&info)==errSecSuccess,let data=info as? [String:Any],
              let id=data[kSecCodeInfoIdentifier as String] as? String else{return false}
        return role=="ui" && id==Flavor.current.appBundleID
    }
    static func trustedUI(_ fd:Int32, root:URL,allowDaemon:Bool=false) -> Bool {
        #if DEBUG
        if ProcessInfo.processInfo.environment["CHATTERBOX_TEST_TRUST_UI"] == "1",root.path.hasPrefix("/tmp/chatterbox-test-") {return true}
        #endif
        var pid:pid_t=0;var size=socklen_t(MemoryLayout<pid_t>.size)
        guard getsockopt(fd,SOL_LOCAL,LOCAL_PEERPID,&pid,&size)==0 else {return false}
        var code:SecCode?
        guard SecCodeCopyGuestWithAttributes(nil,[kSecGuestAttributePid:pid] as CFDictionary,[],&code)==errSecSuccess,let code else{return false}
        var info:CFDictionary?
        var staticCode:SecStaticCode?
        let validity=SecCodeCheckValidity(code,[],nil)
        let extraction=SecCodeCopyStaticCode(code,[],&staticCode)
        guard let staticCode else{return false}
        let signing=SecCodeCopySigningInformation(staticCode,SecCSFlags(rawValue:kSecCSSigningInformation),&info)
        guard validity==errSecSuccess,extraction==errSecSuccess,signing==errSecSuccess,
              let data=info as? [String:Any],let id=data[kSecCodeInfoIdentifier as String] as? String,
              let team=data[kSecCodeInfoTeamIdentifier as String] as? String,team==Flavor.teamID else {return false}
        return id==Flavor.current.appBundleID || (allowDaemon && id==Flavor.current.daemonBundleID)
    }
}
