// Orchestrator.swift — detects and drives the full stack: Apple `container`
// runtime, container NAT networking, the Frigate image, Ollama (local AI),
// and our ANE detector.
import Foundation

struct Shell {
    @discardableResult
    static func run(_ cmd: String, timeout: TimeInterval = 30) -> (code: Int32, out: String) {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/bin/bash")
        p.arguments = ["-lc", cmd]
        let pipe = Pipe()
        p.standardOutput = pipe
        p.standardError = pipe
        do { try p.run() } catch { return (-1, "spawn failed: \(error)") }
        let deadline = Date().addingTimeInterval(timeout)
        while p.isRunning && Date() < deadline { usleep(50_000) }
        if p.isRunning { p.terminate() }
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        return (p.terminationStatus, String(data: data, encoding: .utf8) ?? "")
    }

    static func which(_ tool: String) -> String? {
        let r = run("command -v \(tool) || true", timeout: 5)
        let path = r.out.trimmingCharacters(in: .whitespacesAndNewlines)
        if !path.isEmpty { return path }
        for p in ["/usr/local/bin/\(tool)", "/opt/homebrew/bin/\(tool)"] {
            if FileManager.default.isExecutableFile(atPath: p) { return p }
        }
        return nil
    }

    /// Run a privileged shell command via one Authorization prompt.
    @discardableResult
    static func runAdmin(_ script: String) -> (code: Int32, out: String) {
        let escaped = script
            .replacingOccurrences(of: "\\", with: "\\\\")
            .replacingOccurrences(of: "\"", with: "\\\"")
        let osa = "do shell script \"\(escaped)\" with administrator privileges"
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/usr/bin/osascript")
        p.arguments = ["-e", osa]
        let pipe = Pipe()
        p.standardOutput = pipe
        p.standardError = pipe
        do { try p.run() } catch { return (-1, "spawn failed: \(error)") }
        p.waitUntilExit()
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        return (p.terminationStatus, String(data: data, encoding: .utf8) ?? "")
    }
}

struct StackStatus {
    var macOSMajor = 0
    var macOSCompatible = false        // Apple `container` needs macOS 26+
    var containerCLI = false
    var containerVersion: String? = nil
    var containerSystemUp = false
    var natConfigured = false
    var imagePresent = false
    var frigateRunning = false
    var frigateHealthy = false
    var frigateURL = "https://localhost:8971"
    var ollamaInstalled = false
    var ollamaModelPresent = false
    var detectorRunning = false
    var camerasTotal = 0               // from /api/stats (0 = stats unavailable)
    var camerasActive = 0              // cameras with camera_fps > 0
    var statsChecked = false           // whether /api/stats was reachable
    var notes: [String] = []
}

/// Deep health from Frigate's internal (unauthenticated) API on :5000,
/// reached via `container exec` — the HTTPS UI answering 200 only proves
/// nginx is alive, not that any camera is streaming.
struct FrigateHealth {
    var reachable = false
    var totalCams = 0
    var activeCams = 0
    var detectorOK = false
}

final class Orchestrator {
    let store = ConfigStore.shared
    var onProgress: ((String) -> Void)?

    private let natPlistPath = "/Library/LaunchDaemons/com.frigateane.nat.plist"
    private let natConfPath  = "/etc/pf.anchors/frigateane-nat.conf"

    private func log(_ s: String) {
        FileLog.write(s)
        DispatchQueue.main.async { self.onProgress?(s + "\n") }
    }

    private var lastStackSummary = ""

    private var networkingDir: URL { Bundle.main.resourceURL!.appendingPathComponent("networking") }

    /// NAT is "configured" if ANY frigate NAT install is present — this app's
    /// com.frigateane.nat OR a manual setup's (e.g. com.frigate.nat + its pf
    /// anchor). Only checking our own plist showed ✕ on working manual setups.
    func natInstalled() -> Bool {
        let fm = FileManager.default
        if fm.fileExists(atPath: natPlistPath) { return true }
        if let items = try? fm.contentsOfDirectory(atPath: "/Library/LaunchDaemons"),
           items.contains(where: { $0.lowercased().contains("frigate") && $0.lowercased().contains("nat") }) {
            return true
        }
        if let anchors = try? fm.contentsOfDirectory(atPath: "/etc/pf.anchors"),
           anchors.contains(where: { $0.lowercased().contains("frigate") && $0.lowercased().contains("nat") }) {
            return true
        }
        return false
    }

    /// The frigate container's IP on the Apple-container bridge (from `container list`).
    func frigateIP() -> String? {
        let out = Shell.run("container list 2>/dev/null | grep -i frigate | grep -oE '([0-9]{1,3}\\.){3}[0-9]{1,3}' | head -1", timeout: 8)
            .out.trimmingCharacters(in: .whitespacesAndNewlines)
        return out.isEmpty ? nil : out
    }

    /// Best URL for the Frigate UI: container IP if running, else localhost.
    func frigateUIURL(_ done: @escaping (String) -> Void) {
        DispatchQueue.global().async {
            let ip = self.frigateIP() ?? "localhost"
            DispatchQueue.main.async { done("https://\(ip):8971") }
        }
    }

    /// Probe for a Scrypted server (default management ports) on the given host.
    func detectScrypted(host: String, _ done: @escaping (Bool, String?) -> Void) {
        DispatchQueue.global().async {
            let h = host.isEmpty ? "localhost" : host
            for port in [10443, 11080] {     // Scrypted: https mgmt / http
                let scheme = port == 10443 ? "https" : "http"
                let code = Shell.run("curl -sk -o /dev/null -w '%{http_code}' --max-time 3 \(scheme)://\(h):\(port) || true", timeout: 6)
                    .out.trimmingCharacters(in: .whitespacesAndNewlines)
                if !code.isEmpty && code != "000" {
                    DispatchQueue.main.async { done(true, "\(scheme)://\(h):\(port)") }
                    return
                }
            }
            DispatchQueue.main.async { done(false, nil) }
        }
    }

