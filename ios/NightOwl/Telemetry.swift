import Foundation
import MetricKit
import NightOwlAnalysis
import UIKit
import UserNotifications

// The app's diagnostics and remote control, so the Mac can see and steer what
// the phone does without anyone looking at the screen.
//
//  - Log: every event as one JSON line in Application Support/logs/events.jsonl,
//    uploaded to the Pi (~/nightowl/phone/log.jsonl) every few seconds.
//  - Remote: polls the Pi for commands queued from the Mac and answers them.
//  - The Mac side is analysis/owl-phone (logs, send, diag, pull, launch, install).

private var appSupport: URL {
    FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
}

enum Log {
    static var dir: URL { appSupport.appendingPathComponent("logs") }
    static var url: URL { dir.appendingPathComponent("events.jsonl") }
    /// Tells this launch's events apart from the last one's.
    static let launch = String(UUID().uuidString.prefix(6))
    private static let queue = DispatchQueue(label: "com.waleedrizwan.NightOwl.log")
    nonisolated(unsafe) private static var seq = 0
    private static let maxBytes = 10 << 20         // then events.jsonl → events.1.jsonl
    private static let maxLine = 200 << 10         // a bigger event is cut short
    private static let offsetKey = "logUploadedOffset"
    private static let stampFormat: ISO8601DateFormatter = {
        let f = ISO8601DateFormatter()
        f.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        f.timeZone = .current
        return f
    }()

    /// One event. Every event also says how hot the phone is (th) and whether
    /// Low Power Mode is on (lp): the two things that slow the analysis most.
    static func event(_ kind: String, _ fields: [String: Any] = [:]) {
        var e: [String: Any] = [:]
        for (k, v) in fields { e[k] = jsonSafe(v) }
        e["kind"] = kind
        e["t"] = stampFormat.string(from: .now)
        e["launch"] = launch
        e["th"] = Telemetry.thermal(ProcessInfo.processInfo.thermalState)
        e["lp"] = ProcessInfo.processInfo.isLowPowerModeEnabled
        let snapshot = e
        queue.async {
            var e = snapshot
            seq += 1
            e["seq"] = seq
            guard JSONSerialization.isValidJSONObject(e),
                  var data = try? JSONSerialization.data(withJSONObject: e, options: [.sortedKeys]) else { return }
            if data.count > maxLine {
                data = (try? JSONSerialization.data(withJSONObject: [
                    "kind": kind, "t": e["t"] ?? "", "launch": launch, "seq": seq, "truncated": true,
                    "head": String(decoding: data.prefix(maxLine), as: UTF8.self)])) ?? Data()
            }
            print("[log] \(String(decoding: data, as: UTF8.self))")
            append(data + Data("\n".utf8))
        }
    }

    /// Only what JSONSerialization takes: anything else raises an Objective-C
    /// exception, which `try?` can't catch and which crashes the app.
    static func jsonSafe(_ v: Any) -> Any {
        let mirror = Mirror(reflecting: v)
        if mirror.displayStyle == .optional {
            return mirror.children.first.map { jsonSafe($0.value) } ?? NSNull()
        }
        switch v {
        case let d as Double: return d.isFinite ? d : "\(d)"
        case let f as Float: return f.isFinite ? Double(f) : "\(f)"
        case let s as String: return s
        case let b as Bool: return b
        case let i as Int: return i
        case let i as Int64: return i
        case let d as Date: return stampFormat.string(from: d)
        case let a as [Any]: return a.map(jsonSafe)
        case let m as [String: Any]: return m.mapValues(jsonSafe)
        case let n as NSNumber: return n
        case is NSNull: return v
        default: return String(describing: v)
        }
    }

