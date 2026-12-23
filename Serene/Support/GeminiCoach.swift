import CoreImage
import Foundation
import Security

/// The user's own Gemini key. Kept in the keychain; never part of "Save data to a file".
enum GeminiKey {
    private static let service = "serene.gemini"
    private static var query: [String: Any] {
        [kSecClass as String: kSecClassGenericPassword, kSecAttrService as String: service, kSecAttrAccount as String: "key"]
    }
    /// Some sideloading setups have no keychain: a protected file outside Documents instead.
    private static var file: URL {
        let dir = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir.appendingPathComponent("gemini.key")
    }

    static var value: String {
        get {
            var q = query
            q[kSecReturnData as String] = true
            var out: AnyObject?
            if SecItemCopyMatching(q as CFDictionary, &out) == errSecSuccess, let d = out as? Data {
                return String(data: d, encoding: .utf8) ?? ""
            }
            return (try? String(contentsOf: file, encoding: .utf8)) ?? ""
        }
        set {
            let v = newValue.trimmingCharacters(in: .whitespacesAndNewlines)
            SecItemDelete(query as CFDictionary)
            try? FileManager.default.removeItem(at: file)
            guard !v.isEmpty else { return }
            var q = query
            q[kSecValueData as String] = Data(v.utf8)
            q[kSecAttrAccessible as String] = kSecAttrAccessibleWhenUnlockedThisDeviceOnly
            if SecItemAdd(q as CFDictionary, nil) != errSecSuccess {
                try? Data(v.utf8).write(to: file, options: [.atomic, .completeFileProtection])
            }
        }
    }

    static var enabled: Bool {
        ((UserDefaults.standard.object(forKey: "useGemini") as? Bool) ?? true) && !value.isEmpty
    }
}

/// What the AI says about one viewfinder picture.
struct FramingAdvice: Equatable {
    var summary: String
    var steps: [String]
    var good: Bool
    /// Suggested focal length (35mm equivalent), look id.
    var focal: Int?
    var lookID: String?
    /// 0…1 from the top-left of the upright picture.
    var subject: CGRect?
    var frame: CGRect?
}

/// Asks Google's Gemini (free tier, the user's own key) how to make the shot better. One picture per tap.
enum GeminiCoach {
    enum Failure: Error {
        case key, limit, offline, server(Int), answer
        var text: String {
            switch self {
            case .key: return L("Gemini didn't accept the key. Check it in Settings.")
            case .limit: return L("Gemini's free limit is used up for now.")
            case .offline: return L("No connection to Gemini.")
            case .server(let c): return LF("Gemini error %d", c)
            case .answer: return L("Gemini's answer couldn't be read.")
            }
        }
    }

    /// Best first; the light one has a much larger free allowance.
    private static let models = ["gemini-3.8-flash", "gemini-3.5-flash-lite", "gemini-flash-lite-latest"]

