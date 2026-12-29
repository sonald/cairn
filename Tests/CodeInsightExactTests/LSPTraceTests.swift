@testable import CodeInsightExact
import Darwin
import Foundation
import Testing

/// Calls a client from several threads while its server misbehaves, and writes down what both
/// did. After the tests, scripts/check-traces.py asks TLC whether the model in
/// specs/tla/LSPPipe.tla allows each recorded run.
struct LSPTraceTests {
    /// One file that the test and the server add lines to: O_APPEND keeps them in the order
    /// they were written.
    final class Trace: Sendable {
        let url: URL
        private let descriptor: Int32

        init(name: String, directory: String = "lsp-traces") throws {
            // scripts/ci.sh empties it before a run.
            let directory = URL(fileURLWithPath: #filePath)
                .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
                .appendingPathComponent(".build/\(directory)")
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            url = directory.appendingPathComponent("\(name).jsonl")
            try Data().write(to: url)
            descriptor = open(url.path, O_WRONLY | O_APPEND)
            guard descriptor >= 0 else { throw CocoaError(.fileWriteUnknown) }
        }

        deinit { Darwin.close(descriptor) }

        func record(_ event: String, _ fields: [String: String] = [:]) {
            guard var line = try? JSONEncoder().encode(fields.merging(["ev": event]) { first, _ in first }) else { return }
            line.append(0x0A)
            _ = line.withUnsafeBytes { write(descriptor, $0.baseAddress, $0.count) }
        }

        /// Runs a call and records how it ended for the caller.
        func call(_ name: String, timeout: TimeInterval, _ body: () throws -> Void) {
            record("call", ["id": name])
            let start = ProcessInfo.processInfo.systemUptime
            let how: String
            do {
                try body()
                how = "ok"
            } catch LSPError.cancelled {
                how = "cancelled"
            } catch LSPError.timeout where ProcessInfo.processInfo.systemUptime - start >= timeout {
                how = "timeout"
            } catch LSPError.connectionClosed, LSPError.processExited {
                how = "gone"
            } catch {
                how = String(describing: error)
            }
            record("ret", ["id": name, "how": how])
        }
    }

    struct Random: RandomNumberGenerator {
        var state: UInt64
        mutating func next() -> UInt64 {
            state &+= 0x9E37_79B9_7F4A_7C15
            var z = state
            z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
            z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
            return z ^ (z >> 31)
        }
    }

    @Test(arguments: 0..<40)
    func aClientOutlivesAnUnrulyServer(seed: Int) async throws {
        let trace = try Trace(name: "aClientOutlivesAnUnrulyServer-\(seed)")
        let server = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
            .appendingPathComponent("Fixtures/unruly_server.py")
        let client = try LSPClient(
            executableURL: URL(fileURLWithPath: "/usr/bin/python3"),
            arguments: [server.path, "\(seed)", trace.url.path],
            // 40 of these do not fit into a pipe.
            configuration: ["big": String(repeating: "y", count: 5_000)]
        )
        // Python may take longer to start than the calls take.
        while client.isRunning, try Data(contentsOf: trace.url).isEmpty {
            try await Task.sleep(for: .milliseconds(2))
        }
        // Each of these threads makes its calls one after the other.
        let callers = DispatchGroup()
        for caller in 0..<3 {
            DispatchQueue.global().async(group: callers) {
                var random = Random(state: UInt64(seed * 10 + caller))
                for call in 1...5 {
                    let params = ["text": String(repeating: "x", count: Bool.random(using: &random) ? 10 : 300_000)]
                    let timeout = Bool.random(using: &random) ? 2 : Double.random(in: 0.01...0.2, using: &random)
                    let isNotification = Int.random(in: 0..<3, using: &random) == 0
                    let name = "\(isNotification ? "t" : "r")\(caller * 5 + call)"
                    trace.call(name, timeout: timeout) {
                        if isNotification {
                            try client.notify("test/\(name)", params: params, timeout: timeout)
                        } else {
                            _ = try client.request("test/\(name)", params: params, timeout: timeout)
                        }
                    }
                }
            }
        }
        var random = Random(state: UInt64(seed))
        for _ in 0..<Int.random(in: 0...5, using: &random) {
            try await Task.sleep(for: .milliseconds(Int.random(in: 0...30, using: &random)))
            trace.record("cancel")
            client.cancelOutstandingRequests()
            trace.record("cancelled")
        }
        // Often in the middle of their calls
        try await Task.sleep(for: .milliseconds(Int.random(in: 0...300, using: &random)))
        trace.record("close")
        client.close(grace: Double.random(in: 0.01...0.3, using: &random))
        trace.record("closed")
        await withCheckedContinuation { done in callers.notify(queue: .global()) { done.resume() } }
        #expect(!client.isRunning)
    }
}