    private static func append(_ line: Data) {
        let fm = FileManager.default
        try? fm.createDirectory(at: dir, withIntermediateDirectories: true)
        if let size = (try? fm.attributesOfItem(atPath: url.path)[.size] as? Int), size > maxBytes {
            let old = dir.appendingPathComponent("events.1.jsonl")
            try? fm.removeItem(at: old)
            try? fm.moveItem(at: url, to: old)
            UserDefaults.standard.set(0, forKey: offsetKey)
        }
        if let h = try? FileHandle(forWritingTo: url) {
            _ = try? h.seekToEnd(); try? h.write(contentsOf: line); try? h.close()
        } else {
            try? line.write(to: url)
        }
    }

    /// Sends the Pi what it hasn't had yet, ~512 KB at a time. Events wait in the
    /// file while the Pi is out of reach, so nothing is lost to a dropped upload.
    @discardableResult
    static func upload(to pi: PiClient) async -> Int {
        var sent = 0
        for _ in 0..<20 {
            guard let (body, end, n) = queue.sync(execute: pending) else { return sent }
            do {
                _ = try await pi.raw("log", method: "POST", json: body, timeout: 30)
                queue.sync { UserDefaults.standard.set(end, forKey: offsetKey) }
                sent += n
            } catch {
                return sent
            }
        }
        return sent
    }

    private static func pending() -> (Data, Int, Int)? {
        guard let h = try? FileHandle(forReadingFrom: url) else { return nil }
        defer { try? h.close() }
        let size = Int((try? h.seekToEnd()) ?? 0)
        var start = UserDefaults.standard.integer(forKey: offsetKey)
        if start > size { start = 0 }
        guard size > start else { return nil }
        try? h.seek(toOffset: UInt64(start))
        guard let data = try? h.read(upToCount: 512 << 10), let nl = data.lastIndex(of: 10) else { return nil }
        let lines = data[data.startIndex..<nl].split(separator: 10)
        var body = Data(#"{"events":["#.utf8)
        body.append(Data(lines.joined(separator: [UInt8(ascii: ",")])))
        body.append(Data("]}".utf8))
        return (body, start + (nl - data.startIndex) + 1, lines.count)
    }
}

enum Telemetry {
    static func thermal(_ s: ProcessInfo.ThermalState) -> String {
        switch s {
        case .nominal: "nominal"
        case .fair: "fair"
        case .serious: "serious"
        case .critical: "critical"
        @unknown default: "unknown"
        }
    }

    /// The app and the phone, once per launch.
    @MainActor
    static func about() -> [String: Any] {
        let b = Bundle.main
        var sys = utsname()
        uname(&sys)
        let model = withUnsafeBytes(of: &sys.machine) { String(decoding: $0.prefix { $0 != 0 }, as: UTF8.self) }
        let built = (try? FileManager.default.attributesOfItem(atPath: b.executablePath ?? "")[.modificationDate]) as? Date
        return [
            "version": b.infoDictionary?["CFBundleShortVersionString"] ?? "?",
            "build": b.infoDictionary?["CFBundleVersion"] ?? "?",
            "built": built as Any,
            "ios": UIDevice.current.systemVersion,
            "model": model,
            "cpus": ProcessInfo.processInfo.activeProcessorCount,
            "ramGB": Double(ProcessInfo.processInfo.physicalMemory) / 1e9,
            "args": Array(CommandLine.arguments.dropFirst()),
        ]
    }

