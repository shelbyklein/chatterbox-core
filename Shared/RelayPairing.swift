#if CHATTERBOX_DEV
import CryptoKit
import Foundation

/// An invitation is delivered out of band. The phone checks the CA pin before
/// transmitting the single-use secret over TLS. Never put this value in a URL.
struct DevInvitation {
    let addresses: [String]
    let authority: Data
    let secret: String

    struct Invalid: LocalizedError {
        var errorDescription: String? { "Use a local pairing code from Chatterbox Dev on your Mac." }
    }

    init(_ input: String) throws {
        guard input.utf8.count < 1024 else { throw Invalid() }
        let fields = input.trimmingCharacters(in: .whitespacesAndNewlines).components(separatedBy: "|")
        guard fields.count == 4, fields[0] == "CBDEV1",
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
        let payload = ["CBDEV1", hosts.prefix(16).joined(separator: ","), pin, pending.secret].joined(separator: "|")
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
