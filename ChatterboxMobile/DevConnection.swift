#if CHATTERBOX_RELAY
import Foundation
import Security
import Network
/// The QR pins a private authority. Trust is limited to this URLSession, for the
/// paired endpoint only. Redirects never carry a token or invitation to another host.
final class DevTrust: NSObject, URLSessionDelegate, URLSessionTaskDelegate, @unchecked Sendable {
    let pin: Data
    let identity: SecIdentity?

    init(pin: Data, identity: SecIdentity? = nil) {
        self.pin = pin
        self.identity = identity
    }

    func session() -> URLSession {
        let config = URLSessionConfiguration.ephemeral
        config.tlsMinimumSupportedProtocolVersion = .TLSv13
        config.urlCache = nil
        config.urlCredentialStorage = nil
        config.httpCookieStorage = nil
        return URLSession(configuration: config, delegate: self, delegateQueue: nil)
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void) {
        completionHandler(nil)
    }

    func urlSession(_ session: URLSession, didReceive challenge: URLAuthenticationChallenge,
                    completionHandler: @escaping (URLSession.AuthChallengeDisposition, URLCredential?) -> Void) {
        let space = challenge.protectionSpace
        switch space.authenticationMethod {
        case NSURLAuthenticationMethodServerTrust:
            if let trust = space.serverTrust, trusted(trust) {
                completionHandler(.useCredential, URLCredential(trust: trust))
                return
            }
        case NSURLAuthenticationMethodClientCertificate:
            if let identity {
                completionHandler(.useCredential, URLCredential(identity: identity, certificates: nil, persistence: .none))
            } else {
                // Only the invitation exchange may proceed without a client identity.
                completionHandler(.performDefaultHandling, nil)
            }
            return
        default: break
        }
        completionHandler(.cancelAuthenticationChallenge, nil)
    }

    private func trusted(_ trust: SecTrust) -> Bool {
        SecTrustSetNetworkFetchAllowed(trust, false)
        guard let chain = SecTrustCopyCertificateChain(trust) as? [SecCertificate],
              chain.count == 2, let root = chain.last,
              let key = SecCertificateCopyKey(root),
              let raw = SecKeyCopyExternalRepresentation(key, nil) as Data?, raw == pin,
              SecTrustSetAnchorCertificates(trust, [root] as CFArray) == errSecSuccess,
              SecTrustSetAnchorCertificatesOnly(trust, true) == errSecSuccess,
              SecTrustSetPolicies(trust, SecPolicyCreateSSL(true, Flavor.current.relayTLSName as CFString)) == errSecSuccess
        else { return false }
        return SecTrustEvaluateWithError(trust, nil)
    }
}

/// The first Mac keeps its original Keychain identifiers, including after an upgrade.
struct DevKeychain {
    private let service: String

    init(hostID: UUID?) {
        service = Flavor.current.relayKeychain + (hostID.map { "." + $0.uuidString } ?? "")
    }

    fileprivate var item: [String:Any] {
        [kSecClass as String:kSecClassGenericPassword, kSecAttrService as String:service,
         kSecAttrAccount as String:"paired-device"]
    }
    private var keyItem: [String:Any] {
        [kSecClass as String:kSecClassKey, kSecAttrKeyType as String:kSecAttrKeyTypeECSECPrimeRandom,
         kSecAttrApplicationTag as String:Data(service.utf8)]
    }
    fileprivate var certItem: [String:Any] {
        [kSecClass as String:kSecClassCertificate, kSecAttrLabel as String:service]
    }
    func clear() {
        for match in [item, certItem, keyItem] { SecItemDelete(match as CFDictionary) }
    }

    func read() -> DevCredential? {
        var q = item, value: AnyObject?
        q[kSecReturnData as String] = true
        guard SecItemCopyMatching(q as CFDictionary, &value) == errSecSuccess, let data = value as? Data else { return nil }
        return try? JSONDecoder().decode(DevCredential.self, from: data)
    }

    func makeKey() throws -> Data {
        let attributes: [String:Any] = [
            kSecAttrKeyType as String:kSecAttrKeyTypeECSECPrimeRandom,
            kSecAttrKeySizeInBits as String:256,
            kSecPrivateKeyAttrs as String:[
                kSecAttrIsPermanent as String:true,
                kSecAttrAccessible as String:kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly,
                kSecAttrApplicationTag as String:Data(service.utf8)
            ] as [String:Any]
        ]
        guard let key = SecKeyCreateRandomKey(attributes as CFDictionary, nil),
              let pub = SecKeyCopyPublicKey(key),
              let raw = SecKeyCopyExternalRepresentation(pub, nil) as Data? else {
            throw MobileError(message: "Couldn’t create a device key in Keychain.")
        }
        return raw
    }
}

