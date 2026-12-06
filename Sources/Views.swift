import AppKit
import SwiftUI

private let palette: [Color] = [.orange, .pink, .purple, .blue, .teal]

struct PanelView: View {
    @EnvironmentObject var store: Store
    @State private var expanded: Set<String> = []
    @State private var showQuiet = false

    private func metric(_ g: GroupVM) -> Double { store.mode == .now ? g.watts : g.lifetimeWh }

    var body: some View {
        let sorted = store.snap.groups.sorted { metric($0) > metric($1) }
        let threshold = store.mode == .now ? 0.05 : 0.05
        let loud = sorted.enumerated().filter { $0.offset < 6 || metric($0.element) >= threshold }.map(\.element)
        let visible = showQuiet ? sorted : loud
        let top = Array(store.snap.groups.sorted { $0.watts > $1.watts }.prefix(palette.count))
        let colors = Dictionary(uniqueKeysWithValues: top.enumerated().map { ($0.element.id, palette[$0.offset]) })
        let scale = max(sorted.first.map(metric) ?? 0, 0.001)

        VStack(spacing: 0) {
            HeaderView(top: top, colors: colors)
            if let hog = store.hog { HogBanner(group: hog) }
            Divider()
            ScrollView {
                LazyVStack(spacing: 1) {
                    ForEach(visible) { g in
                        GroupView(group: g, color: colors[g.id] ?? .secondary, scale: scale, expanded: $expanded)
                    }
                    if sorted.count > loud.count {
                        Button(showQuiet ? "Hide quiet processes" : "Show \(sorted.count - loud.count) quiet processes") {
                            showQuiet.toggle()
                        }
                        .buttonStyle(.link).font(.caption).padding(.vertical, 8)
                    }
                }
                .padding(.horizontal, 8).padding(.vertical, 6)
            }
            .frame(height: 430)
            Divider()
            FooterView()
        }
        .frame(width: 440)
    }
}

// MARK: - Header

struct HeaderView: View {
    @EnvironmentObject var store: Store
    let top: [GroupVM]
    let colors: [String: Color]

    var body: some View {
        let snap = store.snap
        let b = snap.battery
        let onBattery = b?.onBattery == true
        let total = onBattery ? max(b!.watts, snap.appsWatts) : snap.appsWatts

        VStack(alignment: .leading, spacing: 10) {
            HStack(alignment: .top) {
                VStack(alignment: .leading, spacing: 2) {
                    Text(Fmt.watts(total))
                        .font(.system(size: 30, weight: .semibold, design: .rounded)).monospacedDigit()
                    Text(statusLine(b)).font(.caption).foregroundStyle(.secondary)
                }
                Spacer()
                VStack(alignment: .trailing, spacing: 2) {
                    Sparkline(values: snap.systemHistory, color: .accentColor).frame(width: 150, height: 38)
                    Text("last 15 min").font(.caption2).foregroundStyle(.tertiary)
                }
            }

            BreakdownBar(top: top, colors: colors, total: total, apps: snap.appsWatts, onBattery: onBattery)
                .frame(height: 8)
            HStack(spacing: 10) {
                Legend(color: .primary.opacity(0.55), text: "Apps & processes \(Fmt.watts(snap.appsWatts))")
                if onBattery {
                    Legend(color: .primary.opacity(0.15),
                           text: "Display, GPU & system \(Fmt.watts(max(total - snap.appsWatts, 0)))")
                }
            }

            Picker("", selection: $store.mode) {
                Text("Draining right now").tag(Mode.now)
                Text("Total since each started").tag(Mode.lifetime)
            }
            .pickerStyle(.segmented).labelsHidden()
        }
        .padding(14)
    }

    private func statusLine(_ b: BatteryState?) -> String {
        guard let b else { return "no battery found — showing CPU power of your apps" }
        if b.onBattery {
            let left = b.minutesLeft.map { " · " + Fmt.duration(Double($0) * 60) + " left" } ?? ""
            return "from battery · \(b.percent)%" + left
        }
        return "on power adapter · \(b.percent)%" + (b.charging ? " · charging" : "") + " · apps' CPU power"
    }
}

struct BreakdownBar: View {
    let top: [GroupVM]
    let colors: [String: Color]
    let total: Double
    let apps: Double
    let onBattery: Bool

