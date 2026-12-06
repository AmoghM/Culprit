import Darwin
import Foundation

/// Identifies a process across samples; the start time guards against PID reuse.
struct ProcRef: Hashable {
    let pid: pid_t
    let start: Double
}

struct RawProc {
    let pid: pid_t
    let ppid: pid_t
    let uid: uid_t
    let start: Double
    let comm: String
    let tty: String?
    var ref: ProcRef { ProcRef(pid: pid, start: start) }
}

final class ProcMeta {
    let path: String
    let args: [String]
    let name: String
    let summary: String?
    let appBundle: String?
    let isInterpreter: Bool
    var cwd: String?
    var cwdCheckedAt: Date

    init(path: String, args: [String], name: String, summary: String?, appBundle: String?, isInterpreter: Bool, cwd: String?) {
        self.path = path
        self.args = args
        self.name = name
        self.summary = summary
        self.appBundle = appBundle
        self.isInterpreter = isInterpreter
        self.cwd = cwd
        self.cwdCheckedAt = Date()
    }

    var commandLine: String { args.isEmpty ? path : args.joined(separator: " ") }
}

struct ProcStat {
    let raw: RawProc
    let meta: ProcMeta
    /// Smoothed CPU power in watts over the last sampling interval.
    let watts: Double
    /// Total CPU energy since the process started, in joules.
    let lifetimeJ: Double
    /// False for processes owned by other users (root daemons, WindowServer), which macOS won't let us measure.
    let readable: Bool
}

private typealias ResponsibleFn = @convention(c) (pid_t) -> pid_t
private let responsibleFn: ResponsibleFn? = {
    guard let h = dlopen(nil, RTLD_NOW), let sym = dlsym(h, "responsibility_get_pid_responsible_for_pid") else { return nil }
    return unsafeBitCast(sym, to: ResponsibleFn.self)
}()

final class Sampler {
    private var prev: [ProcRef: (e: UInt64, t: UInt64)] = [:]
    private var smooth: [ProcRef: Double] = [:]
    private var metas: [ProcRef: ProcMeta] = [:]
    private let myUID = getuid()

    func sample() -> [ProcStat] {
        let t = DispatchTime.now().uptimeNanoseconds
        let now = Date()
        let raws = Sampler.listAll()
        var out: [ProcStat] = []
        out.reserveCapacity(raws.count)
        var nextPrev: [ProcRef: (e: UInt64, t: UInt64)] = [:]
        var seen = Set<ProcRef>()

        for r in raws {
            let ref = r.ref
            seen.insert(ref)
            let meta: ProcMeta
            if let m = metas[ref] {
                meta = m
                if r.uid == myUID, now.timeIntervalSince(m.cwdCheckedAt) > 30 {
                    m.cwd = Sampler.cwd(r.pid)
                    m.cwdCheckedAt = now
                }
            } else {
                meta = makeMeta(r)
                metas[ref] = meta
            }

            var watts = 0.0, life = 0.0, readable = false
            if r.uid == myUID, let u = Sampler.rusage(r.pid) {
                readable = true
                life = Double(u.ri_energy_nj) / 1e9
                if let p = prev[ref], t > p.t, u.ri_energy_nj >= p.e {
                    let inst = Double(u.ri_energy_nj - p.e) / Double(t - p.t) // nJ/ns == W
                    let s = smooth[ref].map { 0.5 * $0 + 0.5 * inst } ?? inst
                    smooth[ref] = s
                    watts = s
                }
                nextPrev[ref] = (u.ri_energy_nj, t)
            }
            out.append(ProcStat(raw: r, meta: meta, watts: watts, lifetimeJ: life, readable: readable))
        }

        prev = nextPrev
        metas = metas.filter { seen.contains($0.key) }
        smooth = smooth.filter { seen.contains($0.key) }
        return out
    }

