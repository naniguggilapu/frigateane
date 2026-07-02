// Engine.swift — supervises the bundled Python ZMQ detector (YOLO on the ANE).
import Foundation

final class Engine {
    private var process: Process?
    private(set) var running = false

    var endpoint = "tcp://0.0.0.0:5555"
    var autoRestart = true

    var modelName = "—"
    var provider = "—"
    var aneActive = false
    var fps: Double = 0
    var startedAt: Date?

    var onLog: ((String) -> Void)?
    var onState: (() -> Void)?

    private var rapidFailures = 0        // consecutive immediate exits (e.g. port in use)
    private let pythonURL: URL
    private let scriptPath: String
    private let workdir: URL

    init() {
        let res = Bundle.main.resourceURL!.appendingPathComponent("engine")
        workdir = res
        pythonURL = res.appendingPathComponent("python/bin/python3")
        scriptPath = res.appendingPathComponent("detector/zmq_onnx_client.py").path
    }

    var isInstalled: Bool {
        FileManager.default.isExecutableFile(atPath: pythonURL.path)
    }

    /// Who is listening on a TCP port (name, pid) — nil if nobody.
    private func portOwner(_ port: Int) -> (name: String, pid: Int32)? {
        let r = Shell.run("lsof -nP -iTCP:\(port) -sTCP:LISTEN 2>/dev/null | awk 'NR==2{print $1, $2}'", timeout: 6)
        let parts = r.out.trimmingCharacters(in: .whitespacesAndNewlines).split(separator: " ")
        guard parts.count >= 2, let pid = Int32(parts[1]) else { return nil }
        return (String(parts[0]), pid)
    }

    private var endpointPort: Int {
        Int(endpoint.split(separator: ":").last.map(String.init) ?? "") ?? 5555
    }

    func start() {
        guard !running, isInstalled else { return }
        // Preflight: if someone else already owns the endpoint, name them and
        // don't launch — otherwise the child binds-and-dies three times
        // ("Address already in use") before the crash-loop backoff kicks in.
        // Typical cause: the manual setup's detector (com.frigate.detector).
        if let owner = portOwner(endpointPort), owner.pid != process?.processIdentifier {
            FileLog.write("engine: not starting — :\(endpointPort) owned by \(owner.name) (pid \(owner.pid))")
            onLog?("""
                Detector not started — port \(endpointPort) is already in use by \
                \(owner.name) (pid \(owner.pid)). That's usually the manual setup's \
                detector (com.frigate.detector), which is fine: Frigate keeps working \
                with it. To have THIS app run the detector instead, disable the manual \
                one first (launchctl bootout gui/$UID/com.frigate.detector && \
                launchctl disable gui/$UID/com.frigate.detector), then press Start Detector.

                """)
            provider = "port busy (\(owner.name))"
            onState?()
            return
        }
        let p = Process()
        p.executableURL = pythonURL
        p.arguments = [scriptPath, "--endpoint", endpoint, "--model", "AUTO"]
        p.currentDirectoryURL = workdir
        var env = ProcessInfo.processInfo.environment
        env["PYTHONUNBUFFERED"] = "1"
        p.environment = env

        let pipe = Pipe()
        p.standardOutput = pipe
        p.standardError = pipe
        pipe.fileHandleForReading.readabilityHandler = { [weak self] h in
            let data = h.availableData
            if data.isEmpty {
                // EOF — the child exited. MUST clear the handler here or GCD's
                // fd monitor re-fires it forever: this exact leak idled the GUI
                // at ~85% of a core (v1.3.1, com.apple.NSFileHandle.fd_monitoring).
                h.readabilityHandler = nil
                return
            }
            if let s = String(data: data, encoding: .utf8) {
                DispatchQueue.main.async { self?.ingest(s) }
            }
        }
        p.terminationHandler = { [weak self] proc in
            // Belt & braces: also drop the pipe handler on termination (EOF may
            // never be delivered if the fd is inherited by a grandchild).
            (proc.standardOutput as? Pipe)?.fileHandleForReading.readabilityHandler = nil
            DispatchQueue.main.async {
                guard let self = self else { return }
                // A previous process's terminationHandler can fire after a new one has
                // already been started (e.g. stop() immediately followed by start()).
                // Ignore stale callbacks so they don't clobber state for the current process.
                guard self.process === proc else { return }
                self.running = false
                FileLog.write("engine: exited (status \(proc.terminationStatus))")
                self.onLog?("\n— engine exited (\(proc.terminationStatus)) —\n")
                self.onState?()
                guard self.autoRestart && proc.terminationStatus != 0 else { return }
                // Detect a crash loop: if the process dies within a few seconds it's
                // usually a startup failure (e.g. port 5555 already in use). Back off
                // after a few of those instead of restarting forever.
                let ranBriefly = (self.startedAt.map { Date().timeIntervalSince($0) < 4 }) ?? true
                self.rapidFailures = ranBriefly ? self.rapidFailures + 1 : 0
                if self.rapidFailures >= 3 {
                    self.rapidFailures = 0
                    self.provider = "not running"
                    self.onState?()
                    FileLog.write("engine: crash-loop backoff — \(self.endpoint) busy? auto-restart paused")
                    self.onLog?("Detector keeps exiting immediately — is \(self.endpoint) already in use? Auto-restart paused; use “Start/Stop Detector” to retry.\n")
                    return
                }
                DispatchQueue.main.asyncAfter(deadline: .now() + 2) {
                    if !self.running { self.start() }
                }
            }
        }
        do { try p.run() } catch {
            onLog?("Failed to launch engine: \(error)\n"); return
        }
        process = p
        running = true
        startedAt = Date()
        aneActive = false
        provider = "loading…"
        onState?()
        FileLog.write("engine: started on \(endpoint) (pid \(p.processIdentifier))")
        onLog?("▶︎ detector started on \(endpoint)\n")
    }

