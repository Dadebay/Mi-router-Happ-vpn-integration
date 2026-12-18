import Foundation
import Libbox

/// Measures every server with one real request through it, like the Android app.
/// Runs its own sing-box without a tunnel, so it works connected or not.
@MainActor
enum Pinger {
    private static let relay = FragmentRelay()
    private static let queue = DispatchQueue(label: "ping-engine")

    /// Calls back once per server: milliseconds, or -1 when it did not answer.
    static func run(_ profiles: [Outbound], result: @escaping @MainActor (String, Int) -> Void) async throws {
        var port: Int32 = 0
        var error: NSError?
        LibboxAvailablePort(39095, &port, &error)
        if let error { throw error }
        let secret = UUID().uuidString
        let config = try Profiles.pingConfig(relay.route(profiles), port: port, secret: secret)
        // libbox calls block, so they stay off the main thread.
        nonisolated(unsafe) var engine: LibboxCommandServer?
        try await onQueue {
            let server = try EnginePlatform().makeServer(basePath: NSTemporaryDirectory())
            do { try server.startOrReloadService(config, options: LibboxOverrideOptions()) } catch { server.close(); throw error }
            engine = server
        }
        let tags = profiles.map(\.tag)
        await withTaskGroup(of: (String, Int).self) { group in
            var next = tags.makeIterator()
            for _ in 0..<8 { if let tag = next.next() { group.addTask { [port] in (tag, await delay(tag, port, secret)) } } }
            for await (tag, ms) in group {
                result(tag, ms)
                if let tag = next.next() { group.addTask { [port] in (tag, await delay(tag, port, secret)) } }
            }
        }
        try? await onQueue {
            try? engine?.closeService()
            engine?.close()
        }
    }

    private static func onQueue(_ work: @escaping @Sendable () throws -> Void) async throws {
        try await withCheckedThrowingContinuation { (done: CheckedContinuation<Void, Error>) in
            queue.async { done.resume(with: Result(catching: work)) }
        }
    }

    nonisolated private static func delay(_ tag: String, _ port: Int32, _ secret: String) async -> Int {
        struct Reply: Decodable { let delay: Int }
        let name = tag.addingPercentEncoding(withAllowedCharacters: .alphanumerics) ?? tag
        let url = URL(string: "http://127.0.0.1:\(port)/proxies/\(name)/delay?timeout=6000&url=https%3A%2F%2Fwww.gstatic.com%2Fgenerate_204")!
        var request = URLRequest(url: url, timeoutInterval: 9)
        request.setValue("Bearer \(secret)", forHTTPHeaderField: "Authorization")
        guard let (data, _) = try? await session.data(for: request),
              let reply = try? JSONDecoder().decode(Reply.self, from: data) else { return -1 }
        return reply.delay
    }

    nonisolated private static let session: URLSession = {
        let settings = URLSessionConfiguration.ephemeral
        settings.httpMaximumConnectionsPerHost = 8
        return URLSession(configuration: settings)
    }()
}
