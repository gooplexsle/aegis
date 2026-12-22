import Foundation

/// Resolves a Codex thread title without opening its transcript. Codex may update
/// an index entry over time, so the last valid row for the exact ID wins.
struct SessionTitleIndex: Sendable {
    let url: URL

    init(url: URL) {
        self.url = url
    }

    func title(for sessionID: String) -> String? {
        guard let handle = try? FileHandle(forReadingFrom: url) else { return nil }
        defer { try? handle.close() }

        var pending = Data()
        var result: String?
        do {
            while let chunk = try handle.read(upToCount: 64 * 1024), !chunk.isEmpty {
                pending.append(chunk)
                while let newline = pending.firstIndex(of: 0x0A) {
                    let line = Data(pending[..<newline])
                    pending.removeSubrange(...newline)
                    updateTitle(from: line, for: sessionID, result: &result)
                }
            }
        } catch {
            return nil
        }
        if !pending.isEmpty { updateTitle(from: pending, for: sessionID, result: &result) }
        return result
    }

    private func updateTitle(from line: Data, for sessionID: String, result: inout String?) {
        guard let row = try? JSONSerialization.jsonObject(with: line) as? [String: Any],
              row["id"] as? String == sessionID else { return }
        let value = (row["thread_name"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
        result = value.flatMap { $0.isEmpty ? nil : $0 }
    }
}