    // MARK: adopt an existing (manual / gist) setup

    /// Where a manual "gist" setup typically keeps its Frigate config.
    var existingConfigPath: String { NSString(string: "~/frigate/config/config.yaml").expandingTildeInPath }
    func hasExistingConfig() -> Bool { FileManager.default.fileExists(atPath: existingConfigPath) }

    /// The ONLY launch agents the manual gist installs that actually conflict
    /// with this app (they supervise the detector + container). Anything else
    /// under com.frigate.* is the user's own automation — never touch it by
    /// default (v1.3.0 swept up unrelated agents like genaibridge on one setup).
    static let takeoverAllowlist = ["com.frigate.detector", "com.frigate.watch"]

    /// Manifest of what we disabled, so it can be undone (Restore Manual Setup).
    var undoManifestURL: URL { store.supportDir.appendingPathComponent("undo.json") }
    var hasUndoManifest: Bool { FileManager.default.fileExists(atPath: undoManifestURL.path) }

    /// Import cameras / MQTT / model from an existing Frigate `config.yaml` into app settings.
    func importFrigateConfig(from path: String, _ done: @escaping (Bool, Int) -> Void) {
        DispatchQueue.global().async {
            let res = Bundle.main.resourceURL!.appendingPathComponent("engine")
            let py = res.appendingPathComponent("python/bin/python3").path
            let script = res.appendingPathComponent("detector/yaml2json.py").path
            let r = Shell.run("'\(py)' '\(script)' '\(path)'", timeout: 20)
            guard let data = r.out.data(using: .utf8),
                  let obj = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any], !obj.isEmpty else {
                self.log("Couldn't read that file — it needs to be a valid Frigate config.yaml.")
                DispatchQueue.main.async { done(false, 0) }; return
            }
            // go2rtc streams hold the real camera URLs
            var streams: [String: String] = [:]
            if let g = obj["go2rtc"] as? [String: Any], let st = g["streams"] as? [String: Any] {
                for (name, val) in st {
                    var url = (val as? [Any])?.first as? String ?? (val as? String ?? "")
                    url = url.replacingOccurrences(of: "ffmpeg:", with: "")
                    if let h = url.firstIndex(of: "#") { url = String(url[..<h]) }
                    streams[name] = url.trimmingCharacters(in: .whitespaces)
                }
            }
            var cams: [CameraConfig] = []
            if let cameras = obj["cameras"] as? [String: Any] {
                for (name, cfgAny) in cameras {
                    var cam = CameraConfig(); cam.name = name
                    cam.streamURL = streams[name] ?? ""
                    cam.subStreamURL = streams[name + "_sub"] ?? ""
                    if let cfg = cfgAny as? [String: Any] {
                        if let fn = cfg["friendly_name"] as? String { cam.friendlyName = fn }
                        if let det = cfg["detect"] as? [String: Any] {
                            if let f = det["fps"] as? Int { cam.detectFPS = f }
                            if let w = det["width"] as? Int { cam.detectWidth = w }
                            if let h = det["height"] as? Int { cam.detectHeight = h }
                        }
                        if let o = cfg["objects"] as? [String: Any], let t = o["track"] as? [String], !t.isEmpty { cam.trackedObjects = t }
                        if let ui = cfg["ui"] as? [String: Any], let ord = ui["order"] as? Int { cam.uiOrder = ord }
                    }
                    cams.append(cam)
                }
                cams.sort { $0.uiOrder < $1.uiOrder }
            }
            self.store.update { c in
                if let m = obj["mqtt"] as? [String: Any] {
                    c.mqtt.enabled = (m["enabled"] as? Bool) ?? true
                    if let h = m["host"] as? String { c.mqtt.host = h }
                    if let p = m["port"] as? Int { c.mqtt.port = p }
                    if let u = m["user"] as? String { c.mqtt.user = u }
                    if let pw = m["password"] { c.mqtt.password = "\(pw)" }
                }
                if let model = obj["model"] as? [String: Any] {
                    if let mt = model["model_type"] as? String { c.yolo.modelType = mt }
                    if let w = model["width"] as? Int { c.yolo.width = w }
                    if let h = model["height"] as? Int { c.yolo.height = h }
                    if let p = model["path"] as? String { c.yolo.modelFile = (p as NSString).lastPathComponent }
                }
                // database.path outside /config means the events DB lives on a
                // separate bind mount — ignoring it makes the DB silently
                // ephemeral (lost on container rm). Preserve it.
                if let db = obj["database"] as? [String: Any], let p = db["path"] as? String {
                    c.databasePath = p
                }
                if !cams.isEmpty { c.cameras = cams }
                // Adopt the manual setup's storage too: the gist keeps recordings
                // in a `storage` dir next to `config` (~/frigate/storage). Only
                // when the app is still on its app-support default — never
                // override a storage path the user chose.
                let defaultStorage = self.store.supportDir.appendingPathComponent("recordings").path
                if c.storagePath.isEmpty || c.storagePath == defaultStorage {
                    let sibling = (((path as NSString).deletingLastPathComponent) as NSString).deletingLastPathComponent + "/storage"
                    var isDir: ObjCBool = false
                    if FileManager.default.fileExists(atPath: sibling, isDirectory: &isDir), isDir.boolValue {
                        c.storagePath = sibling
                        self.log("Using existing storage path: \(sibling)")
                    }
                }
            }
            self.log("Imported \(cams.count) camera(s) + MQTT/model settings from \(path).")
            if !self.store.config.databasePath.isEmpty && !self.store.config.databasePath.hasPrefix("/config") {
                self.log("Config keeps its database at \(self.store.config.databasePath) — a matching mount is required (adopted from the running container, or set in Setup → Advanced).")
            }
            DispatchQueue.main.async { done(true, cams.count) }
        }
    }

    /// Adopt the RUNNING container's spec (mounts, cpus, memory, published ports)
    /// via `container inspect` — the old container IS the spec. Prevents recreating
    /// it with app defaults (4 CPU / 4G / no /db mount) over a 6 CPU / 6G setup.
    func adoptContainerSpec(_ done: @escaping (Bool) -> Void) {
        DispatchQueue.global().async {
            let out = Shell.run("container inspect frigate 2>/dev/null", timeout: 15).out
            guard let data = out.data(using: .utf8),
                  let root = try? JSONSerialization.jsonObject(with: data),
                  !((root as? [Any])?.isEmpty ?? false) else {
                self.log("No `frigate` container to inspect — keeping current resource settings.")
                DispatchQueue.main.async { done(false) }; return
            }
            var cpus: Int?, memMB: Int?
            var mounts: [(src: String, dst: String)] = []
            var ports: [String] = []
            func walk(_ any: Any) {
                if let d = any as? [String: Any] {
                    if let c = (d["cpus"] as? NSNumber)?.intValue, cpus == nil, c > 0 { cpus = c }
                    for memKey in ["memoryInBytes", "memoryBytes"] {
                        if let m = (d[memKey] as? NSNumber)?.int64Value, memMB == nil, m > 0 {
                            memMB = Int(m / 1_048_576)
                        }
                    }
                    if let dst = d["destination"] as? String {
                        var src = d["source"] as? String
                        if src == nil, let sd = d["source"] as? [String: Any] { src = sd["path"] as? String }
                        // inspect emits trailing slashes ("/Users/x/frigate/config/") —
                        // normalize so path comparisons and de-dupe work.
                        func norm(_ p: String) -> String {
                            p.count > 1 && p.hasSuffix("/") ? String(p.dropLast()) : p
                        }
                        if let s = src, s.hasPrefix("/"), dst.hasPrefix("/") { mounts.append((norm(s), norm(dst))) }
                    }
                    if let hp = (d["hostPort"] as? NSNumber)?.intValue,
                       let cp = (d["containerPort"] as? NSNumber)?.intValue {
                        ports.append("\(hp):\(cp)")
                    }
                    for v in d.values { walk(v) }
                } else if let a = any as? [Any] {
                    for v in a { walk(v) }
                }
            }
            walk(root)
            self.store.update { c in
                if let cp = cpus { c.containerCPUs = cp }
                if let m = memMB, m >= 512 { c.containerMemoryMB = m }
                if !ports.isEmpty { c.publishedPorts = ports.sorted() }
                var extras: [String] = []
                for m in mounts {
                    switch m.dst {
                    case "/dev/shm":
                        break
                    case "/config":
                        // A manual container's /config IS the user's config dir —
                        // bind-mount it verbatim (adopt mode) instead of swapping
                        // in a generated copy (new frigate.db, new admin password,
                        // lost branding). Skip if it's our own generated dir.
                        if m.src != self.store.frigateConfigDir.path,
                           FileManager.default.fileExists(atPath: m.src) {
                            c.adoptedConfigDir = m.src
                        }
                    case "/media/frigate":
                        // The existing setup's recordings live here — keep using
                        // them instead of the app-support default.
                        if FileManager.default.fileExists(atPath: m.src) { c.storagePath = m.src }
                    default:
                        extras.append("\(m.src):\(m.dst)")
                    }
                }
                if !extras.isEmpty { c.extraMounts = Array(Set(extras)).sorted() }
            }
            self.store.update { $0.containerSpecAdopted = true }
            let c = self.store.config
            self.log("Adopted running container spec: \(c.containerCPUs) CPU · \(c.containerMemoryMB)MB · ports \(c.publishedPorts.joined(separator: ", "))" +
                     " · storage \(c.storagePath)" +
                     (c.extraMounts.isEmpty ? "" : " · extra mounts: \(c.extraMounts.joined(separator: ", "))"))
            DispatchQueue.main.async { done(true) }
        }
    }

    /// If the config's database.path is outside /config, there must be a bind
    /// mount covering it — otherwise the DB lands on the container's ephemeral
    /// disk and every event is lost on the next `container rm`.
    func databaseMountProblem() -> String? {
        let db = store.config.databasePath
        guard !db.isEmpty, !db.hasPrefix("/config") else { return nil }
        let comps = db.split(separator: "/").map(String.init)
        guard let top = comps.first else { return nil }
        let target = "/\(top)"
        for m in store.config.extraMounts {
            let parts = m.split(separator: ":", maxSplits: 1).map(String.init)
            if parts.count == 2, target == parts[1] || db.hasPrefix(parts[1] + "/") || db == parts[1] {
                return nil
            }
        }
        return "database.path is \(db) but no mount provides \(target) — the events DB would be EPHEMERAL (wiped on container recreate). Add a mount in Setup → Advanced (e.g. /path/on/mac:\(target))."
    }

    /// All loaded com.frigate.* launch agents (excluding this app's own labels).
    /// The caller shows these as a checkbox list — only the takeoverAllowlist
    /// entries are checked by default; the rest are the user's own automation.
    func detectOldServices(_ done: @escaping ([String]) -> Void) {
        DispatchQueue.global().async {
            let out = Shell.run("launchctl list 2>/dev/null | awk '{print $3}' | grep '^com\\.frigate\\.' || true", timeout: 8).out
            let labels = out.split(separator: "\n").map { String($0).trimmingCharacters(in: .whitespaces) }
                .filter { !$0.isEmpty && !$0.hasPrefix("com.frigateane") }
            // Allowlisted (default-checked) entries first, then the rest alphabetically.
            let sorted = labels.sorted {
                let a = Orchestrator.takeoverAllowlist.contains($0), b = Orchestrator.takeoverAllowlist.contains($1)
                if a != b { return a }
                return $0 < $1
            }
            DispatchQueue.main.async { done(sorted) }
        }
    }

    /// Disable EXACTLY the given launch agents (explicit selection — never a
    /// com.frigate.* sweep) and persist an undo manifest for Restore Manual Setup.
    func disableOldServices(_ labels: [String], _ done: @escaping (Bool) -> Void) {
        DispatchQueue.global().async {
            guard !labels.isEmpty else { DispatchQueue.main.async { done(true) }; return }
            let uid = Shell.run("id -u", timeout: 5).out.trimmingCharacters(in: .whitespacesAndNewlines)
            var manifest: [[String: String]] = []
            let agentsDir = NSString(string: "~/Library/LaunchAgents").expandingTildeInPath
            for a in labels {
                _ = Shell.run("launchctl bootout gui/\(uid)/\(a) 2>/dev/null; launchctl disable gui/\(uid)/\(a) 2>/dev/null; true", timeout: 8)
                let plist = "\(agentsDir)/\(a).plist"
                manifest.append(["label": a,
                                 "plist": FileManager.default.fileExists(atPath: plist) ? plist : ""])
            }
            // Merge with any earlier manifest so repeated takeovers stay undoable.
            if let data = try? Data(contentsOf: self.undoManifestURL),
               let old = (try? JSONSerialization.jsonObject(with: data)) as? [[String: String]] {
                let have = Set(manifest.compactMap { $0["label"] })
                manifest += old.filter { !have.contains($0["label"] ?? "") }
            }
            if let data = try? JSONSerialization.data(withJSONObject: manifest, options: [.prettyPrinted]) {
                try? data.write(to: self.undoManifestURL)
            }
            self.log("Disabled \(labels.count) launch agent(s): \(labels.joined(separator: ", "))")
            self.log("Recorded in \(self.undoManifestURL.path) — use “Restore Manual Setup” to undo.")
            DispatchQueue.main.async { done(true) }
        }
    }

    /// Undo a takeover: re-enable + bootstrap every agent recorded in the undo
    /// manifest. (Caller should also stop this app's detector so the manual one
    /// can bind :5555.) Removes the manifest on success.
    func restoreManualSetup(_ done: @escaping (Bool) -> Void) {
        DispatchQueue.global().async {
            guard let data = try? Data(contentsOf: self.undoManifestURL),
                  let items = (try? JSONSerialization.jsonObject(with: data)) as? [[String: String]],
                  !items.isEmpty else {
                self.log("Nothing to restore — no takeover manifest found.")
                DispatchQueue.main.async { done(false) }; return
            }
            let uid = Shell.run("id -u", timeout: 5).out.trimmingCharacters(in: .whitespacesAndNewlines)
            for it in items {
                guard let label = it["label"], !label.isEmpty else { continue }
                _ = Shell.run("launchctl enable gui/\(uid)/\(label) 2>/dev/null; true", timeout: 8)
                if let plist = it["plist"], !plist.isEmpty {
                    _ = Shell.run("launchctl bootstrap gui/\(uid) '\(plist)' 2>/dev/null || launchctl kickstart gui/\(uid)/\(label) 2>/dev/null; true", timeout: 8)
                } else {
                    _ = Shell.run("launchctl kickstart gui/\(uid)/\(label) 2>/dev/null; true", timeout: 8)
                }
                self.log("Re-enabled \(label)")
            }
            try? FileManager.default.removeItem(at: self.undoManifestURL)
            self.log("✓ Manual setup restored (\(items.count) agent(s)). This app's detector was stopped so the manual one can own :5555.")
            DispatchQueue.main.async { done(true) }
        }
    }

    // MARK: deep health (past nginx)

    /// Frigate's internal unauthenticated API (:5000) via `container exec` —
    /// no admin credentials needed, and it reflects real pipeline state.
    func frigateStats() -> FrigateHealth {
        var h = FrigateHealth()
        let out = Shell.run("container exec frigate curl -s --max-time 6 http://127.0.0.1:5000/api/stats 2>/dev/null", timeout: 15).out
        guard let start = out.firstIndex(of: "{"),
              let data = String(out[start...]).data(using: .utf8),
              let obj = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else { return h }
        h.reachable = true
        if let cams = obj["cameras"] as? [String: Any] {
            h.totalCams = cams.count
            for (_, v) in cams {
                if let d = v as? [String: Any],
                   let fps = (d["camera_fps"] as? NSNumber)?.doubleValue, fps > 0 { h.activeCams += 1 }
            }
        }
        if let dets = obj["detectors"] as? [String: Any] {
            for (_, v) in dets {
                if let d = v as? [String: Any],
                   let spd = (d["inference_speed"] as? NSNumber)?.doubleValue, spd > 0 { h.detectorOK = true }
            }
        }
        return h
    }

    // MARK: detection

    func detect(_ done: @escaping (StackStatus) -> Void) {
        DispatchQueue.global().async {
            var st = StackStatus()
            st.macOSMajor = ProcessInfo.processInfo.operatingSystemVersion.majorVersion
            st.macOSCompatible = st.macOSMajor >= 26
            st.containerCLI = Shell.which("container") != nil
            if st.containerCLI {
                let v = Shell.run("container --version 2>/dev/null", timeout: 6).out
                if let m = v.range(of: #"[0-9]+\.[0-9]+\.[0-9]+"#, options: .regularExpression) {
                    st.containerVersion = String(v[m])
                }
            }
            if !st.macOSCompatible {
                st.notes.append("Running Frigate needs macOS 26+ (Apple `container`). The ANE detector still works on this macOS.")
            } else if !st.containerCLI {
                st.notes.append("Apple `container` not installed — use “Install Container Runtime” to set it up.")
            }
            if st.containerCLI {
                st.containerSystemUp = Shell.run("container list >/dev/null 2>&1 && echo up || echo down", timeout: 10).out.contains("up")
                st.imagePresent = Shell.run("container image list 2>/dev/null | grep -q frigate && echo yes || echo no", timeout: 10).out.contains("yes")
                st.frigateRunning = Shell.run("container list 2>/dev/null | grep -q 'frigate.*running' && echo yes || echo no", timeout: 10).out.contains("yes")
            }
            st.natConfigured = self.natInstalled()
            if st.containerCLI && !st.natConfigured {
                st.notes.append("Container NAT networking not installed — the container may not reach LAN cameras/MQTT. Use “Install Networking”.")
            }
            if st.frigateRunning {
                // Frigate 0.17 serves the UI over HTTPS on 8971 (self-signed). Apple
                // `container` may publish to localhost OR only to the container IP, so
                // probe both and report whichever answers.
                let ip = self.frigateIP()
                var url = "https://localhost:8971", ok = false
                for host in [ip, "localhost"].compactMap({ $0 }) {
                    let code = Shell.run("curl -sk -o /dev/null -w '%{http_code}' --max-time 4 https://\(host):8971 || true", timeout: 8)
                        .out.trimmingCharacters(in: .whitespacesAndNewlines)
                    if !code.isEmpty && code != "000" { url = "https://\(host):8971"; ok = true; break }
                }
                st.frigateURL = url
                // A 200 from the UI only proves nginx is up — v1.3.0 reported
                // "healthy" for 40 minutes while every camera was down. Check
                // the real pipeline via /api/stats.
                let h = self.frigateStats()
                st.statsChecked = h.reachable
                st.camerasTotal = h.totalCams
                st.camerasActive = h.activeCams
                if h.reachable && h.totalCams > 0 && h.activeCams == 0 {
                    st.frigateHealthy = false
                    st.notes.append("Frigate UI answers but ALL \(h.totalCams) cameras report 0 fps — ffmpeg is failing (check /dev/shm size, camera URLs, NAT).")
                } else {
                    st.frigateHealthy = ok
                }
            }
            if Shell.which("ollama") != nil {
                st.ollamaInstalled = true
                let model = self.store.config.localAI.model
                st.ollamaModelPresent = Shell.run("ollama list 2>/dev/null | grep -q '\(model)' && echo yes || echo no", timeout: 10).out.contains("yes")
            } else if self.store.config.localAI.enabled {
                st.notes.append("Ollama not installed — needed for local AI scene descriptions (https://ollama.com).")
            }
            st.detectorRunning = Shell.run("lsof -nP -iTCP:5555 2>/dev/null | grep -q LISTEN && echo yes || echo no", timeout: 8).out.contains("yes")
            // Persist probe results — but only when something changed (probes run every 5s).
            let summary = "stack: container=\(st.containerCLI) system=\(st.containerSystemUp) image=\(st.imagePresent) " +
                "frigate=\(st.frigateRunning ? (st.frigateHealthy ? "healthy" : "running") : "stopped") " +
                "cams=\(st.camerasActive)/\(st.camerasTotal) detector=\(st.detectorRunning) nat=\(st.natConfigured)"
            if summary != self.lastStackSummary {
                self.lastStackSummary = summary
                FileLog.write(summary)
                for n in st.notes { FileLog.write("note: \(n)") }
            }
            DispatchQueue.main.async { done(st) }
        }
    }

    // MARK: networking

    /// Install the container NAT LaunchDaemon + pf rules (one admin prompt).
    func installNetworking(_ done: @escaping (Bool) -> Void) {
        DispatchQueue.global().async {
            let conf = self.networkingDir.appendingPathComponent("frigate-nat.conf").path
            let plist = self.networkingDir.appendingPathComponent("com.frigateane.nat.plist").path
            let script = [
                "mkdir -p /etc/pf.anchors",
                "cp '\(conf)' '\(self.natConfPath)'",
                "cp '\(plist)' '\(self.natPlistPath)'",
                "chown root:wheel '\(self.natPlistPath)' '\(self.natConfPath)'",
                "chmod 644 '\(self.natPlistPath)' '\(self.natConfPath)'",
                "launchctl bootout system '\(self.natPlistPath)' 2>/dev/null || true",
                "launchctl bootstrap system '\(self.natPlistPath)' 2>/dev/null || true",
                "/sbin/pfctl -f '\(self.natConfPath)' -e 2>/dev/null || true",
                "echo installed",
            ].joined(separator: " && ")
            self.log("Installing container NAT networking (admin required)…")
            let r = Shell.runAdmin(script)
            let ok = r.out.contains("installed")
            self.log(ok ? "✓ NAT networking installed." : "✕ NAT install failed/cancelled.")
            DispatchQueue.main.async { done(ok) }
        }
    }

    // MARK: container runtime

    /// Download Apple's signed `container` installer and install it (one admin prompt).
    func installContainerRuntime(_ done: @escaping (Bool) -> Void) {
        DispatchQueue.global().async {
            guard ProcessInfo.processInfo.operatingSystemVersion.majorVersion >= 26 else {
                self.log("Apple `container` requires macOS 26 or newer — cannot install on this macOS.")
                DispatchQueue.main.async { done(false) }; return
            }
            self.log("Resolving latest Apple container installer…")
            let pinned = "https://github.com/apple/container/releases/download/1.0.0/container-1.0.0-installer-signed.pkg"
            var url = pinned
            let api = "https://api.github.com/repos/apple/container/releases/latest"
            let found = Shell.run("curl -fsSL '\(api)' 2>/dev/null | grep -oE 'https://[^\"]*installer-signed\\.pkg' | head -1", timeout: 20).out
                .trimmingCharacters(in: .whitespacesAndNewlines)
            if found.hasPrefix("https://") { url = found }
            self.log("  \(url)")

            let pkg = "/tmp/frigateane-container-installer.pkg"
            let dl = Shell.run("curl -fL '\(url)' -o '\(pkg)' && echo ok || echo fail", timeout: 600)
            guard dl.out.contains("ok") else {
                self.log("Download failed."); DispatchQueue.main.async { done(false) }; return
            }
            self.log("Installing container runtime (admin required)…")
            let r = Shell.runAdmin("installer -pkg '\(pkg)' -target / && echo installed")
            let ok = r.out.contains("installed")
            self.log(ok ? "✓ Container runtime installed." : "✕ Install failed/cancelled.")
            if ok {
                _ = Shell.run("container system start 2>&1", timeout: 30)
                self.log("Container system started.")
                self.ensureKernel(force: true)
            }
            _ = Shell.run("rm -f '\(pkg)'", timeout: 5)
            DispatchQueue.main.async { done(ok) }
        }
    }

    /// Apple `container` needs a default kernel configured before it can run a
    /// container (fresh installs error: "default kernel not configured for arm64").
    /// Installs the recommended kernel. `force` always installs; otherwise only logs.
    private func ensureKernel(force: Bool) {
        if force {
            self.log("Configuring container kernel (recommended)…")
            let r = Shell.run("container system kernel set --recommended 2>&1", timeout: 300)
            self.log(String(r.out.suffix(200)))
        }
    }

    // MARK: lifecycle

    func startAll(_ done: @escaping (Bool) -> Void) {
        DispatchQueue.global().async {
            // If an existing container was never inspected (e.g. app was already
            // "configured" before the adopt logic shipped), reuse its spec NOW —
            // before we recreate it with defaults. The old container IS the spec.
            if !self.store.config.containerSpecAdopted,
               Shell.which("container") != nil,
               Shell.run("container list -a 2>/dev/null | grep -q frigate && echo y || echo n", timeout: 10).out.contains("y") {
                let sem = DispatchSemaphore(value: 0)
                self.adoptContainerSpec { _ in sem.signal() }
                _ = sem.wait(timeout: .now() + 30)
            }

            do { try ConfigGenerator.writeAll(self.store) }
            catch { self.log("Failed to write config: \(error)"); DispatchQueue.main.async { done(false) }; return }
            if self.store.isAdoptMode {
                self.log("ADOPT mode: using your config dir verbatim (not modified).")
                self.log("Config:  \(self.store.activeConfigYAML.path)")
                if !FileManager.default.fileExists(atPath: self.store.activeConfigYAML.path) {
                    self.log("✕ Adopted config not found: \(self.store.activeConfigYAML.path) — fix the path in Setup → Advanced.")
                    DispatchQueue.main.async { done(false) }; return
                }
            } else {
                self.log("Wrote Frigate config — \(self.store.config.cameras.count) camera(s).")
                self.log("Config:  \(self.store.frigateConfigYAML.path)")
            }
            self.log("Storage: \(self.store.config.storagePath)")
            // Never touch the adopted dir — it already has its own model_cache.
            if !self.store.isAdoptMode { self.linkModelCache() }

            // Database guard: refuse to start with a silently-ephemeral events DB.
            if let problem = self.databaseMountProblem() {
                self.log("✕ \(problem)")
                DispatchQueue.main.async { done(false) }; return
            }

            // Storage guard
            if !FileManager.default.fileExists(atPath: self.store.config.storagePath) {
                self.log("✕ Storage path not available: \(self.store.config.storagePath). Fix it in Setup → Storage.")
                DispatchQueue.main.async { done(false) }; return
            }

            guard Shell.which("container") != nil else {
                self.log("Apple `container` CLI missing — cannot start Frigate. See setup notes.")
                DispatchQueue.main.async { done(false) }; return
            }

            self.log("Ensuring container system is running…")
            _ = Shell.run("container system start 2>&1", timeout: 30)

            if !self.natInstalled() {
                self.log("Note: NAT networking not installed — container may not reach the LAN. Use “Install Networking”.")
            }

            if !Shell.run("container image list 2>/dev/null | grep -q frigate && echo y || echo n", timeout: 10).out.contains("y") {
                self.log("Pulling Frigate image (first run — can take several minutes)…")
                let pull = Shell.run("container image pull \(self.store.config.frigateImage) 2>&1", timeout: 1200)
                self.log(String(pull.out.suffix(400)))
            }

            self.log("Starting Frigate…")
            var r = Shell.run("bash '\(self.store.startScriptURL.path)' 2>&1", timeout: 120)
            if r.code != 0 && r.out.lowercased().contains("kernel") {
                self.log("No container kernel configured — installing recommended kernel, then retrying…")
                self.ensureKernel(force: true)
                r = Shell.run("bash '\(self.store.startScriptURL.path)' 2>&1", timeout: 120)
            }
            self.log(r.out)

            // Health check: wait for the container to report running.
            var healthy = false
            for _ in 0..<15 {
                if Shell.run("container list 2>/dev/null | grep -q 'frigate.*running' && echo y || echo n", timeout: 8).out.contains("y") {
                    healthy = true; break
                }
                Thread.sleep(forTimeInterval: 2)
            }
            if healthy {
                let ui = Shell.run("curl -sk -o /dev/null -w '%{http_code}' --max-time 5 https://localhost:8971 || true", timeout: 8)
                    .out.trimmingCharacters(in: .whitespacesAndNewlines)
                self.log("✓ Frigate running. UI https://localhost:8971 (HTTP \(ui)).")
                Thread.sleep(forTimeInterval: 3)   // let first-start logs flush
                let pw = Shell.run("container logs frigate 2>&1 | grep -iE 'user: admin|password: ' | tail -6", timeout: 12)
                    .out.trimmingCharacters(in: .whitespacesAndNewlines)
                if !pw.isEmpty { self.log("Admin login (first start):"); self.log(pw) }

                // Post-start hook: recreating the container wipes any in-container
                // customizations (branding, patched html) — let the user re-apply
                // them automatically after every (re)start.
                let hook = self.store.config.postStartScript.trimmingCharacters(in: .whitespaces)
                if !hook.isEmpty {
                    if FileManager.default.fileExists(atPath: NSString(string: hook).expandingTildeInPath) {
                        self.log("Running post-start script: \(hook)")
                        let hr = Shell.run("bash '\(NSString(string: hook).expandingTildeInPath)' 2>&1", timeout: 180)
                        self.log(String(hr.out.suffix(500)))
                        self.log(hr.code == 0 ? "✓ post-start script finished." : "⚠︎ post-start script exited \(hr.code).")
                    } else {
                        self.log("⚠︎ post-start script not found: \(hook)")
                    }
                }

                // Deep verification: give the cameras ~30s, then check the real
                // pipeline instead of trusting nginx's 200.
                self.log("Verifying camera pipeline (/api/stats)…")
                var h = FrigateHealth()
                for _ in 0..<6 {
                    Thread.sleep(forTimeInterval: 5)
                    h = self.frigateStats()
                    if h.reachable && h.activeCams > 0 { break }
                }
                if h.reachable {
                    if h.totalCams > 0 && h.activeCams == 0 {
                        self.log("⚠︎ ALL \(h.totalCams) cameras report 0 fps — ffmpeg is failing. Check /dev/shm (log above), camera URLs, NAT.")
                    } else {
                        self.log("✓ cameras \(h.activeCams)/\(h.totalCams) streaming · detector \(h.detectorOK ? "inferring" : "no inference yet")")
                    }
                } else {
                    self.log("⚠︎ /api/stats not reachable yet — cameras may still be starting.")
                }
            } else {
                self.log("⚠︎ Frigate did not report running within 30s — check logs above.")
            }
            DispatchQueue.main.async { done(healthy) }
        }
    }

    func stopFrigate(_ done: @escaping () -> Void) {
        DispatchQueue.global().async {
            _ = Shell.run("container stop frigate 2>/dev/null; true", timeout: 30)
            self.log("Frigate stopped.")
            DispatchQueue.main.async { done() }
        }
    }

    // MARK: admin password

    /// Surface the admin login Frigate prints once at first start (it auto-creates an
    /// `admin` user with a random password). Returns the matching log lines, if any.
    func showAdminPassword(_ done: @escaping (String?) -> Void) {
        DispatchQueue.global().async {
            let out = Shell.run("container logs frigate 2>&1 | grep -iE 'user: admin|password: ' | tail -8", timeout: 12)
                .out.trimmingCharacters(in: .whitespacesAndNewlines)
            if out.isEmpty {
                self.log("No password in the current logs — Frigate only prints it once (first start of this container). Click “Reset Admin Password” to generate a fresh one.")
            } else {
                self.log("Frigate admin login (from logs):")
                self.log(out)
            }
            DispatchQueue.main.async { done(out.isEmpty ? nil : out) }
        }
    }

    /// Reset the Frigate admin password: flip `reset_admin_password: true`, restart
    /// Frigate so it regenerates a password, surface it, then clear the flag.
    func resetAdminPassword(_ done: @escaping (Bool) -> Void) {
        DispatchQueue.global().async {
            guard Shell.which("container") != nil else {
                self.log("container CLI missing."); DispatchQueue.main.async { done(false) }; return
            }
            // ADOPT mode: we never regenerate the user's config.yaml, so toggle
            // reset_admin_password with a minimal in-place edit, restart, then
            // restore the file byte-for-byte (original content kept in memory).
            var adoptedOriginal: String? = nil
            let adoptedYAML = self.store.activeConfigYAML
            if self.store.isAdoptMode {
                guard let original = try? String(contentsOf: adoptedYAML, encoding: .utf8) else {
                    self.log("✕ Can't read adopted config: \(adoptedYAML.path)")
                    DispatchQueue.main.async { done(false) }; return
                }
                adoptedOriginal = original
                var patched: String
                if original.contains("reset_admin_password:") {
                    patched = original.replacingOccurrences(
                        of: #"reset_admin_password:\s*\S+"#,
                        with: "reset_admin_password: true",
                        options: .regularExpression)
                } else if original.contains("auth:") {
                    patched = original.replacingOccurrences(
                        of: "auth:", with: "auth:\n  reset_admin_password: true")
                } else {
                    patched = "auth:\n  reset_admin_password: true\n" + original
                }
                do { try patched.write(to: adoptedYAML, atomically: true, encoding: .utf8) }
                catch {
                    self.log("✕ Can't edit adopted config: \(error)")
                    DispatchQueue.main.async { done(false) }; return
                }
                self.log("Temporarily set reset_admin_password in your config.yaml (will be restored).")
            } else {
                self.store.update { $0.resetAdminPassword = true }
            }
            do { try ConfigGenerator.writeAll(self.store) } catch {
                self.log("Failed to write config: \(error)"); DispatchQueue.main.async { done(false) }; return
            }
            if !self.store.isAdoptMode { self.linkModelCache() }
            self.log("Resetting admin password — restarting Frigate…")
            _ = Shell.run("bash '\(self.store.startScriptURL.path)' 2>&1", timeout: 120)
            var up = false
            for _ in 0..<15 {
                if Shell.run("container list 2>/dev/null | grep -q 'frigate.*running' && echo y || echo n", timeout: 8).out.contains("y") { up = true; break }
                Thread.sleep(forTimeInterval: 2)
            }
            // Frigate prints the admin password box during auth init, which is often
            // 10-25s AFTER the container reports "running" — poll for it (up to ~50s)
            // instead of grepping once and missing it.
            self.log("Waiting for the new password (Frigate is finishing startup)…")
            var out = ""
            for _ in 0..<16 {
                out = Shell.run("container logs frigate 2>&1 | grep -iE 'user: admin|password: ' | tail -8", timeout: 12)
                    .out.trimmingCharacters(in: .whitespacesAndNewlines)
                if !out.isEmpty { break }
                Thread.sleep(forTimeInterval: 3)
            }
            // Clear the flag so the next restart doesn't reset again.
            if let original = adoptedOriginal {
                // Restore the adopted config.yaml exactly as it was.
                try? original.write(to: adoptedYAML, atomically: true, encoding: .utf8)
                self.log("Restored your config.yaml to its original content.")
            } else {
                self.store.update { $0.resetAdminPassword = false }
                _ = try? ConfigGenerator.writeAll(self.store)
            }
            if up && !out.isEmpty {
                self.log("New admin login:")
                self.log(out)
            } else if up {
                self.log("Reset done, but the password didn't appear within ~50s. Wait a moment, then click “Show Admin Password”, or run: container logs frigate | grep -i password")
            } else {
                self.log("Reset: Frigate didn't come back up — check the log above.")
            }
            DispatchQueue.main.async { done(up) }
        }
    }

    // MARK: uninstall

    /// Symmetric teardown. Always: restore any taken-over manual agents (undo
    /// manifest), then optionally remove the container, NAT daemon, settings,
    /// and recordings. The caller stops the detector first and moves the app
    /// to the Trash + removes the login item after.
    func uninstall(removeContainer: Bool, removeNAT: Bool, removeSettings: Bool,
                   removeStorage: Bool, _ done: @escaping (Bool) -> Void) {
        DispatchQueue.global().async {
            FileLog.write("uninstall: begin (container=\(removeContainer) nat=\(removeNAT) settings=\(removeSettings) storage=\(removeStorage))")

            // 1. Never strand the system unsupervised — put the manual setup back.
            if self.hasUndoManifest {
                let sem = DispatchSemaphore(value: 0)
                self.restoreManualSetup { _ in sem.signal() }
                _ = sem.wait(timeout: .now() + 60)
            }

            // 2. Frigate container
            if removeContainer && Shell.which("container") != nil {
                _ = Shell.run("container stop frigate 2>/dev/null; container rm frigate 2>/dev/null; true", timeout: 60)
                self.log("Removed the Frigate container.")
            }

            // 3. NAT daemon (this app's own com.frigateane.nat only — never a
            //    manual stack's networking)
            if removeNAT && FileManager.default.fileExists(atPath: self.natPlistPath) {
                let script = [
                    "launchctl bootout system '\(self.natPlistPath)' 2>/dev/null || true",
                    "rm -f '\(self.natPlistPath)' '\(self.natConfPath)'",
                    "echo removed",
                ].joined(separator: "; ")
                let r = Shell.runAdmin(script)
                self.log(r.out.contains("removed") ? "Removed NAT networking daemon." : "⚠︎ NAT removal cancelled/failed — remove later with: sudo launchctl bootout system \(self.natPlistPath) && sudo rm \(self.natPlistPath) \(self.natConfPath)")
            }

            // 4. Recordings (opt-in — this is the user's footage)
            if removeStorage {
                let p = self.store.config.storagePath
                if !p.isEmpty, FileManager.default.fileExists(atPath: p) {
                    try? FileManager.default.removeItem(atPath: p)
                    self.log("Deleted recordings storage: \(p)")
                }
            }

            // 5. Settings: keychain secrets + app-support dir (config.json,
            //    generated frigate-config, start script, undo manifest)
            if removeSettings {
                Keychain.set(account: "mqtt", value: "")
                for cam in self.store.config.cameras {
                    Keychain.set(account: "cam-\(cam.id.uuidString)", value: "")
                }
                try? FileManager.default.removeItem(at: self.store.supportDir)
                self.log("Removed app settings + keychain secrets.")
            }

            FileLog.write("uninstall: done — moving app to Trash")
            DispatchQueue.main.async { done(true) }
        }
    }

    func installOllamaModel(_ done: @escaping (Bool) -> Void) {
        DispatchQueue.global().async {
            guard Shell.which("ollama") != nil else {
                self.log("Ollama not installed."); DispatchQueue.main.async { done(false) }; return
            }
            let model = self.store.config.localAI.model
            self.log("Pulling Ollama model \(model)…")
            let r = Shell.run("ollama pull \(model) 2>&1", timeout: 1200)
            self.log(String(r.out.suffix(300)))
            DispatchQueue.main.async { done(r.code == 0) }
        }
    }

    /// Copy the model into the Frigate config dir's model_cache.
    /// NOTE: must be a real copy, not a symlink — the config dir is bind-mounted
    /// into the container, and a symlink would point outside it (broken in-container).
    private func linkModelCache() {
        let src = Bundle.main.resourceURL!.appendingPathComponent("engine/models")
        let destDir = store.frigateConfigDir.appendingPathComponent("model_cache")
        let fm = FileManager.default
        // Remove any stale symlink left by older versions.
        if let isSym = try? destDir.resourceValues(forKeys: [.isSymbolicLinkKey]).isSymbolicLink, isSym {
            try? fm.removeItem(at: destDir)
        }
        try? fm.createDirectory(at: destDir, withIntermediateDirectories: true)
        let model = store.config.yolo.modelFile
        let srcFile = src.appendingPathComponent(model)
        let destFile = destDir.appendingPathComponent(model)
        guard fm.fileExists(atPath: srcFile.path) else {
            self.log("✕ Model file missing from app bundle: \(srcFile.path) — Frigate will fail to load the model.")
            return
        }
        do {
            try? fm.removeItem(at: destFile)
            try fm.copyItem(at: srcFile, to: destFile)
        } catch {
            self.log("✕ Failed to copy model into model_cache: \(error)")
        }
    }
}
