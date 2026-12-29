import Foundation

/// `fugue open URL`: shows a web page to the user in the Fugue Agents side panel, and in the
/// default browser when Deck is not open or will not show it.
///
/// Deck listens on `deck.sock` in the control directory while it runs. The command asks it over
/// that socket and waits for its answer, so "not open" is known (nothing listens, or Deck says
/// no) instead of guessed; only then does the page go to the browser.
enum OpenURLCommand {
    static let help = """
    Usage: fugue open URL [--id KEY] [--no-fallback] [--json]

    Shows a web page (http, https or file) in the Fugue Agents side panel. When Fugue Agents is not
    open, or cannot show it, the page opens in the default browser instead.

      --id KEY       Name the page. A later open with the same KEY while Fugue Agents still shows it
                     leaves the page as it is (no reload, no navigation).
      --no-fallback  Fail (exit 1) instead of opening the default browser.
      --json         Print {"ok":…,"opened_in":"deck"|"browser"}.
    """

    struct Options: Equatable {
        var url: URL
        var id: String?
        var fallback = true
        var json = false
    }

    enum Outcome: Equatable {
        /// `shown` is false when the page waits in its conversation, which is not on screen.
        case deck(shown: Bool)
        case browser(reason: String)
        case failed(reason: String)
    }

    static var deckSocketPath: String { LocalControlSocket.directory + "/deck.sock" }

    static func parse(_ args: [String]) throws -> Options {
        var url: URL?
        var id: String?
        var fallback = true
        var json = false
        var index = 0
        while index < args.count {
            let arg = args[index]
            switch arg {
            case "--id":
                index += 1
                guard index < args.count, !args[index].isEmpty else { throw LocalControlFailure("--id needs a value") }
                id = args[index]
            case "--no-fallback": fallback = false
            case "--json": json = true
            default:
                guard url == nil, !arg.hasPrefix("-") else { throw LocalControlFailure("Unexpected argument: \(arg)") }
                url = try webURL(arg)
            }
            index += 1
        }
        guard let url else { throw LocalControlFailure("Give the URL to open") }
        return Options(url: url, id: id, fallback: fallback, json: json)
    }

    /// http, https and file URLs; a bare absolute path is a file URL.
    static func webURL(_ raw: String) throws -> URL {
        if raw.hasPrefix("/") { return URL(fileURLWithPath: raw) }
        guard let url = URL(string: raw), let scheme = url.scheme?.lowercased(),
              ["http", "https", "file"].contains(scheme) else {
            throw LocalControlFailure("Not an http, https or file URL: \(raw)")
        }
        return url
    }

    static func run(_ args: [String], environment: [String: String]) -> Int32 {
        if args.contains("--help") { print(help); return 0 }
        let options: Options
        do { options = try parse(args) } catch {
            fputs("fugue: " + error.localizedDescription + "\n", stderr)
            return 1
        }
        let outcome = open(options, environment: environment, socketPath: BrowserCommand.deckSocketPath(environment: environment)) { url in
            let process = Process()
            process.executableURL = URL(fileURLWithPath: "/usr/bin/open")
            process.arguments = [url.absoluteString]
            do { try process.run() } catch { return false }
            process.waitUntilExit()
            return process.terminationStatus == 0
        }
        switch outcome {
        case .deck(let shown):
            report(options, ok: true, openedIn: "deck", message: shown
                ? "Opened in the Fugue Agents side panel."
                : "Opened in the Fugue Agents side panel of this conversation; it shows when the user switches to it.")
            return 0
        case .browser(let reason):
            report(options, ok: true, openedIn: "browser", message: "Opened in the default browser (\(reason)).")
            return 0
        case .failed(let reason):
            if options.json { report(options, ok: false, openedIn: nil, message: reason) }
            fputs("fugue: " + reason + "\n", stderr)
            return 1
        }
    }

