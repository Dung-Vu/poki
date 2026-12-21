import Foundation
import PokiCore

/// A tool call the model asked for: its id, the tool and the arguments as JSON text.
struct ToolCall {
    var id: String
    var name: String
    var arguments: String
}

/// One answer from the model: what it said, the tools it called and why it stopped.
struct ModelTurn {
    enum Ending { case tools, done, again, refused, cutOff }
    var texts: [String]
    var calls: [ToolCall]
    var ending: Ending
}

/// One provider's conversation. Each client keeps the history in its own API's form, append-only: what
/// the model sent goes back unchanged.
@MainActor
protocol ModelClient: AnyObject {
    /// Where this conversation runs, so the chat starts a new one when the owner picks another model.
    var signature: String { get }
    func say(_ text: String)
    func next(instructions: String, tools: [ToolSpec]) async throws -> ModelTurn
    func answer(_ call: ToolCall, _ result: PokiCore.ToolAnswer)
    /// A request failed before the model saw the owner's last message: it goes again with the next one.
    func forgetUnansweredQuestion()
}

/// An API's error, worded for the owner. The key never appears in it.
struct ModelFailure: LocalizedError {
    var errorDescription: String?
}

func postJSON(_ url: URL, headers: [String: String], body: [String: Any], key: String, provider: String) async throws -> (Int, [String: Any]?, Data) {
    var request = URLRequest(url: url, timeoutInterval: 120)
    request.httpMethod = "POST"
    request.setValue("application/json", forHTTPHeaderField: "content-type")
    for (name, value) in headers { request.setValue(value, forHTTPHeaderField: name) }
    request.httpBody = try JSONSerialization.data(withJSONObject: body)
    let data: Data
    let response: URLResponse
    do {
        (data, response) = try await URLSession.shared.data(for: request)
    } catch {
        throw ModelFailure(errorDescription: AppLocalization.text(LocalizedStringResource("Poki could not reach \(provider). \(error.localizedDescription)")))
    }
    let json = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
    return ((response as? HTTPURLResponse)?.statusCode ?? 0, json, data)
}

/// The API's own message, without the key (an API can repeat what it was sent).
func apiErrorText(_ json: [String: Any]?, _ data: Data, key: String) -> String {
    let text = ((json?["error"] as? [String: Any])?["message"] as? String) ?? String(decoding: data.prefix(200), as: UTF8.self)
    return key.isEmpty ? text : text.replacingOccurrences(of: key, with: "[redacted]")
}