    var body: some View {
        GeometryReader { geo in
            let denom = max(total, 0.001)
            let topSum = top.reduce(0) { $0 + $1.watts }
            HStack(spacing: 1) {
                ForEach(top) { g in
                    (colors[g.id] ?? .gray).frame(width: max(geo.size.width * g.watts / denom, 0))
                }
                Color.primary.opacity(0.35).frame(width: max(geo.size.width * (apps - topSum) / denom, 0))
                if onBattery { Color.primary.opacity(0.12) }
                Spacer(minLength: 0)
            }
            .clipShape(Capsule())
            .background(Capsule().fill(Color.primary.opacity(0.06)))
        }
    }
}

struct Legend: View {
    let color: Color
    let text: String
    var body: some View {
        HStack(spacing: 4) {
            Circle().fill(color).frame(width: 6, height: 6)
            Text(text).font(.caption2).foregroundStyle(.secondary).monospacedDigit()
        }
    }
}

struct HogBanner: View {
    let group: GroupVM
    var body: some View {
        HStack(spacing: 10) {
            Image(systemName: "flame.fill").foregroundStyle(.orange).font(.title3)
            VStack(alignment: .leading, spacing: 1) {
                Text("\(group.name) is draining your battery").font(.callout.weight(.semibold)).lineLimit(1)
                Text("Averaging \(Fmt.watts(group.avg5m)) over the last 5 minutes")
                    .font(.caption).foregroundStyle(.secondary)
            }
            Spacer()
            KillButton(target: group.kill, label: group.killLabel)
        }
        .padding(10)
        .background(Color.orange.opacity(0.12), in: RoundedRectangle(cornerRadius: 8))
        .padding(.horizontal, 12).padding(.bottom, 10)
    }
}

// MARK: - Rows

struct GroupView: View {
    @EnvironmentObject var store: Store
    let group: GroupVM
    let color: Color
    let scale: Double
    @Binding var expanded: Set<String>
    @State private var hover = false

    var body: some View {
        let open = expanded.contains(group.id)
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 8) {
                Image(systemName: "chevron.right")
                    .font(.system(size: 9, weight: .bold)).foregroundStyle(.tertiary)
                    .rotationEffect(.degrees(open ? 90 : 0)).frame(width: 10)
                AppIcon(path: group.iconPath, symbol: group.symbol).frame(width: 22, height: 22)
                VStack(alignment: .leading, spacing: 1) {
                    HStack(spacing: 5) {
                        Text(group.name).font(.system(size: 13, weight: .medium)).lineLimit(1)
                        if let badge = group.badge { Badge(text: badge, color: .orange) }
                        if group.id == store.snap.hogId { Image(systemName: "flame.fill").font(.caption2).foregroundStyle(.orange) }
                    }
                    Text(group.subtitle).font(.caption).foregroundStyle(.secondary)
                        .lineLimit(1).truncationMode(.middle)
                }
                Spacer(minLength: 6)
                if store.mode == .now {
                    Sparkline(values: group.history, color: color).frame(width: 44, height: 16)
                }
                Metric(watts: group.watts, wh: group.lifetimeWh, scale: scale, color: color,
                       batteryWh: store.snap.battery?.fullWh)
                KillButton(target: group.kill, label: group.killLabel)
            }
            .padding(.vertical, 6).padding(.horizontal, 6)
            .contentShape(Rectangle())
            .background(RoundedRectangle(cornerRadius: 7).fill(Color.primary.opacity(hover ? 0.06 : 0)))
            .onHover { hover = $0 }
            .onTapGesture {
                withAnimation(.easeOut(duration: 0.15)) {
                    if open { expanded.remove(group.id) } else { expanded.insert(group.id) }
                }
            }

            if open {
                VStack(alignment: .leading, spacing: 6) {
                    ForEach(group.sections) { SectionView(section: $0, scale: scale) }
                }
                .padding(.leading, 36).padding(.trailing, 6).padding(.bottom, 8)
            }
        }
    }
}

struct SectionView: View {
    @EnvironmentObject var store: Store
    let section: SectionVM
    let scale: Double
    @State private var showAll = false

