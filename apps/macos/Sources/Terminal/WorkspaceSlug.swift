import Foundation

enum WorkspaceSlug {
    static let adjectives: [String] = [
        "amber", "arid", "bold", "brave", "calm", "cosmic", "crisp", "dawn", "drifting",
        "dusty", "eager", "electric", "fading", "floral", "gentle", "hidden", "humming", "icy",
        "lively", "lunar", "misty", "morning", "polished", "quiet", "restless", "rolling", "shy",
        "silent", "solar", "sparkling", "still", "sunlit", "tidal", "twilight", "wandering", "wispy"
    ]

    static let nouns: [String] = [
        "atoll", "basin", "bay", "brook", "canyon", "cedar", "cliff", "cove", "dune", "ember",
        "fjord", "forest", "glade", "harbour", "hollow", "lagoon", "meadow", "mesa", "moor", "orchard",
        "pine", "prairie", "reef", "ridge", "river", "shoal", "sierra", "spire", "steppe", "summit",
        "thicket", "tundra", "valley", "willow", "alcove", "bluff", "creek", "delta", "grotto", "isle",
        "marsh", "narrows", "oasis", "quarry", "savanna", "strait", "terrace", "vale"
    ]

    private static let adjectiveSet = Set(adjectives)
    private static let nounSet = Set(nouns)

    static func nextDefault(avoiding existing: Set<String> = []) -> String {
        let lowerExisting = Set(existing.map { $0.lowercased() })
        for _ in 0..<64 {
            let candidate = "\(adjectives.randomElement() ?? "calm")-\(nouns.randomElement() ?? "harbour")"
            if !lowerExisting.contains(candidate) {
                return candidate
            }
        }
        for adjective in adjectives.shuffled() {
            for noun in nouns.shuffled() {
                let candidate = "\(adjective)-\(noun)"
                if !lowerExisting.contains(candidate) {
                    return candidate
                }
            }
        }
        var suffix = 2
        let base = "\(adjectives[0])-\(nouns[0])"
        while lowerExisting.contains("\(base)-\(suffix)") {
            suffix += 1
        }
        return "\(base)-\(suffix)"
    }

    static func isValidDefault(_ value: String) -> Bool {
        let parts = value.split(separator: "-", omittingEmptySubsequences: false)
        guard parts.count == 2 else { return false }
        return adjectiveSet.contains(String(parts[0])) && nounSet.contains(String(parts[1]))
    }
}
