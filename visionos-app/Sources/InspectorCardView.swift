import SwiftUI
import ImageIO

/// Displays the 1:1 WAILA tooltip PNG scaled cleanly to fit with zero scrolling,
/// plus Apple visionOS HIG 44pt capsule actions: `Duplicate & Lock` and `Teleport`.
struct InspectorCardView: View {
    let result: InspectResult
    let isImmersive: Bool
    var isLockedCopy: Bool = false
    var isLiveAutoUpdate: Bool = true
    var hasExternalCachedImage: Bool = false
    var validationError: String? = nil
    let onFlyHere: () -> Void
    var onDuplicateAndLock: (() -> Void)? = nil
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
                            .allowsHitTesting(false)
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
            if result.headlessNative == true {
                headlessNativeCard
            } else if isLockedCopy {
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

    /// Phase 4 Pure Server-Side Mode vector WAILA card (Apple visionOS HIG Liquid Glass, zero client PNG required).
    private var headlessNativeCard: some View {
        let cleanName = Self.stripMinecraftCodes(result.name)
        let cleanMod = Self.stripMinecraftCodes(result.mod)
        let cleanStatus = Self.stripMinecraftCodes(result.status)
        let cleanProgressText = Self.stripMinecraftCodes(result.progressText)
        let cleanEuText = Self.stripMinecraftCodes(result.euText)
        let statusTint = Self.resolveStatusColor(hex: result.statusColor, status: cleanStatus)
        let hasProgress = result.progress > 0 || !cleanProgressText.isEmpty
        let clampedProg = min(max(Double(result.progress), 0.0), 1.0)
        let visibleLines = Array(
            result.lines
                .map(Self.stripMinecraftCodes)
                .filter { !$0.isEmpty }
                .prefix(4)
        )
        let visibleItems = Array(
            result.items
                .map(Self.stripMinecraftCodes)
                .filter { !$0.isEmpty }
                .prefix(3)
        )

        return VStack(alignment: .leading, spacing: 7) {
            // 1. Header row: category SF Symbol, bold name, mod capsule badge, and colored status pill
            HStack(spacing: 7) {
                Image(systemName: Self.categorySystemImage(category: result.category, mod: cleanMod, name: cleanName))
                    .font(.subheadline.weight(.bold))
                    .foregroundStyle(Color.cyan)
                    .frame(width: 22, height: 22)
                    .background(Color.cyan.opacity(0.16), in: RoundedRectangle(cornerRadius: 6, style: .continuous))

                Text(cleanName.isEmpty ? "Unknown Block" : cleanName)
                    .font(.subheadline.weight(.bold))
                    .foregroundStyle(Color.white)
                    .lineLimit(1)
                    .minimumScaleFactor(0.80)

                if !cleanMod.isEmpty {
                    Text(cleanMod)
                        .font(.caption2.weight(.semibold))
                        .foregroundStyle(Color.cyan)
                        .lineLimit(1)
                        .padding(.horizontal, 7)
                        .padding(.vertical, 2)
                        .background(Color.cyan.opacity(0.15), in: Capsule())
                        .overlay(
                            Capsule()
                                .strokeBorder(Color.cyan.opacity(0.32), lineWidth: 0.8)
                        )
                }

                Spacer(minLength: 4)

                if !cleanStatus.isEmpty {
                    HStack(spacing: 4) {
                        Circle()
                            .fill(statusTint)
                            .frame(width: 6, height: 6)
                        Text(cleanStatus)
                            .font(.caption2.weight(.bold))
                            .foregroundStyle(Color.white)
                            .lineLimit(1)
                    }
                    .padding(.horizontal, 8)
                    .padding(.vertical, 3)
                    .background(statusTint.opacity(0.22), in: Capsule())
                    .overlay(
                        Capsule()
                            .strokeBorder(statusTint.opacity(0.55), lineWidth: 0.9)
                    )
                }
            }

            // 2. Optional live progress bar + yellow monospaced EU/t badge
            if hasProgress || !cleanEuText.isEmpty {
                HStack(spacing: 8) {
                    if hasProgress {
                        HStack(spacing: 6) {
                            GeometryReader { geo in
                                ZStack(alignment: .leading) {
                                    Capsule()
                                        .fill(Color.white.opacity(0.14))
                                    Capsule()
                                        .fill(Color.green)
                                        .frame(width: clampedProg <= 0.001 ? 0 : max(6, geo.size.width * CGFloat(clampedProg)))
                                }
                            }
                            .frame(height: 8)

                            let labelText = cleanProgressText.isEmpty
                                ? "\(Int((clampedProg * 100.0).rounded()))%"
                                : cleanProgressText
                            Text(labelText)
                                .font(.caption2.monospacedDigit().weight(.bold))
                                .foregroundStyle(Color.green)
                                .lineLimit(1)
                                .fixedSize()
                        }
                    } else {
                        Spacer(minLength: 0)
                    }

                    if !cleanEuText.isEmpty {
                        HStack(spacing: 4) {
                            Image(systemName: "bolt.fill")
                                .font(.caption2.weight(.bold))
                            Text(cleanEuText)
                                .font(.caption2.monospacedDigit().weight(.bold))
                                .lineLimit(1)
                                .fixedSize()
                        }
                        .foregroundStyle(Color.yellow)
                        .padding(.horizontal, 8)
                        .padding(.vertical, 3)
                        .background(Color.yellow.opacity(0.16), in: Capsule())
                        .overlay(
                            Capsule()
                                .strokeBorder(Color.yellow.opacity(0.38), lineWidth: 0.8)
                        )
                    }
                }
            }

            // 3. Up to 4 high-contrast metadata lines
            if !visibleLines.isEmpty {
                VStack(alignment: .leading, spacing: 3) {
                    ForEach(Array(visibleLines.enumerated()), id: \.offset) { _, line in
                        Text(line)
                            .font(.caption.monospacedDigit())
                            .foregroundStyle(Color.white.opacity(0.88))
                            .lineLimit(1)
                            .truncationMode(.tail)
                    }
                }
            }

            // 4. Top item / contents chips
            if !visibleItems.isEmpty {
                HStack(spacing: 6) {
                    ForEach(Array(visibleItems.enumerated()), id: \.offset) { _, item in
                        HStack(spacing: 4) {
                            Image(systemName: "cube.box.fill")
                                .font(.system(size: 9, weight: .bold))
                                .foregroundStyle(Color.cyan)
                            Text(item)
                                .font(.caption2.monospacedDigit().weight(.semibold))
                                .foregroundStyle(Color.white.opacity(0.92))
                                .lineLimit(1)
                        }
                        .padding(.horizontal, 7)
                        .padding(.vertical, 3)
                        .background(Color.white.opacity(0.10), in: Capsule())
                    }
                }
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 9)
        .frame(maxWidth: Self.maxTooltipWidth, maxHeight: Self.maxTooltipHeight, alignment: .topLeading)
        .background(Color.white.opacity(0.05), in: RoundedRectangle(cornerRadius: 14, style: .continuous))
        .accessibilityElement(children: .combine)
    }

    static func stripMinecraftCodes(_ raw: String) -> String {
        guard raw.contains("§") else {
            return raw.trimmingCharacters(in: .whitespacesAndNewlines)
        }
        var out = String()
        out.reserveCapacity(raw.count)
        var skipNext = false
        for ch in raw {
            if skipNext {
                skipNext = false
                continue
            }
            if ch == "§" {
                skipNext = true
                continue
            }
            out.append(ch)
        }
        return out.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    static func categorySystemImage(category: String, mod: String, name: String) -> String {
        let key = "\(category) \(mod) \(name)".lowercased()
        if key.contains("power") || key.contains("energy") || key.contains("battery") || key.contains("lsc") || key.contains("cable") {
            return "bolt.fill"
        }
        if key.contains("fluid") || key.contains("tank") || key.contains("drum") || key.contains("pipe") {
            return "drop.fill"
        }
        if key.contains("ae2") || key.contains("applied") || key.contains("me ") {
            return "cpu.fill"
        }
        if key.contains("crop") || key.contains("plant") || key.contains("seed") {
            return "leaf.fill"
        }
        if key.contains("thaum") || key.contains("essentia") || key.contains("jar") || key.contains("botania") || key.contains("mana") {
            return "sparkles"
        }
        if key.contains("drawer") || key.contains("chest") || key.contains("barrel") || key.contains("storage") {
            return "shippingbox.fill"
        }
        if key.contains("machine") || key.contains("multiblock") || key.contains("gregtech") || key.contains("furnace") {
            return "gearshape.2.fill"
        }
        return "cube.fill"
    }

    static func resolveStatusColor(hex: String, status: String) -> Color {
        var cleaned = hex.trimmingCharacters(in: .whitespacesAndNewlines)
        if cleaned.hasPrefix("#") {
            cleaned.removeFirst()
        }
        if cleaned.count == 6, let val = UInt32(cleaned, radix: 16) {
            let r = Double((val >> 16) & 0xFF) / 255.0
            let g = Double((val >> 8) & 0xFF) / 255.0
            let b = Double(val & 0xFF) / 255.0
            return Color(.sRGB, red: r, green: g, blue: b, opacity: 1.0)
        }
        switch cleaned.lowercased() {
        case "green", "emerald": return Color.green
        case "red": return Color.red
        case "orange", "amber": return Color.orange
        case "yellow": return Color.yellow
        case "cyan": return Color.cyan
        case "blue": return Color.blue
        case "purple": return Color.purple
        case "gray", "grey", "secondary": return Color.secondary
        default: break
        }
        let low = status.lowercased()
        if low.contains("fault") || low.contains("fail") || low.contains("error") || low.contains("loss") || low.contains("incomplete") {
            return Color.red
        }
        if low.contains("maint") || low.contains("warn") || low.contains("low") {
            return Color.orange
        }
        if low.contains("run") || low.contains("active") || low.contains("ok") || low.contains("charg") {
            return Color.green
        }
        return Color.cyan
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
