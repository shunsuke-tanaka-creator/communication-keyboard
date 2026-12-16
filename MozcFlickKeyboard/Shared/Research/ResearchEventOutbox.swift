import Foundation
import CryptoKit

/// One durable file per event. An ACK removes only that event, never concurrently queued answers.
public final class ResearchEventOutbox {
    private struct Entry: Codable {
        let route: String
        let body: Data
        let destination: Data? // Older entries are unbound, as before.
    }
    private static var directory: URL? {
        AppConfig.sharedContainerURL?.appendingPathComponent("Library/Application Support/ResearchOutbox", isDirectory: true)
    }
    private let storageDirectory: URL?
    private let session: URLSession

    public convenience init(directory: URL? = nil) {
        self.init(directory: directory, session: .shared)
    }

    init(directory: URL?, session: URLSession) {
        self.storageDirectory = directory ?? Self.directory
        self.session = session
    }

    private static func destination(_ base: String) -> Data {
        let root = base.trimmingCharacters(in: .whitespacesAndNewlines)
        let normalized = root.hasSuffix("/") ? String(root.dropLast()) : root
        return Data(SHA256.hash(data: Data(normalized.utf8)))
    }

    @discardableResult
    public func enqueue<T: Encodable>(_ event: T, route: String, id: String,
                                      boundTo base: String? = nil) -> Bool {
        guard let directory = storageDirectory else { return false }
        do {
            let body = try NarrativeJSON.encoder.encode(event)
            let entry = Entry(route: route, body: body, destination: base.map(Self.destination))
            // Different servers can issue the same question ID. Do not let an
            // answer on one server overwrite another server's offline file.
            var key = Data((route + id).utf8)
            if let destination = entry.destination { key.append(destination) }
            let hash = SHA256.hash(data: key).map { String(format: "%02x", $0) }.joined()
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            try JSONEncoder().encode(entry).write(to: directory.appendingPathComponent(hash + ".json"), options: .atomic)
            return true
        } catch { return false }
    }

    public var pendingCount: Int { files.count }
    private var files: [URL] {
        guard let directory = storageDirectory else { return [] }
        return ((try? FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)) ?? [])
            .filter { $0.pathExtension == "json" }.sorted { $0.lastPathComponent < $1.lastPathComponent }
    }

    public func flush(baseURL: String, completion: @escaping (Bool) -> Void = { _ in }) {
        let root = baseURL.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let url = URL(string: root), ["http", "https"].contains(url.scheme?.lowercased() ?? ""), url.host != nil else {
            completion(false); return
        }
        send(files, index: 0, root: url, completion: completion)
    }

    private func send(_ files: [URL], index: Int, root: URL, completion: @escaping (Bool) -> Void) {
        guard index < files.count else { completion(true); return }
        let file = files[index]
        guard let data = try? Data(contentsOf: file), let entry = try? JSONDecoder().decode(Entry.self, from: data) else {
            // Another process may already have acknowledged the same event.
            if !FileManager.default.fileExists(atPath: file.path) { send(files, index: index + 1, root: root, completion: completion) }
            else if ResearchPersistence.quarantine(file, reason: "decode") { send(files, index: index + 1, root: root, completion: completion) }
            else { completion(false) }
            return
        }
        // A task ID belongs to one participant on one research server. Keep
        // its pending file for that server, without blocking unrelated events.
        if let bound = entry.destination, bound != Self.destination(root.absoluteString) {
            send(files, index: index + 1, root: root) { _ in completion(false) }
            return
        }
        // Quarantine previously queued GPS visits locally; never upload them after upgrading.
        if let old = try? JSONSerialization.jsonObject(with: entry.body) as? [String: Any],
           old["kind"] as? String == "place_visit" {
            try? FileManager.default.moveItem(at: file, to: file.appendingPathExtension("gps-disabled"))
            send(files, index: index + 1, root: root, completion: completion)
            return
        }
        var request = URLRequest(url: root.appendingPathComponent(entry.route), timeoutInterval: 15)
        request.httpMethod = "POST"
        request.httpBody = entry.body
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        session.dataTask(with: request) { [self] _, response, error in
            guard error == nil, let response = response as? HTTPURLResponse else { completion(false); return }
            if ResearchPersistence.isPermanentHTTPFailure(response.statusCode) {
                guard ResearchPersistence.quarantine(file, reason: String(response.statusCode), expected: data) else { completion(false); return }
                send(files, index: index + 1, root: root, completion: completion)
                return
            }
            guard (200..<300).contains(response.statusCode) else { completion(false); return }
            if (try? Data(contentsOf: file)) == data { try? FileManager.default.removeItem(at: file) }
            send(files, index: index + 1, root: root, completion: completion)
        }.resume()
    }
}
