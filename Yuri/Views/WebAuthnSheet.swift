import SwiftUI
import CoreImage.CIFilterBuiltins

/// The passkey sheet: pick a phone or a security key, then follow the prompts.
struct WebAuthnSheet: View {
    var leadingInset: CGFloat = 0
    @Environment(BrowserStore.self) private var store

    var body: some View {
        let coordinator = store.webAuthn
        // Only in the window of the page that asked (other windows share the coordinator).
        if coordinator.presents(in: store.window) {
            content(coordinator)
        }
    }

    private func content(_ coordinator: WebAuthnCoordinator) -> some View {
        ZStack(alignment: .top) {
            Color.black.opacity(0.25)
                .ignoresSafeArea()
                .contentShape(.rect)
                .onTapGesture { coordinator.cancelByUser() }

            if let session = coordinator.session {
                panel(session: session, coordinator: coordinator)
                    .frame(width: 400)
                    .padding(.top, 110)
                    .frame(maxWidth: .infinity)
                    .padding(.leading, leadingInset)
            }
        }
    }

    private func panel(session: WebAuthnCoordinator.Session, coordinator: WebAuthnCoordinator) -> some View {
        VStack(alignment: .leading, spacing: 16) {
            HStack(spacing: 10) {
                Image(systemName: "person.badge.key.fill")
                    .font(.system(size: 20))
                    .foregroundStyle(.secondary)
                VStack(alignment: .leading, spacing: 2) {
                    Text(session.request.isCreate ? "Create a passkey" : "Sign in with a passkey")
                        .font(.system(size: 15, weight: .semibold))
                    Text(session.request.rpID)
                        .font(.system(size: 12))
                        .foregroundStyle(.secondary)
                }
            }

            switch session.stage {
            case .choose:
                VStack(spacing: 8) {
                    ChoiceButton(symbol: "iphone.radiowaves.left.and.right", title: "iPhone, iPad, or Android device",
                                 detail: "Scan a QR code with your phone") { coordinator.usePhone() }
                    ChoiceButton(symbol: "key.horizontal.fill", title: "Security key",
                                 detail: "Use a USB key such as a YubiKey") { coordinator.useSecurityKey() }
                }
            case .phone(let qr, let status):
                VStack(spacing: 12) {
                    if let qr, let image = QRCode.image(for: qr) {
                        Image(nsImage: image)
                            .interpolation(.none)
                            .resizable()
                            .frame(width: 200, height: 200)
                            .padding(10)
                            .background(.white, in: .rect(cornerRadius: 12, style: .continuous))
                    } else {
                        ProgressView().frame(height: 220)
                    }
                    Text(status)
                        .font(.system(size: 12))
                        .foregroundStyle(.secondary)
                        .multilineTextAlignment(.center)
                    Text("Bluetooth must be on, on both this Mac and your phone.")
                        .font(.system(size: 11))
                        .foregroundStyle(.tertiary)
                }
                .frame(maxWidth: .infinity)
            case .securityKey(let status):
                HStack(spacing: 12) {
                    ProgressView().controlSize(.small)
                    Text(status).font(.system(size: 13))
                }
            case .pin(let message):
                PINEntry(message: message) { coordinator.submitPIN($0) }
            case .failed(let message):
                Text(message)
                    .font(.system(size: 13))
                    .foregroundStyle(.red)
                    .fixedSize(horizontal: false, vertical: true)
            }

            HStack {
                if session.stage != .choose {
                    Button("Back") { coordinator.backToChoices() }
                }
                Spacer()
                Button("Cancel") { coordinator.cancelByUser() }
                    .keyboardShortcut(.cancelAction)
            }
        }
        .padding(20)
        .background(.thickMaterial, in: .rect(cornerRadius: 20, style: .continuous))
        .shadow(color: .black.opacity(0.28), radius: 30, y: 14)
    }
}

private struct ChoiceButton: View {
    let symbol: String
    let title: String
    let detail: String
    let action: () -> Void
    @State private var isHovering = false

    var body: some View {
        Button(action: action) {
            HStack(spacing: 12) {
                Image(systemName: symbol)
                    .font(.system(size: 18))
                    .frame(width: 28)
                VStack(alignment: .leading, spacing: 2) {
                    Text(title).font(.system(size: 13, weight: .medium))
                    Text(detail).font(.system(size: 11)).foregroundStyle(.secondary)
                }
                Spacer()
                Image(systemName: "chevron.right")
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(.tertiary)
            }
            .padding(12)
            .background(.primary.opacity(isHovering ? 0.08 : 0.04), in: .rect(cornerRadius: 12, style: .continuous))
            .contentShape(.rect)
        }
        .buttonStyle(.plain)
        .onHover { isHovering = $0 }
    }
}

private struct PINEntry: View {
    let message: String
    let submit: (String?) -> Void
    @State private var pin = ""

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(message).font(.system(size: 13))
            SecureField("Security key PIN", text: $pin)
                .textFieldStyle(.roundedBorder)
                // Same rule as the button: a PIN that can't be right would use up one of the
                // key's few retries.
                .onSubmit { if pin.count >= 4 { submit(pin) } }
            HStack {
                Spacer()
                Button("Continue") { submit(pin) }
                    .keyboardShortcut(.defaultAction)
                    .disabled(pin.count < 4)
            }
        }
    }
}

enum QRCode {
    static func image(for text: String) -> NSImage? {
        let filter = CIFilter.qrCodeGenerator()
        filter.message = Data(text.utf8)
        filter.correctionLevel = "M"
        guard let output = filter.outputImage?.transformed(by: CGAffineTransform(scaleX: 8, y: 8)) else { return nil }
        let rep = NSCIImageRep(ciImage: output)
        let image = NSImage(size: rep.size)
        image.addRepresentation(rep)
        return image
    }
}
