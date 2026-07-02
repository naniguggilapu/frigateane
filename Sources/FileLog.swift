// FileLog.swift — persistent app log at ~/Library/Logs/FrigateANE/app.log.
// Both post-incident debug sessions were harder than needed because the app
// kept no log: what `container run` command ran, what probes saw, when the
// engine started/stopped. Everything the dashboard log shows also lands here.
import Foundation

enum FileLog {
    static let dir: URL = FileManager.default
        .urls(for: .libraryDirectory, in: .userDomainMask)[0]
        .appendingPathComponent("Logs/FrigateANE", isDirectory: true)
    static let url = dir.appendingPathComponent("app.log")

    private static let q = DispatchQueue(label: "com.frigateane.filelog", qos: .utility)
    private static let stamp: DateFormatter = {
        let f = DateFormatter()
        f.dateFormat = "yyyy-MM-dd HH:mm:ss"
        f.locale = Locale(identifier: "en_US_POSIX")
        return f
    }()

    /// Append a line (multi-line strings get one timestamp per line).
    static func write(_ s: String) {
        let t = s.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !t.isEmpty else { return }
        q.async {
            let fm = FileManager.default
            try? fm.createDirectory(at: dir, withIntermediateDirectories: true)
            // rotate at ~5 MB, keep one previous file
            if let sz = (try? fm.attributesOfItem(atPath: url.path))?[.size] as? Int, sz > 5_000_000 {
                let old = dir.appendingPathComponent("app.log.1")
                try? fm.removeItem(at: old)
                try? fm.moveItem(at: url, to: old)
            }
            let ts = stamp.string(from: Date())
            let block = t.split(separator: "\n", omittingEmptySubsequences: true)
                .map { "[\(ts)] \($0)" }.joined(separator: "\n") + "\n"
            guard let data = block.data(using: .utf8) else { return }
            if let h = FileHandle(forWritingAtPath: url.path) {
                defer { try? h.close() }
                _ = try? h.seekToEnd()
                try? h.write(contentsOf: data)
            } else {
                try? data.write(to: url)
            }
        }
    }
}
