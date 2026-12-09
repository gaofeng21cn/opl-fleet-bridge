#if os(macOS)
import AppKit
import CoreImage.CIFilterBuiltins
import SwiftUI

struct QRCodeCardView: View {
    let pairing: HostPairingPayload
    let secondsRemaining: Int
    let copied: Bool
    let onCopy: () -> Void
    let onRefresh: () -> Void
    let onClose: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Label("用 OPL Link 客户端扫码连接", systemImage: "qrcode")
                    .font(.subheadline.weight(.semibold))
                Spacer()
                Text("\(secondsRemaining)s")
                    .font(.caption.monospacedDigit())
                    .foregroundStyle(.secondary)
                    .padding(.horizontal, 6)
                    .padding(.vertical, 2)
                    .background(.quaternary, in: Capsule())
            }

            HStack(alignment: .center, spacing: 12) {
                if let qrImage = Self.makeQRCode(for: pairing.pairingURL) {
                    Image(nsImage: qrImage)
                        .interpolation(.none)
                        .resizable()
                        .scaledToFit()
                        .frame(width: 112, height: 112)
                        .padding(8)
                        .background(Color.white, in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                }

                VStack(alignment: .leading, spacing: 6) {
                    if let fingerprint = pairing.hostFingerprint, !fingerprint.isEmpty {
                        Text("核对设备指纹")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                        Text(fingerprint)
                            .font(.system(.caption, design: .monospaced).weight(.semibold))
                            .textSelection(.enabled)
                    }
                    Text("单次有效，扫完自动建立端到端加密通道。")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)

                    HStack(spacing: 6) {
                        Button(copied ? "已复制" : "复制链接", action: onCopy)
                            .buttonStyle(.borderedProminent)
                            .controlSize(.small)
                        Button("刷新", action: onRefresh)
                            .buttonStyle(.bordered)
                            .controlSize(.small)
                        Button("收起", action: onClose)
                            .buttonStyle(.borderless)
                            .controlSize(.small)
                    }
                    .padding(.top, 2)
                }
            }
        }
        .padding(10)
        .background(.quaternary.opacity(0.45), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
    }

    private static func makeQRCode(for text: String) -> NSImage? {
        let filter = CIFilter.qrCodeGenerator()
        filter.message = Data(text.utf8)
        filter.correctionLevel = "M"
        guard let outputImage = filter.outputImage else { return nil }
        let rep = NSCIImageRep(ciImage: outputImage.transformed(by: CGAffineTransform(scaleX: 6, y: 6)))
        let nsImage = NSImage(size: rep.size)
        nsImage.addRepresentation(rep)
        return nsImage
    }
}
#endif
