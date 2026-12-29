import CoreImage
import CoreImage.CIFilterBuiltins
import IrohLib
import SwiftUI

/// Out-of-band identity exchange. No new credential or enrollment capability
/// is created: an Iroh EndpointId is a public key. A private LAN ticket is an
/// optional address hint to support the existing direct-only transport.
struct LightingKnownMini: Equatable {
    let id: String
    let ticket: String
    let requiresRemoteDiscovery: Bool

    @MainActor init?(_ input: String) {
        let value = input.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !value.isEmpty, value.utf8.count <= 4096,
              value.utf8.allSatisfy({ (33...126).contains($0) }) else { return nil }
        let hex = value.lowercased()
        if hex.utf8.count == 64, hex.utf8.allSatisfy({ (48...57).contains($0) || (97...102).contains($0) }),
           let endpointID = try? EndpointId.fromString(s: hex), endpointID.description == hex,
           let ticket = try? EndpointTicket.fromAddr(addr: EndpointAddr(id: endpointID, relayUrl: nil, addresses: [])) {
            id = hex
            self.ticket = ticket.description
            requiresRemoteDiscovery = true
        } else if let address = try? LightingPeer.pairingAddress(value) {
            // An optional trusted operator-provided direct LAN ticket uses
            // precisely the same authenticated endpoint ID.
            id = address.id().description
            ticket = value
            requiresRemoteDiscovery = false
        } else {
            return nil
        }
    }
}

enum LightingPublicQR {
    @MainActor static func image(_ publicID: String) -> UIImage? {
        guard let key = LightingKnownMini(publicID), key.id == publicID else { return nil }
        let filter = CIFilter.qrCodeGenerator()
        filter.message = Data(publicID.utf8)
        filter.correctionLevel = "M"
        guard let output = filter.outputImage,
              let raster = CIContext().createCGImage(output, from: output.extent) else { return nil }
        // Add a proper four-module white quiet zone and render whole pixels.
        let scale = 8
        let margin = 4 * scale
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        format.opaque = true
        let size = CGSize(width: raster.width * scale + 2 * margin, height: raster.height * scale + 2 * margin)
        return UIGraphicsImageRenderer(size: size, format: format).image { context in
            UIColor.white.setFill()
            context.fill(CGRect(origin: .zero, size: size))
            context.cgContext.interpolationQuality = .none
            UIImage(cgImage: raster).draw(in: CGRect(x: margin, y: margin,
                                                    width: raster.width * scale, height: raster.height * scale))
        }
    }
}

struct LightingKeySetup: View {
    let store: LightingStore
    let owner: UUID?
    @State private var miniInput = ""
    @FocusState private var editing: Bool
    @Environment(\.dismiss) private var dismiss

    private var mini: LightingKnownMini? {
        guard let value = LightingKnownMini(miniInput), value.id != store.phoneID else { return nil }
        return value
    }

    var body: some View {
        Form {
            Section {
                VStack(spacing: 14) {
                    Text("Send your iPhone’s public key to the Mini owner. They must approve this exact key using the updated Mini service.")
                        .font(.subheadline)
                        .frame(maxWidth: .infinity, alignment: .leading)
                    if let image = LightingPublicQR.image(store.phoneID) {
                        let qr = Image(uiImage: image)
                        qr.interpolation(.none)
                            .resizable().scaledToFit()
                            .frame(width: 180, height: 180)
                            .accessibilityLabel("QR code of this iPhone’s public key")
                        ShareLink(item: qr, preview: SharePreview("iPhone public key", image: qr)) {
                            Label("Share QR", systemImage: "square.and.arrow.up")
                        }
                    }
                    Text(store.phoneID)
                        .font(.system(.footnote, design: .monospaced))
                        .foregroundStyle(.secondary)
                        .textSelection(.enabled)
                        .accessibilityIdentifier("lighting.phonePublicKey")
                }
                ShareLink(item: store.phoneID) {
                    Label("Share public key as text", systemImage: "square.and.arrow.up")
                }
            } header: {
                Text("1 · Share this iPhone’s key")
            } footer: {
                Text("This is a public identifier, not a password. It identifies this iPhone and current Muffly account.")
            }
            Section {
                TextField("Paste Mini public key or ticket", text: $miniInput, axis: .vertical)
                    .font(.system(.footnote, design: .monospaced))
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                    .keyboardType(.asciiCapable)
                    .focused($editing)
                    .disabled(store.busy)
                    .accessibilityIdentifier("lighting.miniPublicKey")
                    .onChange(of: miniInput) {
                        store.clearKeyConnectionError()
                        if mini != nil { editing = false }
                    }
                if let mini {
                    if !mini.requiresRemoteDiscovery {
                        // A LAN ticket is encoded; show its public ID for verification.
                        Text(mini.id)
                            .font(.system(.footnote, design: .monospaced))
                            .foregroundStyle(.secondary)
                            .textSelection(.enabled)
                    }
                    if mini.requiresRemoteDiscovery {
                        Text("Remote access requires the Mini owner to enable it on the updated service. " + LightingPeer.remoteDisclosure)
                            .font(.footnote)
                            .foregroundStyle(.secondary)
                    }
                    Button {
                        editing = false
                        store.connectApprovedMini(mini, owner: owner, allowRemote: mini.requiresRemoteDiscovery)
                    } label: {
                        if store.busy { ProgressView("Verifying Mini…") }
                        else { Text(mini.requiresRemoteDiscovery ? "Enable remote access and connect" : "Connect to verified key") }
                    }
                    .disabled(store.busy)
                } else if !miniInput.isEmpty {
                    Text("Use the Mini owner’s 64-character public key or private LAN ticket, not your own iPhone key.")
                        .font(.footnote)
                        .foregroundStyle(.orange)
                }
                if let failure = store.keyConnectionFailure {
                    Text(failure).font(.subheadline).foregroundStyle(.orange)
                }
            } header: {
                Text("2 · Connect after approval")
            } footer: {
                Text("Get the Mini key directly from its owner over a trusted channel. Check it belongs to the Mini you intend to control. Muffly saves it only after the Mini authenticates and accepts your iPhone.")
            }
        }
        .navigationTitle("Connect with keys")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            if store.keyConnectionPending {
                ToolbarItem(placement: .topBarTrailing) {
                    Button("Cancel") { store.cancelKeyConnection(owner: owner) }
                        .accessibilityLabel("Cancel connection")
                }
            }
        }
        .scrollDismissesKeyboard(.interactively)
        .onChange(of: store.miniID) { if store.miniID != nil { dismiss() } }
        .onDisappear { store.cancelKeyConnection(owner: owner) }
    }
}
