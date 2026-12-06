import AppKit
import SwiftUI

/// Central design tokens.
enum Theme {
    static let upload = Color.orange
    static let download = Color.blue
    static let latency = Color.teal
    static let loss = Color.red
    static let warning = Color.orange
    static let success = Color.green

    static let cornerRadius: CGFloat = 12
    static let spacing: CGFloat = 16
    static let contentPadding: CGFloat = 20

    static func color(for series: ThroughputSeries) -> Color {
        series == .upload ? upload : download
    }

    /// Distinct colors for comparing several measurements.
    static let comparePalette: [Color] = [.blue, .orange, .green, .purple, .pink, .teal, .brown, .indigo, .mint, .red]
}

// MARK: - Card

struct CardModifier: ViewModifier {
    var padding: CGFloat = Theme.spacing

    func body(content: Content) -> some View {
        content
            .padding(padding)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(
                RoundedRectangle(cornerRadius: Theme.cornerRadius, style: .continuous)
                    .fill(Color(nsColor: .controlBackgroundColor))
            )
            .overlay(
                RoundedRectangle(cornerRadius: Theme.cornerRadius, style: .continuous)
                    .strokeBorder(Color(nsColor: .separatorColor).opacity(0.6), lineWidth: 0.5)
            )
            .shadow(color: .black.opacity(0.04), radius: 2, y: 1)
    }
}

extension View {
    func card(padding: CGFloat = Theme.spacing) -> some View {
        modifier(CardModifier(padding: padding))
    }
}

/// Card with a title row.
struct Card<Content: View, Accessory: View>: View {
    var title: String
    var symbol: String?
    @ViewBuilder var accessory: () -> Accessory
    @ViewBuilder var content: () -> Content

    init(_ title: String, symbol: String? = nil, @ViewBuilder accessory: @escaping () -> Accessory = { EmptyView() }, @ViewBuilder content: @escaping () -> Content) {
        self.title = title
        self.symbol = symbol
        self.accessory = accessory
        self.content = content
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 8) {
                if let symbol {
                    Image(systemName: symbol)
                        .foregroundStyle(.secondary)
                        .imageScale(.medium)
                }
                Text(title)
                    .font(.headline)
                Spacer(minLength: 0)
                accessory()
            }
            content()
        }
        .card()
    }
}

// MARK: - Metric tile

struct MetricTile: View {
    var title: String
    var value: String
    var unit: String?
    var symbol: String?
    var tint: Color = .primary
    var footnote: String?
    var isPlaceholder = false

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 5) {
                if let symbol {
                    Image(systemName: symbol)
                        .foregroundStyle(tint == .primary ? .secondary : tint)
                        .imageScale(.small)
                }
                Text(title)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }
            HStack(alignment: .firstTextBaseline, spacing: 3) {
                Text(value)
                    .font(.system(.title2, design: .rounded, weight: .semibold))
                    .monospacedDigit()
                    .foregroundStyle(isPlaceholder ? .tertiary : .primary)
                    .contentTransition(.numericText())
                    .lineLimit(1)
                    .minimumScaleFactor(0.6)
                if let unit {
                    Text(unit)
                        .font(.callout)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
            }
            if let footnote {
                Text(footnote)
                    .font(.caption2)
                    .foregroundStyle(.tertiary)
                    .lineLimit(1)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(12)
        .background(
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .fill(Color(nsColor: .controlBackgroundColor))
        )
        .overlay(
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .strokeBorder(Color(nsColor: .separatorColor).opacity(0.5), lineWidth: 0.5)
        )
        .accessibilityElement(children: .combine)
    }
}

/// Throughput value split into number and unit for tiles.
struct ThroughputText {
    var value: String
    var unit: String

    init(_ bitsPerSecond: Double?, unit: ThroughputUnit, preferBytes: Bool) {
        guard let bitsPerSecond, bitsPerSecond.isFinite else {
            value = "–"
            self.unit = ""
            return
        }
        let resolved = unit.resolved(for: bitsPerSecond, preferBytes: preferBytes)
        value = Formatters.throughputValue(bitsPerSecond, unit: resolved)
        self.unit = resolved.symbol
    }
}

// MARK: - Badges and rows

struct StatusBadge: View {
    var text: String
    var symbol: String?
    var color: Color

    var body: some View {
        HStack(spacing: 4) {
            if let symbol { Image(systemName: symbol).imageScale(.small) }
            Text(text).lineLimit(1)
        }
        .font(.caption.weight(.medium))
        .padding(.horizontal, 8)
        .padding(.vertical, 3)
        .foregroundStyle(color)
        .background(Capsule().fill(color.opacity(0.14)))
    }
}

extension IPerfServerStatus {
    var color: Color {
        switch self {
        case .ready: .green
        case .busy: .orange
        case .unknown: .secondary
        case .portClosed, .notIperf: .orange
        case .unreachable: .red
        }
    }
}