    /// What can slow or stop the work, right now.
    @MainActor
    static func env() -> [String: Any] {
        UIDevice.current.isBatteryMonitoringEnabled = true
        var usage = rusage()
        getrusage(RUSAGE_SELF, &usage)
        let cpu = Double(usage.ru_utime.tv_sec + usage.ru_stime.tv_sec)
            + Double(usage.ru_utime.tv_usec + usage.ru_stime.tv_usec) / 1e6
        let app = UIApplication.shared
        var out: [String: Any] = [
            "app": appState(app.applicationState),
            "battery": Double(UIDevice.current.batteryLevel),
            "power": batteryState(UIDevice.current.batteryState),
            "memMB": memoryMB(),
            "cpuSec": (cpu * 10).rounded() / 10,
            "uptimeSec": Int(ProcessInfo.processInfo.systemUptime),
        ]
        if app.applicationState != .active, app.backgroundTimeRemaining < 1e6 {
            out["bgRemainingSec"] = Int(app.backgroundTimeRemaining)
        }
        if let free = try? URL(fileURLWithPath: NSHomeDirectory())
            .resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey]).volumeAvailableCapacityForImportantUsage {
            out["diskFreeGB"] = (Double(free) / 1e8).rounded() / 10
        }
        if let job = Store.shared.job {
            out["job"] = ["step": job.step, "stage": job.stage, "overall": (job.overall * 1000).rounded() / 1000,
                          "runningSec": Int(Date.now.timeIntervalSince(job.started)),
                          "stalledSec": Int(Date.now.timeIntervalSince(job.lastProgress)),
                          "background": job.inBackground]
        }
        return out
    }

    /// The calling thread's QoS class, as the scheduler sees it.
    static func qos() -> String {
        switch qos_class_self() {
        case QOS_CLASS_USER_INTERACTIVE: "userInteractive"
        case QOS_CLASS_USER_INITIATED: "userInitiated"
        case QOS_CLASS_DEFAULT: "default"
        case QOS_CLASS_UTILITY: "utility"
        case QOS_CLASS_BACKGROUND: "background"
        default: "unspecified"
        }
    }

    static func memoryMB() -> Double {
        var info = task_vm_info_data_t()
        var count = mach_msg_type_number_t(MemoryLayout<task_vm_info_data_t>.size / MemoryLayout<natural_t>.size)
        let r = withUnsafeMutablePointer(to: &info) {
            $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) { task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), $0, &count) }
        }
        return r == KERN_SUCCESS ? (Double(info.phys_footprint) / 1e5).rounded() / 10 : -1
    }

    static func appState(_ s: UIApplication.State) -> String {
        switch s { case .active: "active"; case .inactive: "inactive"; case .background: "background"; @unknown default: "?" }
    }

    static func batteryState(_ s: UIDevice.BatteryState) -> String {
        switch s { case .charging: "charging"; case .full: "full"; case .unplugged: "unplugged"; default: "unknown" }
    }

    private static let metrics = Metrics()

    /// Logs every change iOS tells us about, and how the last launch ended.
    @MainActor
    static func start() {
        let d = UserDefaults.standard
        if let last = d.object(forKey: "aliveAt") as? Date {
            Log.event("previous.launch", ["lastAlive": last, "lastLaunch": d.string(forKey: "aliveLaunch") ?? "?",
                                          "lastJob": d.string(forKey: "aliveJob") ?? "none",
                                          "endedCleanly": d.bool(forKey: "aliveClean")])
        }
        Log.event("launch", about().merging(env()) { a, _ in a })
        noteAlive(clean: false)

        let nc = NotificationCenter.default
        let watched: [(Notification.Name, String)] = [
            (ProcessInfo.thermalStateDidChangeNotification, "thermal.changed"),
            (.NSProcessInfoPowerStateDidChange, "lowpower.changed"),
            (UIApplication.didReceiveMemoryWarningNotification, "memory.warning"),
            (UIApplication.didEnterBackgroundNotification, "app.background"),
            (UIApplication.willEnterForegroundNotification, "app.foreground"),
            (UIApplication.didBecomeActiveNotification, "app.active"),
            (UIApplication.willResignActiveNotification, "app.inactive"),
            (UIApplication.willTerminateNotification, "app.terminate"),
            (UIDevice.batteryStateDidChangeNotification, "battery.changed"),
        ]
        for (name, kind) in watched {
            nc.addObserver(forName: name, object: nil, queue: .main) { _ in
                MainActor.assumeIsolated {
                    Log.event(kind, env())
                    if kind == "app.terminate" { noteAlive(clean: true) }
                    if kind == "app.background" { Remote.flushNow("background") }
                }
            }
        }
        MXMetricManager.shared.add(metrics)
    }

    /// For the next launch's "previous.launch": a run that stops without a clean
    /// end and with a job going was most likely killed by iOS (memory, heat).
    @MainActor
    static func noteAlive(clean: Bool) {
        let d = UserDefaults.standard
        d.set(Date.now, forKey: "aliveAt")
        d.set(Log.launch, forKey: "aliveLaunch")
        d.set(Store.shared.job.map { "\($0.stage) (\(Int($0.overall * 100))%)" }, forKey: "aliveJob")
        d.set(clean, forKey: "aliveClean")
    }

    /// Crashes, hangs, CPU and disk-write exceptions iOS reports (MetricKit).
    final class Metrics: NSObject, MXMetricManagerSubscriber {
        func didReceive(_ payloads: [MXDiagnosticPayload]) {
            for p in payloads {
                let json = (try? JSONSerialization.jsonObject(with: p.jsonRepresentation())) ?? [:]
                Log.event("metrickit.diagnostic", ["payload": json])
            }
        }
        func didReceive(_ payloads: [MXMetricPayload]) {
            for p in payloads {
                let json = (try? JSONSerialization.jsonObject(with: p.jsonRepresentation())) ?? [:]
                Log.event("metrickit.metrics", ["payload": json])
            }
        }
    }
}

