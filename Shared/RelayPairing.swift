#if CHATTERBOX_RELAY
import CryptoKit
import Foundation

/// Only a reply from the paired Mac may advertise an internet route.
/// Invitations always carry strictly local addresses.
enum InternetRelay {
    private static let prefix = "internet@"
    private static let studioPrefix = "internet-studio@"

    static func route(host: String, studio: Bool) -> String {
        (studio ? studioPrefix : prefix) + host
    }

    static func validHost(_ ip: String) -> Bool {
        let parts = ip.split(separator: ".", omittingEmptySubsequences: false)
        guard parts.count == 4,
              parts.allSatisfy({ UInt8($0).map { String($0) } == String($0) }),
              let a = Int(parts[0]), let b = Int(parts[1]), let c = Int(parts[2]),
              (1...223).contains(a), a != 127, !Flavor.localRelayAddress(ip) else { return false }
        switch (a,b,c) {
        case (100,64...127,_), (169,254,_), (192,0,0), (192,0,2), (192,88,99),
             (198,18...19,_), (198,51,100), (203,0,113): return false
        default: return true
        }
    }

    static func host(_ route: String) -> String? {
        endpoint(route)?.host
    }

    /// Never accept a free-form port, URL or hostname from a remote service.
    static func endpoint(_ route: String) -> (host: String, port: UInt16)? {
        let studio = route.hasPrefix(studioPrefix)
        guard studio || route.hasPrefix(prefix) else { return nil }
        let value = String(route.dropFirst(studio ? studioPrefix.count : prefix.count))
        guard validHost(value) else { return nil }
        return (value, studio ? Flavor.current.studioInternetPhonePort : Flavor.current.internetPhonePort)
    }
}

/// An invitation is delivered out of band. The phone checks the CA pin before
/// transmitting the single-use secret over TLS. Never put this value in a URL.
struct DevInvitation {
    let addresses: [String]
    let authority: Data
    let secret: String

    struct Invalid: LocalizedError {
        var errorDescription: String? { "Use a local pairing code from \(Flavor.current.appName) on your Mac." }
    }

    init(_ input: String) throws {
        guard input.utf8.count < 1024 else { throw Invalid() }
        let fields = input.trimmingCharacters(in: .whitespacesAndNewlines).components(separatedBy: "|")
        guard fields.count == 4, fields[0] == Flavor.current.invitationPrefix,
              let pin = Data(base64Encoded: fields[2]),
              (try? P256.Signing.PublicKey(x963Representation: pin)) != nil,
              Data(base64Encoded: fields[3])?.count == 32 else { throw Invalid() }
        let ips = fields[1].components(separatedBy: ",")
        guard (1...16).contains(ips.count), ips.allSatisfy(Flavor.localRelayAddress) else { throw Invalid() }
        authority = pin
        secret = fields[3]
        addresses = ips
    }
}

/// Bind an in-place upgrade to an existing pairing without transferring the old
/// bearer token to the scanned endpoint. The invitation changes for each attempt.
enum PairingUpgrade {
    static let header = "X-Chatterbox-Upgrade"
    static func hash(_ token: String) -> String {
        SHA256.hash(data: Data(token.utf8)).map { String(format: "%02x", $0) }.joined()
    }
    static func proof(hash: String, secret: String) -> String {
        let key = SymmetricKey(data: Data(hash.utf8))
        return Data(HMAC<SHA256>.authenticationCode(for: Data(secret.utf8), using: key)).base64EncodedString()
    }
    static func matches(_ proof: String, hash: String, secret: String) -> Bool {
        guard let bytes = Data(base64Encoded: proof) else { return false }
        return HMAC<SHA256>.isValidAuthenticationCode(bytes, authenticating: Data(secret.utf8), using: SymmetricKey(data: Data(hash.utf8)))
    }
}

/// Mutated exclusively on the daemon's main actor. Checking and consuming are
/// synchronous so two simultaneous scans can never authorize two different keys.
struct RelayInvitations {
    private var pending: (secret: String, expires: Date)?

    mutating func cancel() { pending = nil }

    mutating func issue(at now: Date = Date()) {
        let code = SymmetricKey(size: .bits256).withUnsafeBytes { Data($0).base64EncodedString() }
        pending = (code, now.addingTimeInterval(600))
    }

    func current(hosts: [String], authority: P256.Signing.PublicKey, at now: Date = Date()) -> (code: String, expires: Date)? {
        guard let pending, now < pending.expires, !hosts.isEmpty, hosts.allSatisfy(Flavor.localRelayAddress) else { return nil }
        let pin = authority.x963Representation.base64EncodedString()
        let payload = [Flavor.current.invitationPrefix, hosts.prefix(16).joined(separator: ","), pin, pending.secret].joined(separator: "|")
        return (payload, pending.expires)
    }

    mutating func redeem(_ value: String, at now: Date = Date()) -> Bool {
        guard let pending, now < pending.expires,
              let expected = Data(base64Encoded: pending.secret), let supplied = Data(base64Encoded: value),
              SymmetricKey(data: expected) == SymmetricKey(data: supplied) else { return false }
        self.pending = nil
        return true
    }
}

#if os(macOS) && !CHATTERBOX_HEADLESS
import CoreImage.CIFilterBuiltins

func invitationImage(_ value: String) -> CGImage? {
    let filter = CIFilter.qrCodeGenerator()
    filter.message = Data(value.utf8)
    filter.correctionLevel = "M"
    guard let image = filter.outputImage else { return nil }
    let sized = image.transformed(by: CGAffineTransform(scaleX: 6, y: 6))
    return CIContext().createCGImage(sized, from: sized.extent)
}
#endif
#endif