    var body: some View {
        let metric: (RowVM) -> Double = { store.mode == .now ? $0.watts : $0.lifetimeWh }
        let rows = section.rows.sorted { metric($0) > metric($1) }
        let shown = showAll ? rows : Array(rows.prefix(6))

        VStack(alignment: .leading, spacing: 2) {
            if let title = section.title {
                HStack(spacing: 6) {
                    Image(systemName: section.symbol).font(.caption).foregroundStyle(.secondary)
                    Text(title).font(.caption.weight(.semibold)).lineLimit(1).truncationMode(.middle)
                    if let s = section.subtitle { Text(s).font(.caption2).foregroundStyle(.tertiary).lineLimit(1) }
                    Spacer(minLength: 4)
                    if let tab = section.tab {
                        Button("Show") { Terminals.reveal(tab) }.buttonStyle(.link).font(.caption2)
                    }
                    Text(store.mode == .now ? Fmt.watts(section.watts) : Fmt.wh(section.lifetimeWh))
                        .font(.caption2).foregroundStyle(.secondary).monospacedDigit()
                    KillButton(target: section.kill, label: section.killLabel)
                }
                .padding(.top, 4)
            }
            ForEach(shown) { RowView(row: $0) }
            if rows.count > shown.count || showAll && rows.count > 6 {
                Button(showAll ? "Show fewer" : "Show \(rows.count - shown.count) more") { showAll.toggle() }
                    .buttonStyle(.link).font(.caption2).padding(.leading, 8)
            }
        }
    }
}

struct RowView: View {
    @EnvironmentObject var store: Store
    let row: RowVM
    @State private var open = false
    @State private var hover = false

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 6) {
                VStack(alignment: .leading, spacing: 0) {
                    Text(row.title).font(.system(size: 12)).lineLimit(1).truncationMode(.middle)
                    Text(row.summary.map { "\($0) · \(row.subtitle)" } ?? row.subtitle)
                        .font(.caption2).foregroundStyle(.secondary).lineLimit(1).truncationMode(.middle)
                }
                Spacer(minLength: 4)
                Text(value).font(.caption).monospacedDigit().foregroundStyle(row.watts >= 1 ? .primary : .secondary)
                KillButton(target: row.kill, label: row.killLabel)
            }
            if open {
                VStack(alignment: .leading, spacing: 3) {
                    Text(row.command).font(.system(size: 10, design: .monospaced)).textSelection(.enabled)
                        .lineLimit(8).fixedSize(horizontal: false, vertical: true)
                    HStack(spacing: 10) {
                        if let pid = row.pid { Text("PID \(pid)") }
                        if let cwd = row.cwd { Text(Fmt.path(cwd)).lineLimit(1).truncationMode(.middle) }
                        if row.lifetimeWh > 0 { Text("\(Fmt.wh(row.lifetimeWh)) since start") }
                    }
                    .font(.caption2).foregroundStyle(.secondary)
                }
                .padding(8)
                .background(RoundedRectangle(cornerRadius: 6).fill(Color.primary.opacity(0.05)))
            }
        }
        .padding(.vertical, 3).padding(.horizontal, 8)
        .contentShape(Rectangle())
        .background(RoundedRectangle(cornerRadius: 6).fill(Color.primary.opacity(hover ? 0.05 : 0)))
        .onHover { hover = $0 }
        .onTapGesture { open.toggle() }
        .contextMenu {
            Button("Copy command") { copy(row.command) }
            if let pid = row.pid { Button("Copy PID") { copy(String(pid)) } }
            if let cwd = row.cwd {
                Button("Reveal folder in Finder") { NSWorkspace.shared.selectFile(nil, inFileViewerRootedAtPath: cwd) }
            }
        }
    }

    private var value: String {
        if store.mode == .lifetime { return row.estimated ? "—" : Fmt.wh(row.lifetimeWh) }
        return (row.estimated ? "~" : "") + Fmt.watts(row.watts)
    }

    private func copy(_ s: String) {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(s, forType: .string)
    }
}

// MARK: - Pieces

struct Metric: View {
    @EnvironmentObject var store: Store
    let watts: Double
    let wh: Double
    let scale: Double
    let color: Color
    let batteryWh: Double?

    var body: some View {
        let now = store.mode == .now
        let v = now ? watts : wh
        VStack(alignment: .trailing, spacing: 3) {
            Text(now ? Fmt.watts(watts) : Fmt.wh(wh))
                .font(.system(size: 12, weight: .semibold)).monospacedDigit()
            if !now, let full = batteryWh, full > 0 {
                Text(String(format: "%.0f%% of a charge", wh / full * 100))
                    .font(.system(size: 9)).foregroundStyle(.secondary)
            } else {
                GeometryReader { geo in
                    Capsule().fill(Color.primary.opacity(0.08))
                        .overlay(alignment: .leading) {
                            Capsule().fill(color).frame(width: geo.size.width * min(v / scale, 1))
                        }
                }
                .frame(height: 3)
            }
        }
        .frame(width: 66)
    }
}