/// Commands from the Mac (analysis/owl-phone send …), queued on the Pi.
@MainActor
enum Remote {
    private static var handled = Set<String>()
    private static var started = false

    /// For as long as the app runs: heartbeat, log upload, command poll.
    static func run() async {
        guard !started else { return }
        started = true
        Telemetry.start()
        var lastBeat = Date.distantPast
        while !Task.isCancelled {
            let store = Store.shared
            if Date.now.timeIntervalSince(lastBeat) >= (store.job != nil ? 15 : 60) {
                Log.event("hb", Telemetry.env())
                Telemetry.noteAlive(clean: false)
                lastBeat = .now
            }
            if let pi = store.pi {
                await Log.upload(to: pi)
                await poll(pi)
            }
            try? await Task.sleep(for: .seconds(5))
        }
    }

    /// Upload now, with a little background time asked for: iOS suspends the
    /// app soon after it leaves the screen or a job ends, and the last events
    /// would otherwise wait until it's next opened.
    static func flushNow(_ why: String) {
        guard let pi = Store.shared.pi else { return }
        let app = UIApplication.shared
        var id = UIBackgroundTaskIdentifier.invalid
        id = app.beginBackgroundTask(withName: "Upload log") { app.endBackgroundTask(id); id = .invalid }
        Task { @MainActor in
            let n = await Log.upload(to: pi)
            print("[log] flushed \(n) events (\(why))")
            if id != .invalid { app.endBackgroundTask(id); id = .invalid }
        }
    }