    func stop() {
        let prev = autoRestart
        autoRestart = false
        process?.terminate()
        running = false
        onState?()
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { self.autoRestart = prev }
    }

    /// Synchronous stop for app quit: make sure the child detector actually
    /// exits and releases :5555 before the app terminates (never leave an
    /// orphan fighting a manual detector for the port).
    func stopAndWait(timeout: TimeInterval = 5) {
        FileLog.write("engine: stopAndWait (app quitting or restoring manual setup)")
        autoRestart = false
        guard let p = process, p.isRunning else { running = false; return }
        p.terminate()
        let deadline = Date().addingTimeInterval(timeout)
        while p.isRunning && Date() < deadline { usleep(100_000) }
        if p.isRunning { kill(p.processIdentifier, SIGKILL) }
        running = false
    }

    private func ingest(_ chunk: String) {
        onLog?(chunk)
        for raw in chunk.split(separator: "\n") {
            let line = String(raw)
            if line.contains("listening") { rapidFailures = 0 }   // healthy start
            if line.contains("Loaded ") {
                if let m = match(line, #"Loaded (\S+) in"#) { modelName = m }
                aneActive = line.contains("CoreML")
                provider = aneActive ? "CoreML · Neural Engine" : "CPU"
                onState?()
            }
            if line.contains("inferences in last"),
               let secs = match(line, #"last (\d+)s"#),
               let cnt = match(line, #": (\d+)"#),
               let sv = Double(secs), let cv = Double(cnt), sv > 0 {
                fps = cv / sv
                onState?()
            }
        }
    }

    private func match(_ s: String, _ pattern: String) -> String? {
        guard let re = try? NSRegularExpression(pattern: pattern) else { return nil }
        let r = NSRange(s.startIndex..., in: s)
        guard let m = re.firstMatch(in: s, range: r), m.numberOfRanges > 1,
              let g = Range(m.range(at: 1), in: s) else { return nil }
        return String(s[g])
    }
}
