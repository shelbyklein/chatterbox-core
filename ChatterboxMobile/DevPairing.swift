#if CHATTERBOX_RELAY
import SwiftUI
import VisionKit
import AVFoundation

struct DevPairing: View {
    @Environment(MobileStore.self) private var store
    @Environment(\.dismiss) private var dismiss
    var upgrade = false
    @State private var scanning = false
    @State private var pairing = false
    @State private var code = ""
    @State private var error: String?

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(spacing: 24) {
                    Image(systemName: "lock.desktopcomputer")
                        .font(.system(size: 54, weight: .light)).padding(.top, 32)
                    VStack(spacing: 8) {
                        Text("Pair with your Mac").font(.title.bold())
                        Text("On your Mac, open \(Flavor.current.appName) → Settings → iPhone and choose Pair a device.")
                            .foregroundStyle(.secondary)
                    }.multilineTextAlignment(.center)
                    if upgrade {
                        Text("This replaces your current connection with local Wi-Fi only. You’ll need to be on the same network as your Mac. Tailscale and notification media previews won’t be used for this pairing.")
                            .font(.callout).foregroundStyle(.secondary).multilineTextAlignment(.center)
                    }
                    VStack(spacing: 14) {
                        Button {
                            Task {
                                guard DataScannerViewController.isSupported,
                                      await AVCaptureDevice.requestAccess(for: .video),
                                      DataScannerViewController.isAvailable else {
                                    error = "Camera unavailable. Allow camera access in Settings or paste an invitation."
                                    return
                                }
                                error = nil
                                scanning = true
                            }
                        } label: {
                            Label("Scan pairing code", systemImage: "qrcode.viewfinder")
                                .font(.headline).frame(maxWidth: .infinity).padding(.vertical, 6)
                        }.buttonStyle(.borderedProminent).controlSize(.large)
                         .accessibilityIdentifier("scan-dev-code")
                        DisclosureGroup("Paste an invitation instead") {
                            #if RELAY_TEST && targetEnvironment(simulator)
                            Button("Load fixture invitation") { code = ProcessInfo.processInfo.environment["TEST_INVITE"] ?? "" }
                            #endif
                            SecureField("One-time invitation", text: $code)
                                .textInputAutocapitalization(.never).autocorrectionDisabled()
                                .textFieldStyle(.roundedBorder).padding(.vertical)
                                .accessibilityIdentifier("dev-invitation")
                            Button("Pair securely") { pair(code) }
                                .disabled(code.isEmpty).accessibilityIdentifier("pair-dev")
                        }
                    }.disabled(pairing)
                    if pairing { ProgressView("Verifying your Mac…") }
                    if let error { Text(error).foregroundStyle(.red).multilineTextAlignment(.center) }
                    Label("Encrypted on this local network", systemImage: "lock.shield")
                        .foregroundStyle(.secondary).font(.footnote)
                }.frame(maxWidth: 420).padding(24).frame(maxWidth: .infinity)
            }
            .toolbar {
                if upgrade { Button("Cancel") { dismiss() }.disabled(pairing) }
            }
            .interactiveDismissDisabled(pairing)
            .sheet(isPresented: $scanning) {
                NavigationStack {
                    DevScanner { text in
                        scanning = false
                        if let text { pair(text) }
                        else { error = "Camera unavailable. Paste an invitation instead." }
                    }
                    .navigationTitle("Scan your Mac’s code")
                    .navigationBarTitleDisplayMode(.inline)
                    .toolbar { Button("Cancel") { scanning = false } }
                }
            }
        }
    }

    private func pair(_ text: String) {
        guard !pairing else { return }
        pairing = true
        code = ""
        error = nil
        Task {
            defer { pairing = false }
            do {
                try await store.pairEncrypted(text)
                if upgrade { dismiss() }
            }
            catch { self.error = error.localizedDescription }
        }
    }
}

private struct DevScanner: UIViewControllerRepresentable {
    let finish: (String?) -> Void
    func makeCoordinator() -> Coordinator { Coordinator(finish) }
    func makeUIViewController(context: Context) -> DataScannerViewController {
        let controller = DataScannerViewController(recognizedDataTypes: [.barcode(symbologies: [.qr])],
                                                   recognizesMultipleItems: false, isHighlightingEnabled: true)
        controller.delegate = context.coordinator
        Task { @MainActor in
            do { try controller.startScanning() } catch { context.coordinator.complete(nil) }
        }
        return controller
    }
    func updateUIViewController(_ uiViewController: DataScannerViewController, context: Context) {}
    static func dismantleUIViewController(_ controller: DataScannerViewController, coordinator: Coordinator) {
        coordinator.callback = nil
        controller.stopScanning()
    }
    @MainActor final class Coordinator: NSObject, DataScannerViewControllerDelegate {
        var callback: ((String?) -> Void)?
        init(_ finish: @escaping (String?) -> Void) { callback = finish }
        func complete(_ code: String?) {
            let done = callback
            callback = nil
            done?(code)
        }
        func dataScanner(_ scanner: DataScannerViewController, didAdd added: [RecognizedItem], allItems: [RecognizedItem]) {
            for case .barcode(let item) in added {
                if let text = item.payloadStringValue, text.hasPrefix("CBDEV1|") { complete(text) }
            }
        }
        func dataScanner(_ scanner: DataScannerViewController, becameUnavailableWithError error: DataScannerViewController.ScanningUnavailable) {
            complete(nil)
        }
    }
}
#endif