    private static func poll(_ pi: PiClient) async {
        guard let data = try? await pi.raw("commands", timeout: 10),
              let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let cmds = obj["commands"] as? [[String: Any]] else { return }
        for c in cmds {
            guard let id = c["id"] as? String, let name = c["cmd"] as? String, !handled.contains(id) else { continue }
            handled.insert(id)
            let args = c["args"] as? [String: Any] ?? [:]
            Log.event("cmd", ["id": id, "cmd": name, "args": args])
            Task { @MainActor in
                let t0 = Date()
                let (ok, result) = await execute(name, args)
                Log.event("cmd.done", ["id": id, "cmd": name, "ok": ok, "sec": Date.now.timeIntervalSince(t0)])
                let answer = Log.jsonSafe(["ok": ok, "result": result])
                let body = JSONSerialization.isValidJSONObject(answer)
                    ? (try? JSONSerialization.data(withJSONObject: answer)) ?? Data() : Data(#"{"ok":false,"result":"unencodable"}"#.utf8)
                _ = try? await pi.raw("commands/\(id)", method: "POST", json: body, timeout: 30)
                await Log.upload(to: pi)
            }
        }
    }

    static let help: [String: String] = [
        "ping": "answers pong",
        "diag": "app, phone, job, settings and cached files",
        "analyze": "run \"I'm up\" now; stop=true also stops the Pi's recording first; background=false: no iOS background task (app must stay open)",
        "cancel": "stop the running analysis",
        "refresh": "re-read nights.json and the Pi's status",
        "start-recording": "the Pi records now (until=HH:MM, else the scheduled end)",
        "schedule": "auto=true start=HH:MM end=HH:MM",
        "clear": "what=checkpoints|audio|phone-night [night=YYYY-MM-DD]",
        "bench": "time the analysis of the cached night's first files: files=2 units=cpu|all priority=background|utility|medium|high",
        "defaults": "op=get|set|remove key=… value=…",
        "ls": "path=… (inside the app's container)",
        "cat": "path=… [bytes=65536] (the end of a file)",
        "rm": "path=… (inside the app's container)",
        "open": "night=YYYY-MM-DD: show it",
        "notify": "title=… body=…: a local notification",
        "help": "this list",
    ]

    private static func execute(_ name: String, _ a: [String: Any]) async -> (Bool, Any) {
        let store = Store.shared
        switch name {
        case "ping":
            return (true, "pong")
        case "help":
            return (true, help)
        case "diag":
            return (true, diag())
        case "analyze":
            guard store.pi != nil else { return (false, "no Pi set up") }
            guard store.job == nil else { return (false, "already running: \(store.job!.stage)") }
            let stop = bool(a["stop"])
            let bg = a["background"].map(bool) ?? true
            Task { @MainActor in await store.analyzeOnPhone(stopFirst: stop, allowBackground: bg) }
            return (true, "started (stopFirst=\(stop), background task=\(bg)); follow it with: owl-phone logs -f")
        case "cancel":
            return store.cancelJob() ? (true, "cancelling") : (false, "nothing running")
        case "refresh":
            await store.refresh()
            await store.refreshPiStatus()
            return (true, ["nights": store.nights.count, "latest": store.latest?.dir ?? "none", "error": store.error ?? ""])
        case "start-recording":
            await store.startRecording()
            return (store.piStatus?.recording == true, ["recording": store.piStatus?.recording ?? false, "error": store.error ?? ""])
        case "schedule":
            let cur = store.piStatus?.schedule ?? Store.cachedSchedule
            let s = PiClient.Schedule(auto: a["auto"].map(bool) ?? cur.auto,
                                      start: a["start"] as? String ?? cur.start, end: a["end"] as? String ?? cur.end)
            return (true, await store.saveSchedule(s))
        case "clear":
            return clear(a)
        case "bench":
            let prio: TaskPriority? = switch (a["priority"] as? String)?.lowercased() {
            case "background": .background
            case "utility", "low": .utility
            case "medium": .medium
            case "userinitiated", "high": .userInitiated
            default: nil
            }
            return await bench(files: int(a["files"]) ?? 2, allUnits: (a["units"] as? String) == "all", priority: prio)
        case "defaults":
            let d = UserDefaults.standard
            guard let key = a["key"] as? String else {
                return (true, d.dictionaryRepresentation().filter { !$0.key.hasPrefix("Apple") && !$0.key.hasPrefix("NS") }
                    .mapValues { String(describing: $0) })
            }
            switch a["op"] as? String ?? "get" {
            case "set": d.set(a["value"], forKey: key); return (true, "set \(key)")
            case "remove": d.removeObject(forKey: key); return (true, "removed \(key)")
            default: return (true, d.object(forKey: key).map { String(describing: $0) } ?? NSNull())
            }
        case "ls":
            guard let url = inContainer(a["path"] as? String ?? "") else { return (false, "outside the container") }
            let fm = FileManager.default
            let items = (try? fm.contentsOfDirectory(at: url, includingPropertiesForKeys: [.fileSizeKey, .contentModificationDateKey, .isDirectoryKey])) ?? []
            return (true, items.sorted { $0.lastPathComponent < $1.lastPathComponent }.map { u -> [String: Any] in
                let v = try? u.resourceValues(forKeys: [.fileSizeKey, .contentModificationDateKey, .isDirectoryKey])
                return ["name": u.lastPathComponent + (v?.isDirectory == true ? "/" : ""), "bytes": v?.fileSize ?? 0,
                        "modified": v?.contentModificationDate.map { ISO8601DateFormatter().string(from: $0) } ?? ""]
            })
        case "cat":
            guard let url = inContainer(a["path"] as? String ?? ""), let h = try? FileHandle(forReadingFrom: url) else {
                return (false, "can't open it")
            }
            defer { try? h.close() }
            let size = (try? h.seekToEnd()) ?? 0
            let want = UInt64(min(int(a["bytes"]) ?? 65536, 1 << 20))
            try? h.seek(toOffset: size > want ? size - want : 0)
            return (true, String(decoding: (try? h.readToEnd()) ?? Data(), as: UTF8.self))
        case "rm":
            guard let url = inContainer(a["path"] as? String ?? ""), url.path != NSHomeDirectory() else {
                return (false, "outside the container")
            }
            do { try FileManager.default.removeItem(at: url); return (true, "removed") } catch { return (false, "\(error)") }
        case "open":
            store.openNight = a["night"] as? String
            return (true, "opened \(store.openNight ?? "nothing")")
        case "notify":
            let content = UNMutableNotificationContent()
            content.title = a["title"] as? String ?? "Night Owl"
            content.body = a["body"] as? String ?? "Test from the Mac"
            try? await UNUserNotificationCenter.current().add(UNNotificationRequest(identifier: UUID().uuidString, content: content, trigger: nil))
            return (true, "sent")
        default:
            return (false, "unknown command \(name); try help")
        }
    }

    private static func diag() -> [String: Any] {
        let store = Store.shared
        let fm = FileManager.default
        let cached = ((try? fm.contentsOfDirectory(at: Store.audioRoot, includingPropertiesForKeys: nil)) ?? []).map { d -> [String: Any] in
            let files = (try? fm.contentsOfDirectory(atPath: d.path)) ?? []
            let ck = (try? fm.contentsOfDirectory(atPath: d.appendingPathComponent(".analysis").path)) ?? []
            return ["night": d.lastPathComponent, "wav": files.filter { $0.hasSuffix(".wav") }.count,
                    "verified": files.filter { $0.hasSuffix(".ok") }.count, "partial": files.filter { $0.hasSuffix(".part") }.count,
                    "humCheckpoints": ck.filter { $0.hasSuffix(".tones.plist") }.count,
                    "listenCheckpoints": ck.filter { $0.hasSuffix(".part.plist") }.count]
        }
        var out = Telemetry.about().merging(Telemetry.env()) { a, _ in a }
        out["store"] = [
            "hasPi": store.hasPi, "piHost": store.piHost, "hasFolder": store.hasFolder,
            "nights": store.nights.count, "latest": store.latest?.dir ?? "none",
            "phoneNights": store.phoneNights.map(\.dir).suffix(10).map { $0 },
            "error": store.error ?? "", "wokeAt": store.wokeAt as Any,
            "phoneRunUnfinished": store.phoneRunUnfinished, "hasTodaysNight": store.hasTodaysNight,
            "piStatus": store.piStatus.map { ["recording": $0.recording, "today": $0.today, "mic": $0.mic as Any] } as Any,
        ]
        out["cachedNights"] = cached
        if #available(iOS 26, *) { out["lastBackgroundRefusal"] = ContinuedJob.lastRefusal ?? "none" }
        return out
    }

    private static func clear(_ a: [String: Any]) -> (Bool, Any) {
        let fm = FileManager.default
        let nights = ((try? fm.contentsOfDirectory(at: Store.audioRoot, includingPropertiesForKeys: nil)) ?? [])
            .filter { a["night"] == nil || $0.lastPathComponent == a["night"] as? String }
        switch a["what"] as? String {
        case "checkpoints":
            for n in nights { try? fm.removeItem(at: n.appendingPathComponent(".analysis")) }
            return (true, "cleared checkpoints of \(nights.map(\.lastPathComponent))")
        case "audio":
            for n in nights { try? fm.removeItem(at: n) }
            return (true, "removed \(nights.map(\.lastPathComponent))")
        case "phone-night":
            guard let night = a["night"] as? String else { return (false, "which night?") }
            Store.shared.removePhoneNight(night)
            return (true, "removed the phone's report of \(night)")
        default:
            return (false, "what=checkpoints|audio|phone-night")
        }
    }

    /// The real analysis of the cached night's first few files, from scratch, timed
    /// file by file: how fast this phone is right now (heat, Low Power Mode).
    private static func bench(files n: Int, allUnits: Bool, priority: TaskPriority?) async -> (Bool, Any) {
        let fm = FileManager.default
        guard let night = ((try? fm.contentsOfDirectory(at: Store.audioRoot, includingPropertiesForKeys: nil)) ?? [])
            .sorted(by: { $0.lastPathComponent < $1.lastPathComponent }).last else { return (false, "no night cached") }
        let wavs = ((try? fm.contentsOfDirectory(atPath: night.path)) ?? []).filter { $0.hasSuffix(".wav") }.sorted().prefix(max(1, n))
        let dir = fm.temporaryDirectory.appendingPathComponent("bench-\(UUID().uuidString.prefix(6))")
        try? fm.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: dir) }
        for w in wavs { try? fm.linkItem(at: night.appendingPathComponent(w), to: dir.appendingPathComponent(w)) }
        let before = Telemetry.env()
        let t0 = Date()
        do {
            let r = try await Task.detached(priority: priority) {
                Log.event("bench.start", ["night": night.lastPathComponent, "files": wavs.count, "units": allUnits ? "all" : "cpu",
                                          "priority": "\(Task.currentPriority)", "qos": Telemetry.qos()])
                return try await Analyzer(workers: 2, computeUnits: allUnits ? .all : .cpuOnly)
                    .analyze(night: dir, trace: { ev, f in Log.event("bench." + ev, f) })
            }.value
            let sec = Date.now.timeIntervalSince(t0)
            let out: [String: Any] = ["files": wavs.count, "sec": sec, "secPerFile": sec / Double(wavs.count),
                                      "frames": r.frames.count, "before": before, "after": Telemetry.env()]
            Log.event("bench.done", out)
            return (true, out)
        } catch {
            Log.event("bench.failed", ["error": "\(error)"])
            return (false, "\(error)")
        }
    }

    private static func inContainer(_ path: String) -> URL? {
        let home = URL(fileURLWithPath: NSHomeDirectory()).standardizedFileURL
        let url = home.appendingPathComponent(path).standardizedFileURL
        return url.path.hasPrefix(home.path) ? url : nil
    }

    private static func bool(_ v: Any?) -> Bool {
        switch v {
        case let b as Bool: b
        case let s as String: ["1", "true", "yes"].contains(s.lowercased())
        case let i as Int: i != 0
        default: false
        }
    }

    private static func int(_ v: Any?) -> Int? {
        switch v {
        case let i as Int: i
        case let s as String: Int(s)
        case let d as Double: Int(d)
        default: nil
        }
    }
}