struct KillButton: View {
    @EnvironmentObject var store: Store
    let target: KillTarget?
    let label: String

    var body: some View {
        if let t = target {
            Button { store.pressKill(t) } label: {
                switch store.kills[t] {
                case .confirming:
                    Pill(text: label + "?", color: .red)
                case .needsForce:
                    Pill(text: "Force", color: .orange)
                case .working:
                    ProgressView().controlSize(.mini).frame(width: 18)
                case nil:
                    Image(systemName: "xmark.circle.fill").font(.system(size: 14)).foregroundStyle(.tertiary)
                        .frame(width: 18)
                }
            }
            .buttonStyle(.plain)
            .help(help(t))
        } else {
            Color.clear.frame(width: 18, height: 1)
        }
    }

    private func help(_ t: KillTarget) -> String {
        switch store.kills[t] {
        case .confirming: return "Click again to confirm"
        case .needsForce: return "Still running — click to force quit"
        default: return label + " (click twice)"
        }
    }
}

struct Pill: View {
    let text: String
    let color: Color
    var body: some View {
        Text(text).font(.caption2.weight(.semibold)).foregroundStyle(.white)
            .padding(.horizontal, 7).padding(.vertical, 2)
            .background(Capsule().fill(color))
    }
}

struct Badge: View {
    let text: String
    let color: Color
    var body: some View {
        Text(text).font(.system(size: 9, weight: .semibold)).foregroundStyle(color)
            .padding(.horizontal, 5).padding(.vertical, 1)
            .background(Capsule().fill(color.opacity(0.15)))
    }
}

struct AppIcon: View {
    let path: String?
    let symbol: String
    var body: some View {
        if let path {
            Image(nsImage: IconCache.icon(path)).resizable().interpolation(.high)
        } else {
            Image(systemName: symbol).font(.system(size: 12)).foregroundStyle(.secondary)
                .frame(width: 22, height: 22)
                .background(RoundedRectangle(cornerRadius: 5).fill(Color.primary.opacity(0.07)))
        }
    }
}

enum IconCache {
    private static var cache: [String: NSImage] = [:]
    static func icon(_ path: String) -> NSImage {
        if let i = cache[path] { return i }
        let i = NSWorkspace.shared.icon(forFile: path)
        cache[path] = i
        return i
    }
}

struct Sparkline: View {
    let values: [Double]
    let color: Color

    var body: some View {
        GeometryReader { geo in
            let w = geo.size.width, h = geo.size.height
            let top = max(values.max() ?? 0, 0.5)
            let pts: [CGPoint] = values.enumerated().map { i, v in
                CGPoint(x: values.count > 1 ? w * CGFloat(i) / CGFloat(values.count - 1) : w,
                        y: h - h * CGFloat(v / top) + 1)
            }
            if pts.count > 1 {
                ZStack {
                    Path { p in
                        p.move(to: CGPoint(x: pts[0].x, y: h))
                        pts.forEach { p.addLine(to: $0) }
                        p.addLine(to: CGPoint(x: pts[pts.count - 1].x, y: h))
                        p.closeSubpath()
                    }
                    .fill(color.opacity(0.15))
                    Path { p in
                        p.move(to: pts[0])
                        pts.dropFirst().forEach { p.addLine(to: $0) }
                    }
                    .stroke(color, style: StrokeStyle(lineWidth: 1.2, lineCap: .round, lineJoin: .round))
                }
            }
        }
    }
}

struct FooterView: View {
    @EnvironmentObject var store: Store
    var body: some View {
        HStack(spacing: 12) {
            Toggle("Open at login", isOn: Binding(get: { store.launchAtLogin }, set: { store.launchAtLogin = $0 }))
                .toggleStyle(.checkbox)
            Spacer()
            Text("⌃⌥B to open").foregroundStyle(.tertiary)
            Button("Activity Monitor") {
                NSWorkspace.shared.open(URL(fileURLWithPath: "/System/Applications/Utilities/Activity Monitor.app"))
            }
            Button("Quit Culprit") { NSApp.terminate(nil) }
        }
        .buttonStyle(.link).font(.caption)
        .padding(.horizontal, 14).padding(.vertical, 9)
    }
}
