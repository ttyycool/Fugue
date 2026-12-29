import Foundation

/// fugue-server runs the one-click bot registration (`feishu_registration.v1`): its RPCs start
/// and poll the device flow (and can store the new bot itself, for servers without this app).
/// This app's Settings flow keeps its UI and state machine, and with such a server sends its
/// requests to Feishu's accounts service from the server's machine (`feishu.registration.post`),
/// which is where the bot's connection then runs. Older servers, no server: straight to Feishu.
let serverFeishuRegistrationFeature = "feishu_registration.v1"

extension FugueServerClient {
    var supportsFeishuRegistration: Bool { features?.contains(serverFeishuRegistrationFeature) == true }

    /// `feishu.registration.post {url, form}` → the accounts service's status and JSON body.
    func feishuRegistrationPost(url: URL, parameters: [(String, String)]) throws -> (statusCode: Int, data: Data) {
        let raw = try callRaw(
            method: "feishu.registration.post",
            params: ["url": url.absoluteString, "form": parameters.map { [$0.0, $0.1] }],
            timeout: 20
        )
        let reply = (try JSONSerialization.jsonObject(with: raw) as? [String: Any]) ?? [:]
        let status = (reply["status"] as? NSNumber)?.intValue ?? 0
        let body = reply["body"].map { try? JSONSerialization.data(withJSONObject: $0, options: [.fragmentsAllowed]) } ?? nil
        return (status, body ?? Data("{}".utf8))
    }
}

/// The Settings registration's HTTP: through the server when it runs the registration, else
/// `fallback`.
struct ServerAwareRegistrationHTTPClient: FeishuRegistrationHTTPClient {
    var fallback: FeishuRegistrationHTTPClient = URLSessionFeishuRegistrationHTTPClient()

    func postForm(url: URL, parameters: [(String, String)]) async throws -> (statusCode: Int, data: Data) {
        if let client = FugueServerRuntime.shared, client.isConnected, client.supportsFeishuRegistration {
            return try await withCheckedThrowingContinuation { continuation in
                DispatchQueue.global(qos: .userInitiated).async {
                    continuation.resume(with: Result { try client.feishuRegistrationPost(url: url, parameters: parameters) })
                }
            }
        }
        return try await fallback.postForm(url: url, parameters: parameters)
    }
}
