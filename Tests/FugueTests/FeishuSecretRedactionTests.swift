import XCTest
@testable import Fugue

/// What `FeishuStreamingCardBuilder` masks before text leaves for Feishu, and what it must leave alone.
final class FeishuSecretRedactionTests: XCTestCase {
    private func redact(_ text: String) -> String {
        FeishuStreamingCardBuilder.redactSecrets(text)
    }

    func testValuesAssignedToSecretNamesAreMasked() {
        let cases: [(String, String)] = [
            // Environment names: whatever is set.
            ("DB_PASSWORD=postgres", "DB_PASSWORD=[REDACTED_SECRET]"),
            ("export API_TOKEN='my pass phrase'", "export API_TOKEN='[REDACTED_SECRET]'"),
            ("NPM_TOKEN=npm_a1B2c3D4e5 npm publish", "NPM_TOKEN=[REDACTED_SECRET] npm publish"),
            ("CLIENT_SECRET=\"s3cr3t\"", "CLIENT_SECRET=\"[REDACTED_SECRET]\""),
            ("MYSQL_PASSWD=root OPENAI_API_KEY=abc", "MYSQL_PASSWD=[REDACTED_SECRET] OPENAI_API_KEY=[REDACTED_SECRET]"),
            // Config files, headers, flags and literals: a value mixing letters and digits.
            ("password: \"hunter2\"", "password: \"[REDACTED_SECRET]\""),
            ("  db_password: tr0ub4dor3", "  db_password: [REDACTED_SECRET]"),
            ("passwd = s3cr3tpw9", "passwd = [REDACTED_SECRET]"),
            (#"{"client_secret": "a1b2c3d4e5", "scope": "read"}"#, #"{"client_secret": "[REDACTED_SECRET]", "scope": "read"}"#),
            ("X-Api-Key: 9f8e7d6c5b4a3210", "X-Api-Key: [REDACTED_SECRET]"),
            ("mysql --password=hunter2x9 -h db", "mysql --password=[REDACTED_SECRET] -h db"),
            ("let apiKey = \"k3y-live-0042\"", "let apiKey = \"[REDACTED_SECRET]\""),
            ("signing_key := \"0a1b2c3d4e5f\"", "signing_key := \"[REDACTED_SECRET]\""),
            ("auth_token: 0123456789abcdef0123", "auth_token: [REDACTED_SECRET]"),
            ("\"refreshToken\":\"1//0gAbCdEfGhIjKlMnOpQr\"", "\"refreshToken\":\"[REDACTED_SECRET]\"")
        ]
        for (input, expected) in cases {
            XCTAssertEqual(redact(input), expected, input)
        }
        // Inside the JSON of a card.
        let card = String(decoding: try! JSONSerialization.data(withJSONObject: ["text": "DB_PASSWORD=postgres\nready"]), as: UTF8.self)
        let cardOut = FeishuStreamingCardBuilder.redactSecretsInJSON(card)
        XCTAssertFalse(cardOut.contains("postgres"))
        XCTAssertTrue(cardOut.contains("DB_PASSWORD=[REDACTED_SECRET]"))
    }

    func testProseAndCodeThatOnlyMentionSecretsAreUnchanged() {
        let unchanged = [
            // Token counts and model settings.
            "Used 12.3k tokens (token: 15234)",
            "max_tokens=4096 temperature=0.2",
            #"{"total_tokens": 1234, "next_token": null}"#,
            "token_count = 42",
            "MAX_TOKEN=4096",
            "Token usage: 1234 input, 567 output",
            "stop_token = \"<|im_end|>\"",
            #"{"token": "Hello", "logprob": -0.12}"#,
            // Types, parameters and expressions.
            "let token: Uint8Array",
            "token: uint64",
            "apiKey: string;",
            "password: str",
            "secret: Optional[str] = None",
            "secret: Vec<u8>",
            "private_key: Ed25519PrivateKey",
            "signing_key = Curve25519",
            "func login(password: String, token: String)",
            "connect(host, password=password, token=token)",
            "if password == \"\" { return }",
            "token := parser.next()",
            "self.token = response.token",
            "api_key = os.environ[\"OPENAI_API_KEY\"]",
            "password = getpass.getpass()",
            "case accessToken = \"access_token\"",
            #"{"password": "Password", "token": "Token"}"#,
            "password_hash = \"5f4dcc3b5aa765d61d8327deb882cf99\"",
            "secret_name: db-credentials-v2",
            "private_key: /etc/ssl/private/server1.pem",
            // References and switches, not values.
            "TOKEN=$GITHUB_TOKEN",
            "PASSWORD=${DB_PASSWORD}",
            "DEBUG_TOKEN=true",
            "password: ********",
            "PWD=/Users/me/repos/app2",
            // Prose.
            "The token: the smallest unit a model reads.",
            "Enter your password: ",
            "Forgot your password? Reset the secret key in settings.",
            "secretKeyRef:\n  name: db-secret\n  key: password",
            "bearer of good news",
            // Links, Fugue's own included.
            "https://example.com/callback?token=abc123def456ghi789&state=xyz",
            "http://127.0.0.1:7681/s/0196a3f2/?viewToken=0123456789abcdef0123456789abcdef",
            "[open](http://10.0.0.2:7681/s/0196a3f2/?token=0123456789abcdef0123456789abcdef)"
        ]
        for text in unchanged {
            XCTAssertEqual(redact(text), text)
            XCTAssertEqual(FeishuStreamingCardBuilder.redactSensitiveAuditPatterns(text), text)
        }
        // A card without secrets keeps its exact bytes: the JSON is not even decoded.
        let card = "  { \"z\": 1, \"a\": \"12.3k tokens · 4 secrets rotated · key points below\" }  "
        XCTAssertEqual(FeishuStreamingCardBuilder.redactSecretsInJSON(card), card)
    }

    // MARK: - Cost

    func testNewPatternsStayLinearOnLargeInputs() {
        func assertFast(_ name: String, _ input: String, file: StaticString = #filePath, line: UInt = #line) {
            let start = Date()
            _ = FeishuStreamingCardBuilder.redactSensitiveAuditPatterns(input)
            XCTAssertLessThan(Date().timeIntervalSince(start), 0.5, "\(name) must stay linear", file: file, line: line)
        }
        // Each input is 100 to 200 KB, several times a large card; a pattern that went quadratic
        // on one would take minutes, not the tenth of a second the linear ones need.
        // Secret words with nothing assigned, and thousands of real assignments.
        assertFast("secret words", String(repeating: "password secret token api_key ", count: 3_500) + "token=x1")
        assertFast("many assignments", String(repeating: "DB_PASSWORD=postgres9 next ", count: 3_500))
        assertFast("separators", String(repeating: "a: b = c; ", count: 10_000) + "token=x1")
        // One endless name, and names that almost end in a secret word.
        assertFast("long name", String(repeating: "a.b-c_", count: 17_000) + "token=abc")
        assertFast("near misses", String(repeating: "tokenizer_passwords_secrets.keys ", count: 3_000) + "token: abc")
        // Token starts that never finish.
        assertFast("jwt starts", String(repeating: "eyJ", count: 35_000))
        assertFast("jwt without dots", "eyJ" + String(repeating: "aB3_", count: 25_000))
    }
}
