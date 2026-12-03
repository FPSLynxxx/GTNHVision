import SwiftUI
import ImageIO

/// Shows the actual WAILA tooltip image captured by the Minecraft client, pixel for pixel,
/// hosted inside `SpatialWindowChrome` (which dynamically scales this entire view as you resize).
struct InspectorCardView: View {
    let result: InspectResult
    let isImmersive: Bool
    var isPinnedCopy: Bool = false
    let onFlyHere: () -> Void
    var onPinCopyIn3D: (() -> Void)? = nil
    let onDismiss: () -> Void

    /// Decoded tooltip, keyed by the base64 payload it came from so decoding only runs when the payload changes.
    @State private var decoded: DecodedTooltip?

    private static let maxTooltipWidth: CGFloat = 392
    private static let maxTooltipHeight: CGFloat = 212

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            tooltip
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .center)

            // Viewer actions stay outside the WAILA tooltip PNG, never drawn into it.
            HStack(spacing: 10) {
                Text("\(result.x), \(result.y), \(result.z)")
                    .font(.caption.monospacedDigit())
                    .foregroundStyle(Color.secondary)
                Spacer(minLength: 0)
                if !isPinnedCopy, let onPinCopyIn3D {
                    Button(action: onPinCopyIn3D) {
                        HStack(spacing: 4) {
                            Image(systemName: "mappin.and.ellipse")
                            Text("Pin 3D")
                                .font(.caption.bold())
                        }
                        .padding(.horizontal, 9)
                        .frame(minHeight: 34)
                    }
                    .buttonStyle(.bordered)
                    .tint(Color.cyan)
                    .hoverEffect(.highlight)
                    .help("Pin an independent 3D copy above this block")
                }
                if isImmersive {
                    Button(action: onFlyHere) {
                        HStack(spacing: 5) {
                            Image(systemName: "scope")
                            Text("Fly Here")
                                .font(.caption.bold())
                        }
                        .padding(.horizontal, 10)
                        .frame(minHeight: 34)
                    }
                    .buttonStyle(.borderedProminent)
                    .tint(Color.cyan)
                    .accessibilityLabel("Fly Here (1:1)")
                    .hoverEffect(.highlight)
                }
            }
        }
        .padding(14)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .task(id: result.wailaImage) {
            guard let base64 = result.wailaImage else {
                decoded = nil
                return
            }
            if decoded?.source == base64 { return }
            let image = await Task.detached(priority: .userInitiated) {
                DecodedTooltip.decodePNG(base64: base64)
            }.value
            guard !Task.isCancelled else { return }
            decoded = DecodedTooltip(source: base64, image: image)
        }
    }

    @ViewBuilder
    private var tooltip: some View {
        if let error = result.wailaError {
            unavailable(systemImage: "exclamationmark.triangle", text: "WAILA capture failed: \(error)")
        } else if result.wailaImage == nil {
            unavailable(systemImage: nil, text: "Waiting for 1:1 WAILA tooltip…")
        } else if let decoded {
            // While a changed payload decodes, keep the previous frame instead of flashing a placeholder.
            if let image = decoded.image {
                pixelImage(image)
            } else {
                unavailable(systemImage: "exclamationmark.triangle", text: "WAILA image could not be decoded")
            }
        } else {
            unavailable(systemImage: nil, text: "Loading WAILA tooltip…")
        }
    }

    private func pixelImage(_ image: CGImage) -> some View {
        // Scale cleanly to fit the inspector container with zero scrolling and crisp nearest-neighbor pixels
        Image(decorative: image, scale: 1)
            .resizable()
            .interpolation(.none)
            .antialiased(false)
            .aspectRatio(contentMode: .fit)
            .frame(maxWidth: Self.maxTooltipWidth, maxHeight: Self.maxTooltipHeight, alignment: .center)
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(result.name)
            .accessibilityAddTraits(.isImage)
    }

    private func unavailable(systemImage: String?, text: String) -> some View {
        HStack(spacing: 10) {
            if let systemImage {
                Image(systemName: systemImage)
            } else {
                ProgressView()
            }
            Text(text)
                .font(.caption)
                .fixedSize(horizontal: false, vertical: true)
        }
        .foregroundStyle(Color.secondary)
        .padding(12)
        .frame(maxWidth: Self.maxTooltipWidth, alignment: .leading)
        .accessibilityElement(children: .combine)
        .accessibilityLabel("\(result.name). \(text)")
    }
}

private struct DecodedTooltip {
    let source: String
    let image: CGImage?

    static func decodePNG(base64: String) -> CGImage? {
        guard let data = Data(base64Encoded: base64),
              let source = CGImageSourceCreateWithData(data as CFData, nil) else { return nil }
        let options = [kCGImageSourceShouldCacheImmediately: true] as CFDictionary
        return CGImageSourceCreateImageAtIndex(source, 0, options)
    }
}
