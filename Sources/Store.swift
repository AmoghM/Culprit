import AppKit
import ServiceManagement

enum KillTarget: Hashable {
    /// Signal these processes; listed deepest-first so children go before parents.
    case procs([ProcRef])
    /// Quit a GUI app (by bundle path) the polite way, so it can ask to save.
    case app(String)
    case containers([String])
}

enum KillState: Equatable { case confirming, working, needsForce }
enum Mode: Hashable { case now, lifetime }

struct RowVM: Identifiable {
    let id: String
    let title: String
    let subtitle: String
    let summary: String?
    let command: String
    let cwd: String?
    let pid: pid_t?
    let watts: Double
    let lifetimeWh: Double
    let estimated: Bool
    let kill: KillTarget?
    let killLabel: String
}

struct SectionVM: Identifiable {
    let id: String
    let title: String?
    let subtitle: String?
    let symbol: String
    let tab: TabInfo?
    let watts: Double
    let lifetimeWh: Double
    let rows: [RowVM]
    let kill: KillTarget?
    let killLabel: String
}

struct GroupVM: Identifiable {
    let id: String
    let name: String
    let iconPath: String?
    let symbol: String
    let subtitle: String
    let badge: String?
    let watts: Double
    let lifetimeWh: Double
    let history: [Double]
    let avg5m: Double
    let sections: [SectionVM]
    let kill: KillTarget?
    let killLabel: String
}

struct Snapshot {
    var groups: [GroupVM] = []
    var systemHistory: [Double] = []
    var appsWatts: Double = 0
    var battery: BatteryState?
    var hogId: String?
}

// MARK: - Store

final class Store: ObservableObject {
    @Published private(set) var snap = Snapshot()
    @Published var mode: Mode = .now
    @Published private(set) var kills: [KillTarget: KillState] = [:]

    var panelOpen = false {
        didSet {
            guard panelOpen != oldValue else { return }
            reschedule()
            if panelOpen { tick(refreshTabs: true) }
        }
    }

    private let q = DispatchQueue(label: "culprit.sampler", qos: .utility)
    private let sampler = Sampler()
    private let builder = Builder()
    private let terminals = Terminals()
    private let docker = Docker()
    private var timer: Timer?

    init() {
        tick()
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) { self.tick() }
        reschedule()
    }

    var hog: GroupVM? { snap.groups.first { $0.id == snap.hogId } }

    var launchAtLogin: Bool {
        get { SMAppService.mainApp.status == .enabled }
        set {
            do {
                if newValue { try SMAppService.mainApp.register() } else { try SMAppService.mainApp.unregister() }
            } catch {
                NSLog("Culprit: launch at login failed: \(error)")
            }
            objectWillChange.send()
        }
    }

    private func reschedule() {
        timer?.invalidate()
        // Fast while you're looking at the panel; slow in the background so Culprit itself stays cheap.
        let t = Timer(timeInterval: panelOpen ? 2.5 : 10, repeats: true) { [weak self] _ in self?.tick() }
        t.tolerance = panelOpen ? 0.3 : 2
        RunLoop.main.add(t, forMode: .common)
        timer = t
    }

    func tick(refreshTabs: Bool = false) {
        let open = panelOpen
        q.async { [self] in
            let stats = sampler.sample()
            let dockerActive = stats.contains { s in
                s.meta.appBundle.map { $0.contains("OrbStack") || $0.contains("Docker") } ?? false
            }
            let containers = docker.current(active: dockerActive)
            let tabs = open ? terminals.current(force: refreshTabs) : terminals.cached
            let next = builder.build(stats: stats, tabs: tabs, containers: containers, battery: Battery.read())
            DispatchQueue.main.async { self.snap = next }
        }
    }

    func pressKill(_ t: KillTarget) {
        switch kills[t] {
        case nil:
            kills[t] = .confirming
            DispatchQueue.main.asyncAfter(deadline: .now() + 3) {
                if self.kills[t] == .confirming { self.kills[t] = nil }
            }
        case .confirming, .needsForce:
            let force = kills[t] == .needsForce
            kills[t] = .working
            Killer.run(t, force: force) { stillAlive in
                self.kills[t] = stillAlive ? .needsForce : nil
                if case .containers = t { self.docker.invalidate() }
                self.tick()
            }
        case .working:
            break
        }
    }
}

