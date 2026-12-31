import Foundation

/// The server types a prompt and presses Enter itself once its screen of the terminal shows it
/// (`block.submit_prompt {block_id, text, bracketed}`, fugue_conversations::agent_input).
let serverSubmitPromptFeature = "block.submit_prompt"

extension FugueServerClient {
    /// `block.submit_prompt`: `text` pasted into the block (between `ESC[200~` and `ESC[201~` with
    /// `bracketed`), then one Enter once the server's screen shows it and is still (at the latest
    /// after 3 to 8 s, by length). Blocking. Only on a server listing `serverSubmitPromptFeature`.
    func submitPrompt(blockID: String, text: String, bracketed: Bool) throws {
        _ = try callRaw(method: "block.submit_prompt", params: ["block_id": blockID, "text": text, "bracketed": bracketed], timeout: 20)
    }
}