/// iOS generates a non-synchronizing private key. Only its public point leaves
/// the device. The Mac signs that key for this one device registration.
struct DevCredential: Codable {
    let pin: Data
    let certificate: Data
    let token: String
    let macName: String
    let hosts: [String]

    func identity() throws -> SecIdentity {
        let query: [String:Any] = [kSecClass as String:kSecClassIdentity, kSecMatchLimit as String:kSecMatchLimitAll,
                                   kSecReturnRef as String:true]
        var raw: AnyObject?
        if SecItemCopyMatching(query as CFDictionary, &raw) == errSecSuccess,
           let identities = raw as? [SecIdentity] {
            for identity in identities {
                var cert: SecCertificate?
                if SecIdentityCopyCertificate(identity, &cert) == errSecSuccess, let cert,
                   SecCertificateCopyData(cert) as Data == certificate { return identity }
            }
        }
        throw MobileError(message: "Couldn’t load this device’s certificate. Create a new invitation.")
    }

    func install(in keychain: DevKeychain) throws -> SecIdentity {
        guard let cert = SecCertificateCreateWithData(nil, certificate as CFData) else {
            throw MobileError(message: "The Mac returned an invalid certificate.")
        }
        var certData = keychain.certItem
        certData[kSecValueRef as String] = cert
        var record = keychain.item
        record[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
        record[kSecValueData as String] = try JSONEncoder().encode(self)
        guard SecItemAdd(certData as CFDictionary, nil) == errSecSuccess,
              SecItemAdd(record as CFDictionary, nil) == errSecSuccess else {
            throw MobileError(message: "Couldn’t save this device’s identity in Keychain.")
        }
        return try identity()
    }
}

/// A single monitor serves the app's stores. Keep the normal retry envelope
/// for every request, including when switching networks during a mutation.
final class RelayNetwork: @unchecked Sendable {
    static let shared = RelayNetwork()
    private let monitor = NWPathMonitor()
    private init() {
        monitor.pathUpdateHandler = { _ in }
        monitor.start(queue: DispatchQueue(label: "relay.network"))
    }
    var cellular: Bool {
        #if RELAY_TEST && targetEnvironment(simulator)
        if ProcessInfo.processInfo.environment["TEST_CELLULAR"] == "1" { return true }
        #endif
        return monitor.currentPath.usesInterfaceType(.cellular)
    }
}

enum DevRoute {
    static let prefix = "relay@"
    static func hosts(_ ips: [String]) -> [String] {
        let local = ips.filter(Flavor.localRelayAddress)
        let internet = ips.first { InternetRelay.host($0) != nil }
        return local + local.map { prefix + $0 } + [internet].compactMap { $0 }
    }
    static func label(_ route: String) -> String {
        if InternetRelay.host(route) != nil { return "Internet relay" }
        return route.hasPrefix(prefix) ? "Local relay" : "Direct"
    }
    static func url(_ route: String, _ path: String) -> URL {
        let internet = InternetRelay.endpoint(route)
        let relay = route.hasPrefix(prefix)
        let host = relay ? String(route.dropFirst(prefix.count)) : route
        #if RELAY_TEST && targetEnvironment(simulator)
        let key: String
        if let internet {
            key = internet.port == Flavor.current.studioInternetPhonePort ? "TEST_STUDIO_INTERNET" : "TEST_INTERNET"
        } else {
            key = host == "10.0.0.2" ? "TEST_STUDIO" : relay ? "TEST_RELAY" : "TEST_DIRECT"
        }
        guard let port = ProcessInfo.processInfo.environment[key].flatMap(UInt16.init), port > 0 else { return URL(string: "about:blank")! }
        return URL(string: "https://127.0.0.1:\(port)\(path)")!
        #else
        if let internet, let url = URL(string: "https://\(internet.host):\(internet.port)\(path)") { return url }
        let port = relay ? Flavor.current.localRelayPort : Flavor.current.securePhonePort
        guard Flavor.localRelayAddress(host), let url = URL(string: "https://\(host):\(port)\(path)") else {
            return URL(string: "about:blank")!
        }
        return url
        #endif
    }
}
#endif