/// Label/value row. Missing values are shown as "Not available" in a subdued style.
struct InfoRow: View {
    var label: String
    var value: String?
    var monospaced = false
    var unavailableText: String = String(localized: "Not available")

    var body: some View {
        HStack(alignment: .firstTextBaseline) {
            Text(label)
                .foregroundStyle(.secondary)
            Spacer(minLength: 12)
            if let value, !value.isEmpty {
                Text(value)
                    .font(monospaced ? .body.monospaced() : .body)
                    .multilineTextAlignment(.trailing)
                    .textSelection(.enabled)
            } else {
                Text(unavailableText)
                    .foregroundStyle(.tertiary)
                    .italic()
            }
        }
        .font(.callout)
    }
}

/// Monospaced command with a copy button.
struct CopyableCommand: View {
    var command: String
    @State private var copied = false

    var body: some View {
        HStack(alignment: .top, spacing: 8) {
            Text(command)
                .font(.system(.callout, design: .monospaced))
                .textSelection(.enabled)
                .frame(maxWidth: .infinity, alignment: .leading)
                .fixedSize(horizontal: false, vertical: true)
            Button {
                NSPasteboard.general.clearContents()
                NSPasteboard.general.setString(command, forType: .string)
                withAnimation { copied = true }
                Task {
                    try? await Task.sleep(for: .seconds(1.5))
                    withAnimation { copied = false }
                }
            } label: {
                Image(systemName: copied ? "checkmark" : "doc.on.doc")
                    .contentTransition(.symbolEffect(.replace))
            }
            .buttonStyle(.borderless)
            .help(String(localized: "Copy"))
        }
        .padding(10)
        .background(
            RoundedRectangle(cornerRadius: 8, style: .continuous)
                .fill(Color(nsColor: .textBackgroundColor))
        )
        .overlay(
            RoundedRectangle(cornerRadius: 8, style: .continuous)
                .strokeBorder(Color(nsColor: .separatorColor), lineWidth: 0.5)
        )
    }
}

/// Banner for errors and hints.
struct MessageBanner: View {
    enum Style { case info, warning, error, success }

    var style: Style
    var title: String
    var message: String?
    var actionTitle: String?
    var action: (() -> Void)?

    private var color: Color {
        switch style {
        case .info: .blue
        case .warning: .orange
        case .error: .red
        case .success: .green
        }
    }

    private var symbol: String {
        switch style {
        case .info: "info.circle.fill"
        case .warning: "exclamationmark.triangle.fill"
        case .error: "xmark.octagon.fill"
        case .success: "checkmark.circle.fill"
        }
    }

    var body: some View {
        HStack(alignment: .top, spacing: 10) {
            Image(systemName: symbol)
                .foregroundStyle(color)
                .imageScale(.large)
            VStack(alignment: .leading, spacing: 4) {
                Text(title).font(.callout.weight(.semibold))
                if let message {
                    Text(message)
                        .font(.callout)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                        .textSelection(.enabled)
                }
            }
            Spacer(minLength: 0)
            if let actionTitle, let action {
                Button(actionTitle, action: action)
            }
        }
        .padding(12)
        .background(RoundedRectangle(cornerRadius: 10, style: .continuous).fill(color.opacity(0.10)))
        .overlay(RoundedRectangle(cornerRadius: 10, style: .continuous).strokeBorder(color.opacity(0.25), lineWidth: 0.5))
    }
}

/// Standard page scaffold with scrollable content.
struct PageScrollView<Content: View>: View {
    @ViewBuilder var content: () -> Content

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: Theme.spacing) {
                content()
            }
            .padding(Theme.contentPadding)
            .frame(maxWidth: 1400, alignment: .leading)
            .frame(maxWidth: .infinity)
        }
        .background(Color(nsColor: .windowBackgroundColor))
    }
}

/// Small device icon in a rounded square.
struct DeviceIcon: View {
    var symbol: String
    var size: CGFloat = 28
    var tint: Color = .accentColor

    var body: some View {
        Image(systemName: symbol)
            .font(.system(size: size * 0.5, weight: .medium))
            .foregroundStyle(tint)
            .frame(width: size, height: size)
            .background(RoundedRectangle(cornerRadius: size * 0.25, style: .continuous).fill(tint.opacity(0.12)))
    }
}

/// Live pulsing indicator for running measurements.
struct LiveIndicator: View {
    var text: String = String(localized: "Live")
    @State private var pulse = false

    var body: some View {
        HStack(spacing: 6) {
            Circle()
                .fill(.red)
                .frame(width: 8, height: 8)
                .opacity(pulse ? 0.35 : 1)
                .animation(.easeInOut(duration: 0.9).repeatForever(autoreverses: true), value: pulse)
            Text(text).font(.caption.weight(.semibold)).foregroundStyle(.secondary)
        }
        .onAppear { pulse = true }
    }
}