    /// Deck first; the browser only when Deck did not take the page and `fallback` allows it.
    static func open(
        _ options: Options,
        environment: [String: String],
        socketPath: String,
        browser: (URL) -> Bool
    ) -> Outcome {
        let reason: String
        switch askDeck(options, environment: environment, socketPath: socketPath) {
        case .success(let shown): return .deck(shown: shown)
        case .failure(let failure): reason = failure.message
        }
        guard options.fallback else { return .failed(reason: reason) }
        return browser(options.url) ? .browser(reason: reason) : .failed(reason: "\(reason); the default browser did not open it either")
    }

    struct DeckFailure: Error { let message: String }

    static func askDeck(_ options: Options, environment: [String: String], socketPath: String) -> Result<Bool, DeckFailure> {
        var request: [String: Any] = ["op": "open_url", "url": options.url.absoluteString]
        if let id = options.id { request["id"] = id }
        if let session = environment["FUGUE_SESSION"], !session.isEmpty { request["session_id"] = session }
        if let pane = environment["FUGUE_PANE"], !pane.isEmpty {
            request["block_id"] = pane.hasPrefix("block:") ? pane : "block:" + pane
        }
        guard var line = try? JSONSerialization.data(withJSONObject: request, options: [.sortedKeys]) else {
            return .failure(DeckFailure(message: "the request could not be encoded"))
        }
        line.append(0x0A)
        guard let reply = exchange(line, socketPath: socketPath, timeout: 3) else {
            return .failure(DeckFailure(message: "Fugue Agents is not open"))
        }
        guard let object = try? JSONSerialization.jsonObject(with: reply) as? [String: Any] else {
            return .failure(DeckFailure(message: "Fugue Agents gave no answer"))
        }
        if object["ok"] as? Bool == true { return .success(object["shown"] as? Bool ?? true) }
        return .failure(DeckFailure(message: (object["error"] as? String).map { "Fugue Agents: \($0)" } ?? "Fugue Agents did not show it"))
    }

    /// One line out, one line back. Nil when nothing listens there (or it is not this user's).
    static func exchange(_ line: Data, socketPath: String, timeout: TimeInterval) -> Data? {
        var info = stat()
        guard lstat(socketPath, &info) == 0, info.st_uid == getuid(), (info.st_mode & S_IFMT) == S_IFSOCK else { return nil }
        let fd = socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else { return nil }
        defer { close(fd) }
        var noSigpipe: Int32 = 1
        setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &noSigpipe, socklen_t(MemoryLayout<Int32>.size))
        var tv = timeval(tv_sec: Int(timeout), tv_usec: Int32((timeout - floor(timeout)) * 1_000_000))
        setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))
        setsockopt(fd, SOL_SOCKET, SO_SNDTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))
        var address = sockaddr_un()
        address.sun_family = sa_family_t(AF_UNIX)
        let pathBytes = Array(socketPath.utf8)
        guard pathBytes.count < MemoryLayout.size(ofValue: address.sun_path) else { return nil }
        withUnsafeMutableBytes(of: &address.sun_path) { raw in
            raw.copyBytes(from: pathBytes)
            raw[pathBytes.count] = 0
        }
        let connected = withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                connect(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size))
            }
        }
        guard connected == 0 else { return nil }
        let sent = line.withUnsafeBytes { write(fd, $0.baseAddress, $0.count) }
        guard sent == line.count else { return nil }
        var reply = Data()
        var buffer = [UInt8](repeating: 0, count: 4096)
        while reply.count < 65_536 {
            let n = read(fd, &buffer, buffer.count)
            guard n > 0 else { break }
            reply.append(contentsOf: buffer[0..<n])
            if let newline = reply.firstIndex(of: 0x0A) { return reply.prefix(upTo: newline) }
        }
        return reply.isEmpty ? nil : reply
    }

    private static func report(_ options: Options, ok: Bool, openedIn: String?, message: String) {
        if options.json {
            var value: [String: Any] = ["ok": ok, "url": options.url.absoluteString]
            if let openedIn { value["opened_in"] = openedIn } else { value["error"] = message }
            if let data = try? JSONSerialization.data(withJSONObject: value, options: [.sortedKeys]) {
                FileHandle.standardOutput.write(data)
                print("")
            }
        } else {
            print(message)
        }
    }
}