// MARK: - Killing

enum Killer {
    static func run(_ t: KillTarget, force: Bool, done: @escaping (Bool) -> Void) {
        DispatchQueue.global(qos: .userInitiated).async {
            var alive = false
            switch t {
            case .procs(let refs):
                for r in refs where Sampler.alive(r) { kill(r.pid, force ? SIGKILL : SIGTERM) }
                Thread.sleep(forTimeInterval: force ? 0.5 : 3)
                alive = refs.contains { Sampler.alive($0) }
            case .app(let path):
                DispatchQueue.main.sync {
                    for app in running(path) {
                        if force { app.forceTerminate() } else { app.terminate() }
                    }
                }
                Thread.sleep(forTimeInterval: force ? 0.5 : 3)
                alive = DispatchQueue.main.sync { !running(path).isEmpty }
            case .containers(let ids):
                if let bin = Docker.binary { _ = Shell.run(bin, [force ? "kill" : "stop"] + ids, timeout: 30) }
            }
            DispatchQueue.main.async { done(alive) }
        }
    }

    private static func running(_ path: String) -> [NSRunningApplication] {
        NSWorkspace.shared.runningApplications.filter { $0.bundleURL?.path == path }
    }
}

// MARK: - Grouping

/// Turns raw per-process samples into the app → tab/container → process tree shown in the panel.
/// Runs on the sampler queue and owns the rolling history.
final class Builder {
    private var history: [String: [(t: Date, w: Double)]] = [:]
    private var system: [(t: Date, w: Double)] = []
    private let me = getpid()
    private let myUID = getuid()

    private struct Owner {
        let key: String
        let root: ProcStat
        let app: String?
        let detachedFrom: String?
    }