    static func ask(jpeg: Data, focal: Int, video: Bool, focals: [Int], completion: @escaping (Result<FramingAdvice, Failure>) -> Void) {
        let key = GeminiKey.value
        let looks = FilmLook.builtIn.map { "\($0.id) (\($0.name))" }.joined(separator: ", ")
        let language = L("Move left") == "Move left" ? "English" : "casual Indonesian (bahasa santai, pakai 'kamu')"
        let prompt = """
        You are an experienced photographer standing next to me. This is the live viewfinder of my phone \
        (\(video ? "video" : "photo"), currently \(focal)mm equivalent). Tell me how to make THIS shot better, as if we have ten seconds.
        Look at what the picture is really about, then judge: subject cut off or merging with the background, clutter and \
        distractions (cables, bags, half objects at the edges), camera height and angle, distance, light direction, horizon, empty space.
        Be concrete about things you actually see ("put the kettle out of the frame on the left"), never generic rules. \
        If it is already good, say so and set good=true with no steps.
        - summary: one short sentence, max 12 words.
        - steps: 0 to 3 actions I can do right now, most important first, max 10 words each.
        - focal: the best of \(focals) or 0 to keep it.
        - look: the film look id that suits the scene, one of: \(looks); or "" for none.
        - subject: box [ymin, xmin, ymax, xmax] 0-1000 around the main subject.
        - frame: box [ymin, xmin, ymax, xmax] 0-1000 of the best crop with the same shape as the picture; the whole picture if no crop is better.
        Write summary and steps in \(language).
        """
        let box: [String: Any] = ["type": "ARRAY", "items": ["type": "INTEGER"]]
        let schema: [String: Any] = [
            "type": "OBJECT",
            "properties": [
                "summary": ["type": "STRING"], "steps": ["type": "ARRAY", "items": ["type": "STRING"]],
                "good": ["type": "BOOLEAN"], "focal": ["type": "INTEGER"], "look": ["type": "STRING"],
                "subject": box, "frame": box,
            ],
            "required": ["summary", "steps", "good", "focal", "look", "subject", "frame"],
        ]
        func body(thinking: Bool) -> Data? {
            var config: [String: Any] = ["responseMimeType": "application/json", "responseSchema": schema]
            if thinking { config["thinkingConfig"] = ["thinkingLevel": "low"] }
            return try? JSONSerialization.data(withJSONObject: [
                "contents": [["parts": [["inline_data": ["mime_type": "image/jpeg", "data": jpeg.base64EncodedString()]], ["text": prompt]]]],
                "generationConfig": config,
            ])
        }

        func attempt(_ i: Int, thinking: Bool, last: Failure) {
            guard i < models.count,
                  let url = URL(string: "https://generativelanguage.googleapis.com/v1beta/models/\(models[i]):generateContent") else {
                completion(.failure(last)); return
            }
            var r = URLRequest(url: url, timeoutInterval: 20)
            r.httpMethod = "POST"
            r.setValue("application/json", forHTTPHeaderField: "Content-Type")
            r.setValue(key, forHTTPHeaderField: "x-goog-api-key")
            r.httpBody = body(thinking: thinking)
            URLSession.shared.dataTask(with: r) { data, response, _ in
                guard let code = (response as? HTTPURLResponse)?.statusCode, let data else { completion(.failure(.offline)); return }
                switch code {
                case 200:
                    if let a = parse(data) { completion(.success(a)) } else { attempt(i + 1, thinking: true, last: .answer) }
                case 400:
                    let text = String(data: data, encoding: .utf8) ?? ""
                    if text.contains("API_KEY") || text.contains("API key") { completion(.failure(.key)) }
                    else if thinking { attempt(i, thinking: false, last: .server(400)) }
                    else { attempt(i + 1, thinking: true, last: .server(400)) }
                case 401, 403: completion(.failure(.key))
                case 429: attempt(i + 1, thinking: true, last: .limit)
                default: attempt(i + 1, thinking: true, last: .server(code))
                }
            }.resume()
        }
        attempt(0, thinking: true, last: .offline)
    }

    private static func parse(_ data: Data) -> FramingAdvice? {
        guard let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let parts = ((root["candidates"] as? [[String: Any]])?.first?["content"] as? [String: Any])?["parts"] as? [[String: Any]] else { return nil }
        let text = parts.filter { ($0["thought"] as? Bool) != true }.compactMap { $0["text"] as? String }.joined()
        guard let a = try? JSONSerialization.jsonObject(with: Data(text.utf8)) as? [String: Any],
              let summary = a["summary"] as? String, !summary.isEmpty else { return nil }
        func rect(_ k: String) -> CGRect? {
            guard let v = (a[k] as? [NSNumber])?.map({ CGFloat(truncating: $0) / 1000 }), v.count == 4,
                  v[2] - v[0] > 0.03, v[3] - v[1] > 0.03 else { return nil }
            return CGRect(x: v[1], y: v[0], width: v[3] - v[1], height: v[2] - v[0])
                .intersection(CGRect(x: 0, y: 0, width: 1, height: 1))
        }
        let look = a["look"] as? String ?? ""
        let focal = (a["focal"] as? NSNumber)?.intValue ?? 0
        return FramingAdvice(summary: summary, steps: Array((a["steps"] as? [String] ?? []).filter { !$0.isEmpty }.prefix(3)),
                             good: a["good"] as? Bool ?? false, focal: focal > 0 ? focal : nil,
                             lookID: FilmLook.builtIn.contains { $0.id == look } ? look : nil,
                             subject: rect("subject"), frame: rect("frame"))
    }
}
