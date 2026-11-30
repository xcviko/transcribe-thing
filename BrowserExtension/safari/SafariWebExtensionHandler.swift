import Foundation
import SafariServices
import os

// Safari's native messaging host: the app extension inside transcribe-thing (Contents/PlugIns), built by
// scripts/build-app.sh with UnixSocket.swift and BrowserProtocol.swift. The extension's files are the chromium ones.
//
// Safari hands each message the service worker posts on its native port to `beginRequest`, in this extension's own
// process, and posts the answer back on the port. Each message goes on to the running app over the Unix socket in the
// app group container (`BrowserBridge`, the only place the sandbox lets this process reach it), and the answer is what
// the app said meanwhile, in one `batch`. What the app says between two messages waits here for the next one: the
// worker's heartbeat brings one every 5 s. Safari ends this process when it likes; the next message connects again,
// and the answer asks the worker to say hello again.

final class SafariWebExtensionHandler: NSObject, NSExtensionRequestHandling {
    func beginRequest(with context: NSExtensionContext) {
        let item = context.inputItems.first as? NSExtensionItem
        let replies = Relay.shared.pass(item?.userInfo?[SFExtensionMessageKey])
        let response = NSExtensionItem()
        response.userInfo = [SFExtensionMessageKey: ["v": BrowserProtocol.version, "type": "batch", "messages": replies]]
        context.completeRequest(returningItems: [response], completionHandler: nil)
    }
}

/// The connection to the app, kept for as long as this process lives.
final class Relay: @unchecked Sendable {
    // @unchecked: `requests` serializes `pass`; `fd`, `inbox` and `closed` are only touched under `state`.
    static let shared = Relay()

    private static let log = Logger(subsystem: "dev.transcribe-thing.app.safari", category: "relay")
    private let requests = NSLock()
    private let state = NSCondition()
    private var fd: Int32 = -1
    private var closed = true
    /// What the app said that no answer has carried yet.
    private var inbox: [Any] = []

    /// The socket, from the app group this extension and the app share (Info.plist's `TTSafariAppGroup`).
    private static var socketPath: String? {
        guard let group = Bundle.main.object(forInfoDictionaryKey: "TTSafariAppGroup") as? String,
              let folder = FileManager.default.containerURL(forSecurityApplicationGroupIdentifier: group) else { return nil }
        return folder.appendingPathComponent("browser.sock").path
    }

    /// Passes `message` on and returns what the app has said since the last answer. A message that opens the
    /// connection isn't passed on unless it's the hello: the answer says the app is there and wants the hello, and
    /// everything comes again after it.
    func pass(_ message: Any?) -> [Any] {
        requests.lock()
        defer { requests.unlock() }
        let type = (message as? [String: Any])?["type"] as? String
        var replies: [Any] = []
        if isClosed {
            guard open() else { return [["v": BrowserProtocol.version, "type": "app", "connected": false]] }
            replies.append(["v": BrowserProtocol.version, "type": "app", "connected": true, "hello": true])
            if type != "hello" { return replies + take(waitingFor: nil, upTo: 0) }
        }
        guard let message, JSONSerialization.isValidJSONObject(message),
              let data = try? JSONSerialization.data(withJSONObject: message) else {
            return replies + take(waitingFor: nil, upTo: 0)
        }
        guard UnixSocket.writeAll(currentFD, NativeFrame.encode(data)) else {
            close()
            return [["v": BrowserProtocol.version, "type": "app", "connected": false]]
        }
        // The app answers a hello and a site at once with the sites: wait for them. Anything else needs no answer.
        let waits = type == "hello" || type == "addSite" || type == "removeSite"
        return replies + take(waitingFor: waits ? "sites" : nil, upTo: waits ? 1 : 0.05)
    }

    private var isClosed: Bool {
        state.lock()
        defer { state.unlock() }
        return closed
    }

    private var currentFD: Int32 {
        state.lock()
        defer { state.unlock() }
        return fd
    }

    /// Connects, says which browser this is, and starts reading what the app says.
    private func open() -> Bool {
        close()
        guard let path = Self.socketPath, let socket = UnixSocket.connect(to: path) else {
            Self.log.info("The app isn't reachable")
            return false
        }
        let host = BrowserProtocol.encode("host", ["browserID": "com.apple.Safari"])
        guard UnixSocket.writeAll(socket, NativeFrame.encode(host)) else {
            Darwin.close(socket)
            return false
        }
        state.lock()
        fd = socket
        closed = false
        inbox = []
        state.unlock()
        let reader = Thread { [weak self] in
            while let frame = UnixSocket.readFrame(socket) {
                guard let object = try? JSONSerialization.jsonObject(with: frame) else { continue }
                self?.received(object)
            }
            self?.lost(socket)
        }
        reader.name = "transcribe-thing safari relay"
        reader.start()
        return true
    }

    private func received(_ object: Any) {
        state.lock()
        inbox.append(object)
        state.broadcast()
        state.unlock()
    }

    /// The reader's socket ended: it's closed here, its reader being the last to use it.
    private func lost(_ socket: Int32) {
        state.lock()
        if fd == socket {
            closed = true
            fd = -1
        }
        Darwin.close(socket)
        state.broadcast()
        state.unlock()
    }

    /// Ends the connection: its reader sees the end and closes it (`lost`).
    private func close() {
        state.lock()
        if fd >= 0 { shutdown(fd, SHUT_RDWR) }
        fd = -1
        closed = true
        state.unlock()
    }

    /// What the app said so far, after waiting up to `seconds` for a message of `type` (any, when nil).
    private func take(waitingFor type: String?, upTo seconds: TimeInterval) -> [Any] {
        let deadline = Date().addingTimeInterval(seconds)
        state.lock()
        defer { state.unlock() }
        func arrived() -> Bool {
            guard let type else { return !inbox.isEmpty }
            return inbox.contains { ($0 as? [String: Any])?["type"] as? String == type }
        }
        while !arrived(), !closed, state.wait(until: deadline) {}
        let taken = inbox
        inbox = []
        return taken
    }
}
