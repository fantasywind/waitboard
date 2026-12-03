// Merge train configuration: which repos run a train and with which labels.
// A repo opts in with `.github/merge-train.json` (see plugins/merge-train/README.md); the settings can add repos by hand.
import Foundation

public struct TrainConfig: Codable, Equatable, Identifiable {
    public var repo: String
    public var memberLabel: String
    public var failedLabel: String
    public var trainTitlePrefix: String

    public var id: String { repo.lowercased() }

    public init(repo: String, memberLabel: String = "merge-train", failedLabel: String = "train-failed", trainTitlePrefix: String = "train:") {
        self.repo = repo
        self.memberLabel = memberLabel
        self.failedLabel = failedLabel
        self.trainTitlePrefix = trainTitlePrefix
    }

    public var labels: Set<String> { [memberLabel, failedLabel] }

    /// A repo's `.github/merge-train.json`; keys it leaves out get the defaults.
    public static func parse(_ data: Data, repo: String) -> TrainConfig? {
        guard let o = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else { return nil }
        let d = TrainConfig(repo: repo)
        func text(_ key: String, _ fallback: String) -> String {
            (o[key] as? String).flatMap { $0.isEmpty ? nil : $0 } ?? fallback
        }
        return TrainConfig(repo: repo, memberLabel: text("memberLabel", d.memberLabel),
                           failedLabel: text("failedLabel", d.failedLabel), trainTitlePrefix: text("trainTitlePrefix", d.trainTitlePrefix))
    }

    /// The same file as the contents API returns it (base64 in `content`).
    public static func fromContents(_ json: Any, repo: String) -> TrainConfig? {
        guard let o = json as? [String: Any], let encoded = o["content"] as? String,
              let data = Data(base64Encoded: encoded.replacingOccurrences(of: "\n", with: "")) else { return nil }
        return parse(data, repo: repo)
    }

    /// Repos found with a config file, then those added by hand; a hand-added entry for the same repo wins.
    public static func effective(discovered: [TrainConfig], manual: [TrainConfig]) -> [String: TrainConfig] {
        (discovered + manual).reduce(into: [String: TrainConfig]()) { $0[$1.id] = $1 }
    }
}
