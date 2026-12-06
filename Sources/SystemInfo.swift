import AppKit
import Foundation
import IOKit

// MARK: - Battery

struct BatteryState {
    var percent: Int
    /// Power currently drawn from the battery (0 on the adapter).
    var watts: Double
    var onBattery: Bool
    var charging: Bool
    var minutesLeft: Int?
    var fullWh: Double
}

enum Battery {
    static func read() -> BatteryState? {
        let svc = IOServiceGetMatchingService(kIOMainPortDefault, IOServiceMatching("AppleSmartBattery"))
        guard svc != 0 else { return nil }
        defer { IOObjectRelease(svc) }
        var props: Unmanaged<CFMutableDictionary>?
        guard IORegistryEntryCreateCFProperties(svc, &props, kCFAllocatorDefault, 0) == KERN_SUCCESS,
              let d = props?.takeRetainedValue() as? [String: Any] else { return nil }
        func int(_ k: String) -> Int? { (d[k] as? NSNumber)?.intValue }

        let amps = int("Amperage") ?? 0 // mA, negative while discharging
        let volts = int("Voltage") ?? 0 // mV
        let external = (d["ExternalConnected"] as? Bool) ?? false
        let remaining = int("TimeRemaining").flatMap { $0 > 0 && $0 < 6000 ? $0 : nil }
        return BatteryState(
            percent: int("CurrentCapacity") ?? 0,
            watts: amps < 0 ? Double(-amps) * Double(volts) / 1e6 : 0,
            onBattery: !external,
            charging: (d["IsCharging"] as? Bool) ?? false,
            minutesLeft: external ? nil : remaining,
            fullWh: Double(int("AppleRawMaxCapacity") ?? 0) * Double(volts) / 1e6
        )
    }
}

// MARK: - Subprocesses

enum Shell {
    static func run(_ path: String, _ args: [String], timeout: TimeInterval = 8) -> String? {
        guard FileManager.default.isExecutableFile(atPath: path) else { return nil }
        let p = Process()
        p.executableURL = URL(fileURLWithPath: path)
        p.arguments = args
        let pipe = Pipe()
        p.standardOutput = pipe
        p.standardError = FileHandle.nullDevice
        let exited = DispatchSemaphore(value: 0)
        p.terminationHandler = { _ in exited.signal() }
        do { try p.run() } catch { return nil }

        var data = Data()
        let read = DispatchSemaphore(value: 0)
        DispatchQueue.global().async {
            data = pipe.fileHandleForReading.readDataToEndOfFile()
            read.signal()
        }
        if exited.wait(timeout: .now() + timeout) == .timedOut {
            p.terminate()
            exited.wait()
        }
        read.wait()
        return p.terminationStatus == 0 ? String(decoding: data, as: UTF8.self) : nil
    }

    static func osascript(_ script: String) -> String? {
        run("/usr/bin/osascript", ["-e", script])
    }
}

// MARK: - Terminal tabs

struct TabInfo {
    let tty: String
    let name: String
    let sessionId: String?
    let window: Int
    let tab: Int
    let app: String
}

final class Terminals {
    private(set) var cached: [String: TabInfo] = [:]
    private var fetchedAt = Date.distantPast

    func current(force: Bool) -> [String: TabInfo] {
        guard force || Date().timeIntervalSince(fetchedAt) > 20 else { return cached }
        fetchedAt = Date()
        var out: [String: TabInfo] = [:]
        if Self.isRunning("com.googlecode.iterm2"), let s = Shell.osascript(Self.itermScript) {
            Self.parse(s, app: "iTerm2", into: &out)
        }
        if Self.isRunning("com.apple.Terminal"), let s = Shell.osascript(Self.terminalScript) {
            Self.parse(s, app: "Terminal", into: &out)
        }
        cached = out
        return out
    }

    static func reveal(_ tab: TabInfo) {
        DispatchQueue.global().async {
            if tab.app == "iTerm2", let id = tab.sessionId {
                _ = Shell.osascript("""
                tell application "iTerm2"
                  repeat with w in windows
                    repeat with t in tabs of w
                      repeat with s in sessions of t
                        if unique id of s is "\(id)" then
                          tell w to select
                          tell t to select
                          tell s to select
                          activate
                          return
                        end if
                      end repeat
                    end repeat
                  end repeat
                end tell
                """)
            } else if tab.app == "Terminal" {
                _ = Shell.osascript("""
                tell application "Terminal"
                  set w to window \(tab.window)
                  set selected tab of w to tab \(tab.tab) of w
                  set index of w to 1
                  activate
                end tell
                """)
            }
        }
    }

