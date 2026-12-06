import SwiftUI
import ImageIO

/// Displays the 1:1 WAILA tooltip PNG scaled cleanly to fit with zero scrolling,
/// plus Apple visionOS HIG 44pt capsule actions: `Duplicate & Lock`, `Pin 3D`, and `Fly Here`.
struct InspectorCardView: View {
    let result: InspectResult
    let isImmersive: Bool
    var isLockedCopy: Bool = false
    var isLiveAutoUpdate: Bool = true
    var hasExternalCachedImage: Bool = false
    var validationError: String? = nil
    let onFlyHere: () -> Void
    var onDuplicateAndLock: (() -> Void)? = nil
    var onPinCopyIn3D: (() -> Void)? = nil
    var onRetryValidation: (() -> Void)? = nil
    let onDismiss: () -> Void

    @State private var decoded: DecodedTooltip?

    private static let maxTooltipWidth: CGFloat = 436
    private static let maxTooltipHeight: CGFloat = 216

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            if !(hasExternalCachedImage && validationError == nil && result.wailaError == nil) {
                tooltip
                    .padding(10)
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .center)
                    .background(Color.black.opacity(0.32), in: RoundedRectangle(cornerRadius: 18, style: .continuous))
                    .overlay(
                        RoundedRectangle(cornerRadius: 18, style: .continuous)
                            .strokeBorder(Color.white.opacity(0.12), lineWidth: 1.0)
                    )
            } else {
                Spacer(minLength: 0)
            }

            HStack(spacing: 6) {
                HStack(spacing: 4) {
                    if isLockedCopy {
                        Image(systemName: "lock.fill")
                            .font(.caption2.bold())
                            .foregroundStyle(Color.cyan)
                    }
                    Text("\(result.x), \(result.y), \(result.z)")
                        .font(.caption2.monospacedDigit())
                        .foregroundStyle(Color.secondary)
                        .lineLimit(1)
                        .minimumScaleFactor(0.8)
                }

                Spacer(minLength: 4)

                if !isLockedCopy {
                    if let onDuplicateAndLock {
                        Button(action: onDuplicateAndLock) {
                            HStack(spacing: 4) {
                                Image(systemName: "lock.doc.fill")
                                Text(isImmersive ? "Lock" : "Duplicate & Lock")
                                    .font(.caption.bold())
                                    .lineLimit(1)
                                    .fixedSize()
                            }
                            .padding(.horizontal, 8)
                            .frame(minHeight: 44)
                        }
                        .buttonStyle(.borderedProminent)
                        .buttonBorderShape(.capsule)
                        .tint(Color.cyan.opacity(0.85))
                        .contentShape(.hoverEffect, Capsule())
                        .hoverEffect(.highlight)
                        .help("Create an independent copy locked to this block without locking WAILA")
                    }

                    if let onPinCopyIn3D {
                        Button(action: onPinCopyIn3D) {
                            HStack(spacing: 4) {
                                Image(systemName: "mappin.and.ellipse")
                                Text("Pin 3D")
                                    .font(.caption.bold())
                                    .lineLimit(1)
                                    .fixedSize()
                            }
                            .padding(.horizontal, 8)
                            .frame(minHeight: 44)
                        }
                        .buttonStyle(.bordered)
                        .buttonBorderShape(.capsule)
                        .tint(Color.cyan)
                        .contentShape(.hoverEffect, Capsule())
                        .hoverEffect(.highlight)
                        .help("Pin an independent copy in 3D space above this block")
                    }
                }

                if isLockedCopy || isImmersive {
                    Button(action: onFlyHere) {
                        HStack(spacing: 4) {
                            Image(systemName: "location.fill")
                            Text("Teleport")
                                .font(.caption.bold())
                                .lineLimit(1)
                                .fixedSize()
                        }
                        .padding(.horizontal, 9)
                        .frame(minHeight: 44)
                    }
                    .buttonStyle(.borderedProminent)
                    .buttonBorderShape(.capsule)
                    .tint(Color.blue)
                    .contentShape(.hoverEffect, Capsule())
                    .accessibilityLabel("Teleport To Block")
                    .hoverEffect(.highlight)
                    .help("Teleport camera directly to this block")
                }
            }
        }
        .padding(16)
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
        if let validationError {
            invalidElementBanner(reason: validationError)
        } else if let error = result.wailaError {
            VStack(spacing: 10) {
                unavailable(systemImage: "exclamationmark.triangle", text: "WAILA capture failed: \(error)")
                if let onRetryValidation {
                    Button(action: onRetryValidation) {
                        Label("Retry", systemImage: "arrow.clockwise")
                            .font(.caption.bold())
                            .padding(.horizontal, 12)
                            .frame(minHeight: 44)
                    }
                    .buttonStyle(.borderedProminent)
                    .buttonBorderShape(.capsule)
                    .tint(Color.cyan)
                    .contentShape(.hoverEffect, Capsule())
                    .hoverEffect(.highlight)
                }
            }
        } else if result.wailaImage == nil {
            if isLockedCopy {
                lockedFallbackSummary
            } else {
                unavailable(systemImage: nil, text: "Waiting for 1:1 WAILA tooltip…")
            }
        } else if let decoded {
            if let image = decoded.image {
                pixelImage(image)
            } else {
                unavailable(systemImage: "exclamationmark.triangle", text: "WAILA image could not be decoded")
            }
        } else {
            unavailable(systemImage: nil, text: "Loading WAILA tooltip…")
        }
    }

    private var lockedFallbackSummary: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 8) {
                Image(systemName: "cube.transparent")
                    .font(.headline)
                    .foregroundStyle(Color.cyan)
                Text(result.name)
                    .font(.headline)
                    .foregroundStyle(Color.white)
                    .lineLimit(1)
                Spacer(minLength: 4)
                if let onRetryValidation {
                    Button(action: onRetryValidation) {
                        Label("Refresh", systemImage: "arrow.clockwise")
                            .font(.caption.bold())
                            .foregroundStyle(Color.black)
                            .padding(.horizontal, 10)
                            .frame(minHeight: 44)
                    }
                    .buttonStyle(.borderedProminent)
                    .buttonBorderShape(.capsule)
                    .tint(Color.cyan)
                    .contentShape(.hoverEffect, Capsule())
                    .hoverEffect(.highlight)
                }
            }
            if !result.status.isEmpty {
                Text(result.status)
                    .font(.subheadline)
                    .foregroundStyle(Color.white.opacity(0.86))
                    .lineLimit(2)
            }
            if !result.euText.isEmpty {
                Text(result.euText)
                    .font(.caption.monospacedDigit())
                    .foregroundStyle(Color.yellow)
            }
            if !result.progressText.isEmpty {
                Text(result.progressText)
                    .font(.caption.monospacedDigit())
                    .foregroundStyle(Color.green)
            }
            if isLiveAutoUpdate {
                HStack(spacing: 6) {
                    ProgressView()
                        .scaleEffect(0.75)
                    Text("Refreshing live 1:1 WAILA tooltip…")
                        .font(.caption2)
                        .foregroundStyle(Color.secondary)
                }
                .padding(.top, 2)
            } else {
                HStack(spacing: 6) {
                    Image(systemName: "snowflake")
                        .font(.caption2)
                        .foregroundStyle(Color.secondary)
                    Text("Frozen snapshot — tap Refresh to capture")
                        .font(.caption2)
                        .foregroundStyle(Color.secondary)
                }
                .padding(.top, 2)
            }
        }
        .padding(14)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .background(Color.white.opacity(0.06), in: RoundedRectangle(cornerRadius: 16, style: .continuous))
    }

    private func invalidElementBanner(reason: String) -> some View {
        VStack(spacing: 12) {
            HStack(spacing: 10) {
                Image(systemName: "exclamationmark.octagon.fill")
                    .font(.title2)
                    .foregroundStyle(Color.red)
                VStack(alignment: .leading, spacing: 3) {
                    Text("Pinned Block Invalid")
                        .font(.headline)
                        .foregroundStyle(Color.white)
                    Text(reason)
                        .font(.subheadline)
                        .foregroundStyle(Color.orange)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)

            HStack(spacing: 12) {
                if let onRetryValidation {
                    Button(action: onRetryValidation) {
                        HStack(spacing: 6) {
                            Image(systemName: "arrow.clockwise")
                            Text("Retry")
                                .font(.subheadline.bold())
                        }
                        .padding(.horizontal, 16)
                        .frame(minHeight: 44)
                    }
                    .buttonStyle(.borderedProminent)
                    .buttonBorderShape(.capsule)
                    .tint(Color.cyan.opacity(0.85))
                    .contentShape(.hoverEffect, Capsule())
                    .hoverEffect(.highlight)
                }

                Button(role: .destructive, action: onDismiss) {
                    HStack(spacing: 6) {
                        Image(systemName: "trash")
                        Text("Remove")
                            .font(.subheadline.bold())
                    }
                    .padding(.horizontal, 16)
                    .frame(minHeight: 44)
                }
                .buttonStyle(.borderedProminent)
                .buttonBorderShape(.capsule)
                .tint(Color.red.opacity(0.80))
                .contentShape(.hoverEffect, Capsule())
                .hoverEffect(.highlight)
            }
        }
        .padding(16)
        .frame(maxWidth: Self.maxTooltipWidth)
        .background(Color.red.opacity(0.14), in: RoundedRectangle(cornerRadius: 18, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 18, style: .continuous)
                .strokeBorder(Color.red.opacity(0.55), lineWidth: 1.5)
        )
    }

    private func pixelImage(_ image: CGImage) -> some View {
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
                .font(.subheadline)
                .fixedSize(horizontal: false, vertical: true)
        }
        .foregroundStyle(Color.secondary)
        .padding(14)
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