    func build(stats: [ProcStat], tabs: [String: TabInfo], containers: [ContainerStat], battery: BatteryState?) -> Snapshot {
        let now = Date()
        var byPid: [pid_t: ProcStat] = [:]
        var children: [pid_t: [pid_t]] = [:]
        for s in stats {
            byPid[s.raw.pid] = s
            children[s.raw.ppid, default: []].append(s.raw.pid)
        }

        func root(of s: ProcStat) -> ProcStat {
            var cur = s, n = 0
            while cur.raw.ppid > 1, let p = byPid[cur.raw.ppid], n < 128 { cur = p; n += 1 }
            return cur
        }

        func classify(_ r: ProcStat) -> Owner {
            if let app = r.meta.appBundle { return Owner(key: "app:" + app, root: r, app: app, detachedFrom: nil) }
            let p = r.meta.path
            let systemPath = p.hasPrefix("/System/") || p.hasPrefix("/usr/libexec/") || p.hasPrefix("/usr/sbin/") || p.contains(".xpc/")
            var fromApp: String?
            if let rp = Sampler.responsible(r.raw.pid), rp != r.raw.pid, let app = byPid[rp]?.meta.appBundle {
                // XPC helpers belong to the app that spawned them; anything else outliving its app is "detached".
                if systemPath { return Owner(key: "app:" + app, root: r, app: app, detachedFrom: nil) }
                fromApp = app
            }
            if systemPath { return Owner(key: "macos", root: r, app: nil, detachedFrom: nil) }
            return Owner(key: "proc:\(r.raw.pid)-\(r.raw.start)", root: r, app: nil, detachedFrom: fromApp)
        }

        var ownerOfRoot: [pid_t: Owner] = [:]
        var owners: [String: Owner] = [:]
        var members: [String: [ProcStat]] = [:]
        for s in stats {
            let r = root(of: s)
            let o = ownerOfRoot[r.raw.pid] ?? classify(r)
            ownerOfRoot[r.raw.pid] = o
            if owners[o.key] == nil || o.root.meta.appBundle != nil { owners[o.key] = o }
            members[o.key, default: []].append(s)
        }

        var depthMemo: [pid_t: Int] = [:]
        func depth(_ pid: pid_t) -> Int {
            if let d = depthMemo[pid] { return d }
            guard let s = byPid[pid], s.raw.ppid > 1, byPid[s.raw.ppid] != nil else { depthMemo[pid] = 0; return 0 }
            depthMemo[pid] = 0 // cycle guard
            let d = depth(s.raw.ppid) + 1
            depthMemo[pid] = d
            return d
        }
        func killable(_ s: ProcStat) -> Bool { s.raw.uid == myUID && s.raw.pid != me }
        func deepestFirst(_ ss: [ProcStat]) -> [ProcRef] {
            ss.filter(killable).sorted { depth($0.raw.pid) > depth($1.raw.pid) }.map(\.raw.ref)
        }
        func subtree(_ s: ProcStat) -> [ProcStat] {
            var out = [s], stack = [s.raw.pid]
            while let p = stack.popLast() {
                for c in children[p] ?? [] where c != p {
                    if let cs = byPid[c] { out.append(cs); stack.append(c) }
                }
            }
            return out
        }
        /// `rollup` folds descendants into the row (a job in a tab); otherwise the row is just this process (an app helper).
        func row(_ s: ProcStat, rollup: Bool) -> RowVM {
            let tree = subtree(s)
            let counted = rollup ? tree : [s]
            var parts: [String] = []
            if let c = s.meta.cwd, c != "/" { parts.append(Fmt.path(c)) }
            parts.append("up " + Fmt.duration(now.timeIntervalSince1970 - s.raw.start))
            if rollup, tree.count > 1 { parts.append("+\(tree.count - 1) child" + (tree.count > 2 ? "ren" : "")) }
            return RowVM(id: "p:\(s.raw.pid)-\(s.raw.start)", title: s.meta.name, subtitle: parts.joined(separator: " · "),
                         summary: s.meta.summary, command: s.meta.commandLine, cwd: s.meta.cwd, pid: s.raw.pid,
                         watts: counted.reduce(0) { $0 + $1.watts }, lifetimeWh: counted.reduce(0) { $0 + $1.lifetimeJ } / 3600,
                         estimated: false, kill: killable(s) ? .procs(deepestFirst(tree)) : nil, killLabel: "End")
        }
        /// Untitled ttys (tmux/herdr panes, unnamed tabs) are named after the busiest job running in them.
        func paneTitle(_ items: [ProcStat], shells: Set<String>) -> (String, String?) {
            let jobs = items.filter { !shells.contains($0.meta.name) }
            guard let main = (jobs.isEmpty ? items : jobs).max(by: { $0.lifetimeJ < $1.lifetimeJ }) else { return ("terminal", nil) }
            var title = main.meta.name
            if let c = main.meta.cwd, c != "/" { title += " · " + Fmt.path(c) }
            let host = topLevel(items).compactMap { byPid[$0.raw.ppid] }.first { $0.raw.tty != items.first?.raw.tty }
            let hostName = host.map { $0.meta.appBundle != nil ? "" : "pane of \($0.meta.name) · " } ?? ""
            return (title, hostName + (items.first?.raw.tty ?? ""))
        }
        func topLevel(_ ss: [ProcStat]) -> [ProcStat] {
            let set = Set(ss.map(\.raw.pid))
            return ss.filter { !set.contains($0.raw.ppid) }
        }

        var groups: [GroupVM] = []
        var seenKeys = Set<String>()
        for (key, all) in members {
            let ms = all.filter(\.readable)
            guard !ms.isEmpty, let o = owners[key] else { continue }
            seenKeys.insert(key)
            let watts = ms.reduce(0) { $0 + $1.watts }
            let lifeWh = ms.reduce(0) { $0 + $1.lifetimeJ } / 3600
            let isSelf = ms.contains { $0.raw.pid == me }

            // Sections: one per terminal tab, one per compose project, one for the app itself.
            var sections: [SectionVM] = []
            let isContainerHost = o.app.map { $0.contains("OrbStack") || $0.contains("Docker") } ?? false
            if isContainerHost, !containers.isEmpty {
                let totalCPU = containers.reduce(0) { $0 + $1.cpu }
                for (proj, cs) in Dictionary(grouping: containers, by: { $0.project ?? "" }) {
                    let rows = cs.map { c in
                        RowVM(id: "c:" + c.id, title: c.name,
                              subtitle: [c.image, String(format: "%.1f%% CPU", c.cpu), c.mem].filter { !$0.isEmpty }.joined(separator: " · "),
                              summary: nil, command: "\(c.image) — \(c.status)", cwd: nil, pid: nil,
                              watts: totalCPU > 0 ? watts * c.cpu / totalCPU : 0, lifetimeWh: 0,
                              estimated: true, kill: .containers([c.id]), killLabel: "Stop")
                    }.sorted { $0.watts > $1.watts }
                    sections.append(SectionVM(
                        id: "proj:" + proj, title: proj.isEmpty ? "Containers" : proj,
                        subtitle: proj.isEmpty ? nil : "compose · \(cs.count) container" + (cs.count == 1 ? "" : "s"),
                        symbol: "shippingbox", tab: nil, watts: rows.reduce(0) { $0 + $1.watts }, lifetimeWh: 0,
                        rows: rows, kill: .containers(cs.map(\.id)), killLabel: "Stop all"))
                }
            }

            let byTTY = Dictionary(grouping: ms, by: { $0.raw.tty ?? "" })
            let shells: Set<String> = ["zsh", "bash", "fish", "sh", "login", "tmux"]
            for (tty, items) in byTTY where !tty.isEmpty {
                let tab = tabs[tty]
                let jobs = items.filter { !shells.contains($0.meta.name) }
                let pane = tab == nil ? paneTitle(items, shells: shells) : nil
                sections.append(SectionVM(
                    id: "tty:" + tty, title: tab?.name ?? pane?.0,
                    subtitle: tab.map { "window \($0.window), tab \($0.tab)" } ?? pane?.1,
                    symbol: "terminal", tab: tab,
                    watts: items.reduce(0) { $0 + $1.watts }, lifetimeWh: items.reduce(0) { $0 + $1.lifetimeJ } / 3600,
                    rows: topLevel(items).map { row($0, rollup: true) }.sorted { $0.watts > $1.watts },
                    kill: jobs.isEmpty ? nil : .procs(deepestFirst(jobs)), killLabel: "End jobs"))
            }
            if let own = byTTY[""] {
                let titled = !sections.isEmpty
                sections.append(SectionVM(
                    id: "own", title: titled ? (o.app.map(Fmt.appName) ?? o.root.meta.name) + " itself" : nil,
                    subtitle: nil, symbol: "app", tab: nil,
                    watts: own.reduce(0) { $0 + $1.watts }, lifetimeWh: own.reduce(0) { $0 + $1.lifetimeJ } / 3600,
                    rows: own.map { row($0, rollup: false) }.sorted { $0.watts > $1.watts },
                    kill: nil, killLabel: ""))
            }
            sections.sort { $0.watts > $1.watts }

            // Naming
            let name: String, iconPath: String?, symbol: String
            var badge: String?
            var sub: [String] = []
            let tabCount = byTTY.keys.filter { !$0.isEmpty }.count
            let uptime = "up " + Fmt.duration(now.timeIntervalSince1970 - o.root.raw.start)
            if let app = o.app {
                name = Fmt.appName(app); iconPath = app; symbol = "app"
                if isContainerHost, !containers.isEmpty { sub.append("\(containers.count) containers") }
                if tabCount > 0 { sub.append("\(tabCount) tab" + (tabCount == 1 ? "" : "s")) }
                sub.append("\(ms.count) process" + (ms.count == 1 ? "" : "es"))
                sub.append(uptime)
            } else if key == "macos" {
                name = "macOS background services"; iconPath = nil; symbol = "gearshape.2"
                sub.append("\(ms.count) processes")
            } else {
                name = o.root.meta.name; iconPath = nil
                symbol = o.root.meta.isInterpreter ? "chevron.left.forwardslash.chevron.right" : "gearshape"
                if o.root.raw.tty == nil, o.root.meta.isInterpreter || o.detachedFrom != nil { badge = "detached" }
                if let from = o.detachedFrom { sub.append("from " + Fmt.appName(from)) }
                if let c = o.root.meta.cwd, c != "/" { sub.append(Fmt.path(c)) }
                if ms.count > 1 { sub.append("\(ms.count) processes") }
                sub.append(uptime)
            }

            var h = history[key, default: []]
            h.append((now, watts))
            h.removeAll { now.timeIntervalSince($0.t) > 900 }
            history[key] = h
            let recent = h.filter { now.timeIntervalSince($0.t) <= 300 }
            let covered = (recent.first.map { now.timeIntervalSince($0.t) } ?? 0) >= 240
            let avg = covered ? recent.reduce(0) { $0 + $1.w } / Double(recent.count) : 0

            let kill: KillTarget?
            if isSelf || key == "macos" { kill = nil }
            else if let app = o.app { kill = o.root.raw.uid == myUID ? .app(app) : nil }
            else { kill = .procs(deepestFirst(ms)) }

            groups.append(GroupVM(
                id: key, name: isSelf ? name + " (this app)" : name, iconPath: iconPath, symbol: symbol,
                subtitle: sub.joined(separator: " · "), badge: badge, watts: watts, lifetimeWh: lifeWh,
                history: h.suffix(60).map(\.w), avg5m: avg, sections: sections,
                kill: kill, killLabel: o.app != nil ? "Quit" : "End"))
        }
        history = history.filter { seenKeys.contains($0.key) }

        let appsWatts = groups.reduce(0) { $0 + $1.watts }
        system.append((now, battery?.onBattery == true ? battery!.watts : appsWatts))
        system.removeAll { now.timeIntervalSince($0.t) > 900 }

        // A hog is something sustaining real draw for 5 minutes; detached scripts get a lower bar.
        let hog = groups
            .filter { $0.kill != nil && $0.avg5m >= ($0.badge != nil ? 1.5 : 4.0) }
            .max { $0.avg5m < $1.avg5m }

        return Snapshot(groups: groups, systemHistory: system.suffix(120).map(\.w),
                        appsWatts: appsWatts, battery: battery, hogId: hog?.id)
    }
}

// MARK: - Formatting

enum Fmt {
    static func watts(_ w: Double) -> String {
        if w < 0.05 { return "0 W" }
        return w < 10 ? String(format: "%.1f W", w) : String(format: "%.0f W", w)
    }

    static func wh(_ wh: Double) -> String {
        if wh < 0.01 { return "0 Wh" }
        return wh < 10 ? String(format: "%.2f Wh", wh) : String(format: "%.0f Wh", wh)
    }

    static func duration(_ s: Double) -> String {
        let m = Int(s / 60)
        if m < 60 { return "\(max(m, 1))m" }
        let h = m / 60
        if h < 48 { return "\(h)h \(m % 60)m" }
        return "\(h / 24)d \(h % 24)h"
    }

    static func path(_ p: String) -> String {
        let home = NSHomeDirectory()
        return p.hasPrefix(home) ? "~" + p.dropFirst(home.count) : p
    }

    static func appName(_ bundlePath: String) -> String {
        let n = FileManager.default.displayName(atPath: bundlePath)
        return n.hasSuffix(".app") ? String(n.dropLast(4)) : n
    }
}