    private func makeMeta(_ r: RawProc) -> ProcMeta {
        let path = Sampler.path(r.pid) ?? r.comm
        let mine = r.uid == myUID
        let args = mine ? (Sampler.args(r.pid) ?? []) : []
        let d = Sampler.describe(path: path, args: args, comm: r.comm)
        return ProcMeta(path: path, args: args, name: d.name, summary: d.summary,
                        appBundle: Sampler.appBundle(path), isInterpreter: d.interp,
                        cwd: mine ? Sampler.cwd(r.pid) : nil)
    }

    // MARK: - Kernel queries

    static func listAll() -> [RawProc] {
        var mib: [Int32] = [CTL_KERN, KERN_PROC, KERN_PROC_ALL, 0]
        var size = 0
        guard sysctl(&mib, 4, nil, &size, nil, 0) == 0 else { return [] }
        let stride = MemoryLayout<kinfo_proc>.stride
        var buf = [kinfo_proc](repeating: kinfo_proc(), count: size / stride + 64)
        size = buf.count * stride
        guard sysctl(&mib, 4, &buf, &size, nil, 0) == 0 else { return [] }

        return buf.prefix(size / stride).compactMap { kp -> RawProc? in
            let pid = kp.kp_proc.p_pid
            guard pid > 0 else { return nil }
            var commTuple = kp.kp_proc.p_comm
            let comm = withUnsafeBytes(of: &commTuple) { String(decoding: $0.prefix { $0 != 0 }, as: UTF8.self) }
            let st = kp.kp_proc.p_un.__p_starttime
            let start = Double(st.tv_sec) + Double(st.tv_usec) / 1e6
            var tty: String?
            let dev = kp.kp_eproc.e_tdev
            if dev != -1, let p = devname(dev, mode_t(S_IFCHR)) {
                let s = String(cString: p)
                if s != "??" { tty = s }
            }
            return RawProc(pid: pid, ppid: kp.kp_eproc.e_ppid, uid: kp.kp_eproc.e_ucred.cr_uid,
                           start: start, comm: comm, tty: tty)
        }
    }

    static func rusage(_ pid: pid_t) -> rusage_info_v6? {
        var info = rusage_info_v6()
        let rc = withUnsafeMutablePointer(to: &info) {
            $0.withMemoryRebound(to: rusage_info_t?.self, capacity: 1) { proc_pid_rusage(pid, RUSAGE_INFO_V6, $0) }
        }
        return rc == 0 ? info : nil
    }

    static func path(_ pid: pid_t) -> String? {
        var buf = [CChar](repeating: 0, count: 4096)
        return proc_pidpath(pid, &buf, UInt32(buf.count)) > 0 ? String(cString: buf) : nil
    }

    static func cwd(_ pid: pid_t) -> String? {
        var vp = proc_vnodepathinfo()
        let n = proc_pidinfo(pid, PROC_PIDVNODEPATHINFO, 0, &vp, Int32(MemoryLayout<proc_vnodepathinfo>.size))
        guard n > 0 else { return nil }
        return withUnsafePointer(to: &vp.pvi_cdir.vip_path) {
            $0.withMemoryRebound(to: CChar.self, capacity: Int(MAXPATHLEN)) { String(cString: $0) }
        }
    }

    private static let argMax: Int = {
        var mib: [Int32] = [CTL_KERN, KERN_ARGMAX]
        var v: Int32 = 0
        var s = MemoryLayout<Int32>.size
        sysctl(&mib, 2, &v, &s, nil, 0)
        return Int(v)
    }()

    static func args(_ pid: pid_t) -> [String]? {
        var mib: [Int32] = [CTL_KERN, KERN_PROCARGS2, pid]
        var size = argMax
        var buf = [UInt8](repeating: 0, count: size)
        guard sysctl(&mib, 3, &buf, &size, nil, 0) == 0, size > 4 else { return nil }
        let argc = buf.withUnsafeBytes { $0.load(as: Int32.self) }
        var i = 4
        while i < size && buf[i] != 0 { i += 1 } // executable path
        while i < size && buf[i] == 0 { i += 1 } // padding
        var out: [String] = []
        while out.count < argc && i < size {
            let s = i
            while i < size && buf[i] != 0 { i += 1 }
            out.append(String(decoding: buf[s..<i], as: UTF8.self))
            i += 1
        }
        return out
    }

