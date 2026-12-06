import Foundation

/// `Culprit --dump [seconds]` prints the same breakdown as the panel to stdout and exits.
enum Dump {
    static func run() -> Never {
        let args = CommandLine.arguments
        let secs = args.firstIndex(of: "--dump").flatMap { i in i + 1 < args.count ? Double(args[i + 1]) : nil } ?? 3
        let sampler = Sampler(), builder = Builder(), terminals = Terminals(), docker = Docker()
        _ = builder.build(stats: sampler.sample(), tabs: [:], containers: [], battery: nil)
        _ = docker.current(active: true)
        Thread.sleep(forTimeInterval: secs)
        let snap = builder.build(stats: sampler.sample(), tabs: terminals.current(force: true),
                                 containers: docker.current(active: true), battery: Battery.read())

        if let b = snap.battery {
            print(String(format: "Battery %d%%  draw %@  apps %@%@", b.percent, Fmt.watts(b.watts), Fmt.watts(snap.appsWatts),
                         b.minutesLeft.map { "  \($0) min left" } ?? ""))
        }
        for g in snap.groups.sorted(by: { $0.watts > $1.watts }).prefix(15) {
            print(String(format: "%7@  %8@  %@%@  — %@", Fmt.watts(g.watts), Fmt.wh(g.lifetimeWh), g.name,
                         g.badge.map { " [\($0)]" } ?? "", g.subtitle))
            for s in g.sections where s.watts >= 0.05 || s.title != nil {
                if let t = s.title { print("           ▸ \(t) \(s.subtitle ?? "")  \(Fmt.watts(s.watts))") }
                for r in s.rows.sorted(by: { $0.watts > $1.watts }).prefix(3) where r.watts >= 0.05 {
                    print("               \(Fmt.watts(r.watts))  \(r.title)  · \(r.subtitle)")
                }
            }
        }
        exit(0)
    }
}
