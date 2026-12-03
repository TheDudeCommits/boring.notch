//
//  DevicesView.swift
//  boringNotch
//
//  The Devices tab (one card per machine) and the small dot beside the closed notch that
//  appears when a machine needs attention.
//

import Defaults
import SwiftUI

struct DevicesView: View {
    @ObservedObject private var manager = DevicesManager.shared

    var body: some View {
        Group {
            if manager.devices.isEmpty {
                empty
            } else {
                HStack(spacing: 8) {
                    ForEach(manager.devices) { device in
                        DeviceCard(device: device, alerts: manager.alerts[device.id] ?? [])
                    }
                }
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
        .padding(.top, 2)
        .onAppear { manager.beginWatching() }
        .onDisappear { manager.endWatching() }
    }

    private var empty: some View {
        VStack(spacing: 8) {
            Image(systemName: "gauge.with.dots.needle.33percent")
                .font(.system(size: 22))
                .foregroundStyle(.white.opacity(0.45))
            Text(Defaults[.jotServer].isEmpty ? "Connect Jot in Settings to see your devices" : "Waiting for device reports…")
                .font(.system(size: 12, weight: .medium, design: .rounded))
                .foregroundStyle(.white.opacity(0.6))
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}

private struct DeviceCard: View {
    let device: DeviceReport
    let alerts: [DeviceAlert]

    private let small = Font.system(size: 10, weight: .medium, design: .rounded)
    private var offline: Bool { DevicesManager.isOffline(device) }
    private var worst: DeviceAlert.Level? { alerts.map(\.level).max() }

    var body: some View {
        VStack(alignment: .leading, spacing: 3) {
            HStack(spacing: 6) {
                Circle()
                    .fill(statusColor)
                    .frame(width: 6, height: 6)
                Text(device.name)
                    .font(.system(size: 12, weight: .semibold, design: .rounded))
                    .foregroundStyle(.white.opacity(0.92))
                    .lineLimit(1)
                Spacer(minLength: 2)
                if let up = uptimeText {
                    Text(up)
                        .font(small)
                        .foregroundStyle(.white.opacity(0.3))
                }
            }
            .frame(height: 16)

            MetricRow(label: "CPU", fraction: (device.cpu ?? 0) / 100,
                      value: "\(Int((device.cpu ?? 0).rounded()))%",
                      tint: (device.cpuAvg ?? 0) >= 90 ? .orange : .white)
            MetricRow(label: "GPU", fraction: (device.gpu?.util ?? 0) / 100,
                      value: gpuText,
                      tint: (device.gpu?.temp ?? 0) >= 85 ? .orange : .white)
            MetricRow(label: "MEM", fraction: memFraction, value: memText, tint: memTint)
            MetricRow(label: "DISK", fraction: diskFraction, value: diskText, tint: diskTint)

            Text(sessionsText)
                .font(small)
                .foregroundStyle(.white.opacity(0.55))
                .lineLimit(1)
                .frame(height: 12)

            if let first = alerts.first {
                HStack(spacing: 4) {
                    Image(systemName: first.level == .critical ? "exclamationmark.octagon.fill" : "exclamationmark.triangle.fill")
                    Text(alerts.count > 1 ? "\(first.text) +\(alerts.count - 1)" : first.text)
                        .lineLimit(1)
                        .truncationMode(.tail)
                }
                .font(small)
                .foregroundStyle(first.level == .critical ? Color.red : Color.orange)
                .frame(height: 12)
            }
        }
        .padding(9)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .background(RoundedRectangle(cornerRadius: 12).fill(.white.opacity(0.06)))
        .overlay(
            RoundedRectangle(cornerRadius: 12)
                .strokeBorder(borderColor, lineWidth: 1)
        )
        .opacity(offline ? 0.6 : 1)
        .help(tooltip)
        .animation(.smooth(duration: 0.4), value: device)
    }

    // MARK: - Values

    private var statusColor: Color {
        if offline { return .gray }
        switch worst {
        case .critical: return .red
        case .warning: return .orange
        case nil: return .green
        }
    }

    private var borderColor: Color {
        switch worst {
        case .critical: return .red.opacity(0.5)
        case .warning: return .orange.opacity(0.35)
        case nil: return .white.opacity(0.06)
        }
    }

    private var uptimeText: String? {
        guard let seconds = device.uptime, !offline else { return nil }
        let hours = Int(seconds / 3600)
        return hours >= 48 ? "\(hours / 24)d up" : "\(max(1, hours))h up"
    }

    private var gpuText: String {
        let util = "\(Int((device.gpu?.util ?? 0).rounded()))%"
        if let temp = device.gpu?.temp { return "\(util) · \(Int(temp))°" }
        return util
    }

    private var memFraction: Double {
        guard let mem = device.mem, mem.total > 0 else { return 0 }
        return mem.used / mem.total
    }

    private var memText: String {
        guard let mem = device.mem else { return "–" }
        return "\(Self.gb(mem.used))/\(Self.gb(mem.total)) GB"
    }

    private var memTint: Color {
        switch device.mem?.pressure {
        case "critical": return .red
        case "warn": return .orange
        default: return memFraction > 0.92 ? .orange : .white
        }
    }

    private var diskFraction: Double {
        guard let disk = device.disk, disk.total > 0 else { return 0 }
        return 1 - disk.free / disk.total
    }

    private var diskText: String {
        guard let disk = device.disk else { return "–" }
        return "\(Int(disk.free / 1e9)) GB free"
    }

    private var diskTint: Color {
        guard let free = device.disk?.free else { return .white }
        return free < 20e9 ? .red : free < 50e9 ? .orange : .white
    }

    private var sessionsText: String {
        let sessions = device.sessions ?? [:]
        let named = sessions
            .sorted { $0.key == "claude" ? true : $1.key == "claude" ? false : $0.key < $1.key }
            .filter { $0.key == "claude" || $0.value > 0 }
            .map { "\($0.key.capitalized) \($0.value)" }
        return named.isEmpty ? "No AI sessions" : named.joined(separator: " · ")
    }

    private var tooltip: String {
        var lines: [String] = []
        if let top = device.topMem, !top.isEmpty {
            lines.append("Most memory: " + top.map { "\($0.name) \(String(format: "%.1f", $0.bytes / 1_073_741_824)) GB" }.joined(separator: ", "))
        }
        lines += alerts.map(\.text)
        if let seen = device.seenDate {
            lines.append("Last report \(Int(Date().timeIntervalSince(seen)))s ago")
        }
        return lines.joined(separator: "\n")
    }

    private static func gb(_ bytes: Double) -> String {
        let value = bytes / 1_073_741_824
        return value >= 10 ? "\(Int(value.rounded()))" : String(format: "%.1f", value)
    }
}

private struct MetricRow: View {
    let label: String
    let fraction: Double
    let value: String
    var tint: Color = .white

    var body: some View {
        HStack(spacing: 6) {
            Text(label)
                .font(.system(size: 9, weight: .bold, design: .rounded))
                .foregroundStyle(.white.opacity(0.35))
                .frame(width: 28, alignment: .leading)
            GeometryReader { geo in
                ZStack(alignment: .leading) {
                    Capsule().fill(.white.opacity(0.1))
                    Capsule()
                        .fill(tint.opacity(tint == .white ? 0.8 : 0.95))
                        .frame(width: max(2, geo.size.width * min(1, max(0, fraction))))
                }
            }
            .frame(height: 4)
            Text(value)
                .font(.system(size: 10, weight: .medium, design: .rounded).monospacedDigit())
                .foregroundStyle(.white.opacity(0.75))
                .lineLimit(1)
                .frame(width: 74, alignment: .trailing)
        }
        .frame(height: 13)
    }
}

/// A small dot beside the closed notch: red when a machine needs attention now
/// (offline, almost out of storage, critical memory or battery), orange for warnings if enabled.
struct NotchAttentionDot: View {
    @ObservedObject private var manager = DevicesManager.shared
    @Default(.devicesEnabled) private var devicesEnabled
    @Default(.devicesAttentionDot) private var enabled
    @Default(.devicesDotForWarnings) private var forWarnings

    private var level: DeviceAlert.Level? {
        guard devicesEnabled, enabled, let level = manager.attentionLevel else { return nil }
        return level == .critical || forWarnings ? level : nil
    }

    var body: some View {
        ZStack {
            if let level {
                let color: Color = level == .critical ? .red : .orange
                Circle()
                    .fill(color)
                    .frame(width: 6, height: 6)
                    .shadow(color: color.opacity(0.8), radius: 3)
                    .transition(.scale.combined(with: .opacity))
            }
        }
        .animation(.spring(response: 0.4, dampingFraction: 0.6), value: level)
        .allowsHitTesting(false)
    }
}