    private static func isRunning(_ bundleId: String) -> Bool {
        !NSRunningApplication.runningApplications(withBundleIdentifier: bundleId).isEmpty
    }

    private static func parse(_ s: String, app: String, into out: inout [String: TabInfo]) {
        for line in s.split(separator: "\n") {
            let f = line.split(separator: "\t", omittingEmptySubsequences: false).map(String.init)
            guard f.count >= 5 else { continue }
            let tty = f[0].replacingOccurrences(of: "/dev/", with: "")
            guard !tty.isEmpty else { continue }
            out[tty] = TabInfo(tty: tty, name: f[2].isEmpty ? tty : f[2], sessionId: f[1].isEmpty ? nil : f[1],
                               window: Int(f[3]) ?? 0, tab: Int(f[4]) ?? 0, app: app)
        }
    }

    // "tab" is a class name in both dictionaries, so the separator lives in a variable.
    private static let itermScript = """
    set sep to (ASCII character 9)
    set out to ""
    tell application "iTerm2"
      set wi to 0
      repeat with w in windows
        set wi to wi + 1
        set ti to 0
        repeat with t in tabs of w
          set ti to ti + 1
          repeat with s in sessions of t
            set out to out & (tty of s) & sep & (unique id of s) & sep & (name of s) & sep & wi & sep & ti & linefeed
          end repeat
        end repeat
      end repeat
    end tell
    return out
    """

    private static let terminalScript = """
    set sep to (ASCII character 9)
    set out to ""
    tell application "Terminal"
      set wi to 0
      repeat with w in windows
        set wi to wi + 1
        set ti to 0
        repeat with t in tabs of w
          set ti to ti + 1
          set out to out & (tty of t) & sep & "" & sep & (custom title of t) & sep & wi & sep & ti & linefeed
        end repeat
      end repeat
    end tell
    return out
    """
}

// MARK: - Containers

struct ContainerStat {
    let id: String
    let name: String
    let image: String
    let status: String
    let project: String?
    let cpu: Double
    let mem: String
}

final class Docker {
    static let binary: String? = [
        "/usr/local/bin/docker", "/opt/homebrew/bin/docker",
        NSHomeDirectory() + "/.orbstack/bin/docker",
        "/Applications/Docker.app/Contents/Resources/bin/docker",
    ].first { FileManager.default.isExecutableFile(atPath: $0) }

    private var cache: [ContainerStat] = []
    private var fetchedAt = Date.distantPast
    private var busy = false
    private let lock = NSLock()

    /// Returns the last known containers and refreshes them in the background (docker stats takes ~2s).
    func current(active: Bool) -> [ContainerStat] {
        lock.lock(); defer { lock.unlock() }
        guard active else { cache = []; return [] }
        if !busy, Date().timeIntervalSince(fetchedAt) > 12 {
            busy = true
            DispatchQueue.global(qos: .utility).async {
                let r = Docker.fetch()
                self.lock.lock()
                self.cache = r
                self.fetchedAt = Date()
                self.busy = false
                self.lock.unlock()
            }
        }
        return cache
    }

    func invalidate() {
        lock.lock(); fetchedAt = .distantPast; lock.unlock()
    }

    private static func fetch() -> [ContainerStat] {
        guard let bin = binary,
              let ps = Shell.run(bin, ["ps", "--format",
                                       "{{.ID}}\t{{.Names}}\t{{.Image}}\t{{.Status}}\t{{.Label \"com.docker.compose.project\"}}"])
        else { return [] }
        let stats = Shell.run(bin, ["stats", "--no-stream", "--format", "{{.ID}}\t{{.CPUPerc}}\t{{.MemUsage}}"], timeout: 15) ?? ""
        var usage: [String: (cpu: Double, mem: String)] = [:]
        for line in stats.split(separator: "\n") {
            let f = line.split(separator: "\t", omittingEmptySubsequences: false).map(String.init)
            guard f.count >= 3 else { continue }
            usage[String(f[0].prefix(12))] = (Double(f[1].replacingOccurrences(of: "%", with: "")) ?? 0, f[2])
        }
        return ps.split(separator: "\n").compactMap { line in
            let f = line.split(separator: "\t", omittingEmptySubsequences: false).map(String.init)
            guard f.count >= 5 else { return nil }
            let id = String(f[0].prefix(12))
            let u = usage[id]
            return ContainerStat(id: id, name: f[1], image: f[2], status: f[3],
                                 project: f[4].isEmpty ? nil : f[4], cpu: u?.cpu ?? 0, mem: u?.mem ?? "")
        }
    }
}
