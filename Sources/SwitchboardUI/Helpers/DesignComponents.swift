import Foundation
import SwitchboardCore
import SwiftUI

/// Small colored dot with optional subtle pulse ring for engine & router live status.
public struct StatusDot: View {
    public let color: Color
    public let size: CGFloat

    public init(color: Color, size: CGFloat = 8) {
        self.color = color
        self.size = size
    }

    public var body: some View {
        Circle()
            .fill(color)
            .frame(width: size, height: size)
            .overlay(
                Circle()
                    .stroke(color.opacity(0.35), lineWidth: 2)
            )
    }
}

/// Compact pill badge used for formats, status labels, tiers, and safety flags.
public struct PillBadge: View {
    public let text: String
    public let color: Color
    public let icon: String?

    public init(_ text: String, color: Color = .accentColor, icon: String? = nil) {
        self.text = text
        self.color = color
        self.icon = icon
    }

    public var body: some View {
        HStack(spacing: 4) {
            if let icon {
                Image(systemName: icon)
                    .font(.caption2)
            }
            Text(text)
                .font(.caption2.weight(.semibold))
        }
        .padding(.horizontal, 7)
        .padding(.vertical, 3)
        .foregroundStyle(color)
        .background(color.opacity(0.14), in: Capsule())
    }
}

/// Reusable card container using native macOS visual materials and subtle borders.
public struct SurfaceCard<Content: View>: View {
    private let padding: CGFloat
    private let content: () -> Content

    public init(padding: CGFloat = 14, @ViewBuilder content: @escaping () -> Content) {
        self.padding = padding
        self.content = content
    }

    public var body: some View {
        content()
            .padding(padding)
            .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: 12, style: .continuous)
                    .stroke(Color.primary.opacity(0.08), lineWidth: 1)
            )
    }
}

/// Compact gauge tile for telemetry strips (Memory, Swap, GPU %, SoC Thermal).
public struct TelemetryMetricTile: View {
    public let title: String
    public let value: String
    public let subtitle: String
    public let icon: String
    public let tint: Color
    public let progress: Double?

    public init(
        title: String,
        value: String,
        subtitle: String,
        icon: String,
        tint: Color,
        progress: Double? = nil
    ) {
        self.title = title
        self.value = value
        self.subtitle = subtitle
        self.icon = icon
        self.tint = tint
        self.progress = progress
    }

    public var body: some View {
        SurfaceCard(padding: 12) {
            VStack(alignment: .leading, spacing: 6) {
                HStack {
                    Label(title, systemImage: icon)
                        .font(.caption.weight(.medium))
                        .foregroundStyle(.secondary)
                    Spacer()
                    StatusDot(color: tint, size: 7)
                }
                Text(value)
                    .font(.title3.weight(.semibold).monospacedDigit())
                    .lineLimit(1)
                if let progress {
                    ProgressView(value: min(max(progress, 0), 1))
                        .tint(tint)
                        .controlSize(.small)
                }
                Text(subtitle)
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }
        }
    }
}

/// Stacked unified memory pressure bar showing used, wired, compressed, and available RAM.
public struct MemoryPressureBar: View {
    public let metrics: SystemMetrics

    public init(metrics: SystemMetrics) {
        self.metrics = metrics
    }

    public var body: some View {
        let color = SwitchboardFormatters.pressureColor(metrics.memoryPressure)
        VStack(alignment: .leading, spacing: 4) {
            HStack {
                Text("Unified Memory")
                    .font(.caption.weight(.medium))
                    .foregroundStyle(.secondary)
                Spacer()
                Text("\(SwitchboardFormatters.formatBytes(metrics.usedMemoryBytes)) / \(SwitchboardFormatters.formatBytes(metrics.totalMemoryBytes))")
                    .font(.caption.weight(.semibold).monospacedDigit())
                PillBadge(
                    SwitchboardFormatters.pressureLabel(metrics.memoryPressure),
                    color: color
                )
            }
            GeometryReader { geo in
                let total = max(Double(metrics.totalMemoryBytes), 1)
                let usedFraction = min(max(Double(metrics.usedMemoryBytes) / total, 0), 1)
                let wiredFraction = min(max(Double(metrics.wiredMemoryBytes) / total, 0), usedFraction)
                ZStack(alignment: .leading) {
                    Capsule()
                        .fill(Color.primary.opacity(0.08))
                    Capsule()
                        .fill(color.opacity(0.65))
                        .frame(width: geo.size.width * usedFraction)
                    Capsule()
                        .fill(color)
                        .frame(width: geo.size.width * wiredFraction)
                }
            }
            .frame(height: 8)
            HStack(spacing: 12) {
                Text("Available: \(SwitchboardFormatters.formatBytes(metrics.availableMemoryBytes))")
                Text("Wired: \(SwitchboardFormatters.formatBytes(metrics.wiredMemoryBytes))")
                if metrics.compressedMemoryBytes > 0 {
                    Text("Compressed: \(SwitchboardFormatters.formatBytes(metrics.compressedMemoryBytes))")
                }
            }
            .font(.caption2)
            .foregroundStyle(.secondary)
        }
    }
}

/// Monospaced code snippet box with a one-click Copy button.
public struct CopyableCodeBox: View {
    public let title: String
    public let code: String
    public let onCopied: (() -> Void)?

    public init(title: String, code: String, onCopied: (() -> Void)? = nil) {
        self.title = title
        self.code = code
        self.onCopied = onCopied
    }

    public var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                Text(title)
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.secondary)
                Spacer()
                Button {
                    SwitchboardFormatters.copyToPasteboard(code)
                    onCopied?()
                } label: {
                    Label("Copy", systemImage: "doc.on.doc")
                        .font(.caption)
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
            }
            ScrollView(.horizontal, showsIndicators: false) {
                Text(code)
                    .font(.system(.caption, design: .monospaced))
                    .textSelection(.enabled)
                    .padding(10)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
            .background(Color.black.opacity(0.06), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
        }
    }
}

/// Section header with title, subtitle, and optional trailing controls.
public struct SectionHeader<Trailing: View>: View {
    private let title: String
    private let subtitle: String?
    private let trailing: () -> Trailing

    public init(
        _ title: String,
        subtitle: String? = nil,
        @ViewBuilder trailing: @escaping () -> Trailing
    ) {
        self.title = title
        self.subtitle = subtitle
        self.trailing = trailing
    }

    public var body: some View {
        HStack(alignment: .firstTextBaseline) {
            VStack(alignment: .leading, spacing: 2) {
                Text(title)
                    .font(.title2.weight(.bold))
                if let subtitle {
                    Text(subtitle)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }
            Spacer()
            trailing()
        }
    }
}

public extension SectionHeader where Trailing == EmptyView {
    init(_ title: String, subtitle: String? = nil) {
        self.init(title, subtitle: subtitle) { EmptyView() }
    }
}