    static func startTime(_ pid: pid_t) -> Double? {
        var info = proc_bsdinfo()
        let size = Int32(MemoryLayout<proc_bsdinfo>.size)
        guard proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, &info, size) == size else { return nil }
        return Double(info.pbi_start_tvsec) + Double(info.pbi_start_tvusec) / 1e6
    }

    static func alive(_ r: ProcRef) -> Bool {
        guard let s = startTime(r.pid) else { return false }
        return abs(s - r.start) < 0.01
    }

    static func responsible(_ pid: pid_t) -> pid_t? {
        guard let f = responsibleFn else { return nil }
        let r = f(pid)
        return r > 0 ? r : nil
    }

    // MARK: - Naming

    static func appBundle(_ path: String) -> String? {
        guard let r = path.range(of: ".app/") else { return nil }
        let bundle = String(path[..<r.lowerBound])
        // Interpreters like Homebrew Python ship a stub Python.app inside a framework; that's not a GUI app.
        if bundle.contains(".framework/") { return nil }
        return bundle + ".app"
    }

    private static let interpreters = ["python", "node", "bun", "deno", "ruby", "perl", "java", "php",
                                       "uv", "npx", "npm", "pnpm", "yarn", "bash", "zsh", "sh", "fish"]
    private static let packageManagers: Set<String> = ["uv", "npx", "npm", "pnpm", "yarn", "bun"]

    static func describe(path: String, args: [String], comm: String) -> (name: String, summary: String?, interp: Bool) {
        let exe = (path as NSString).lastPathComponent
        var base = args.first.map { ($0 as NSString).lastPathComponent } ?? ""
        if base.hasPrefix("-") { base.removeFirst() } // login shells: "-zsh"
        if base.isEmpty || base.first!.isNumber { base = exe }
        if base.isEmpty || base.first!.isNumber { base = comm }

        let lower = base.lowercased()
        let kind = interpreters.first { k in
            guard lower.hasPrefix(k) else { return false }
            let rest = lower.dropFirst(k.count)
            return rest.isEmpty || rest.first!.isNumber || rest.first == "."
        }
        guard let kind else { return (base, nil, false) }

        let rest = Array(args.dropFirst())
        if let ci = rest.firstIndex(of: "-c"), ci + 1 < rest.count {
            return ("\(kind) · inline script", snippet(rest[ci + 1]), true)
        }
        if let mi = rest.firstIndex(of: "-m"), mi + 1 < rest.count {
            let tail = rest.dropFirst(mi + 2).prefix(4).joined(separator: " ")
            return ("\(kind) -m \(rest[mi + 1])", tail.isEmpty ? nil : tail, true)
        }
        let positional = rest.filter { !$0.hasPrefix("-") }
        if packageManagers.contains(kind), !positional.isEmpty {
            let tail = positional.dropFirst(2).prefix(4).joined(separator: " ")
            return ("\(kind) " + positional.prefix(2).joined(separator: " "), tail.isEmpty ? nil : tail, true)
        }
        if let script = positional.first {
            let tail = positional.dropFirst().prefix(4).joined(separator: " ")
            return ("\(kind) · \(scriptName(script))", tail.isEmpty ? nil : tail, true)
        }
        return (kind, nil, true)
    }

    private static func scriptName(_ s: String) -> String {
        if let r = s.range(of: "node_modules/", options: .backwards) {
            var comps = s[r.upperBound...].split(separator: "/").map(String.init)
            if comps.first == ".bin" { comps.removeFirst() }
            guard let first = comps.first else { return s }
            if first.hasPrefix("@"), comps.count > 1 { return first + "/" + comps[1] }
            return first
        }
        return (s as NSString).lastPathComponent
    }

    private static func snippet(_ code: String) -> String? {
        let line = code.split(separator: "\n")
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .first { !$0.isEmpty && !$0.hasPrefix("import ") && !$0.hasPrefix("from ") && !$0.hasPrefix("#") }
        guard let line else { return nil }
        return line.count > 80 ? String(line.prefix(80)) + "…" : line
    }
}
