// Merge train configuration: which repos run a train and with which labels.
// A repo opts in with `.github/merge-train.json` (see plugins/merge-train/README.md); the settings can add repos by hand.
import Foundation

public struct TrainConfig: Codable, Equatable, Identifiable {
    public var repo: String
    public var memberLabel: String
    public var failedLabel: String
    public var trainTitlePrefix: String
    /// The branch trains merge into, the prefix of train branches, and the branch the integrator pushes after landing (nil: no deploy)
    public var base: String
    public var trainBranchPrefix: String
    public var deployBranch: String?

    public var id: String { repo.lowercased() }

    public init(repo: String, memberLabel: String = "merge-train", failedLabel: String = "train-failed", trainTitlePrefix: String = "train:",
                base: String = "main", trainBranchPrefix: String = "train/", deployBranch: String? = "staging") {
        self.repo = repo
        self.memberLabel = memberLabel
        self.failedLabel = failedLabel
        self.trainTitlePrefix = trainTitlePrefix
        self.base = base
        self.trainBranchPrefix = trainBranchPrefix
        self.deployBranch = deployBranch
    }

    private enum CodingKeys: String, CodingKey { case repo, memberLabel, failedLabel, trainTitlePrefix, base, trainBranchPrefix, deployBranch }

    /// Hand-added repos saved before the base, branch prefix and deploy branch existed decode with the kit's defaults.
    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let d = TrainConfig(repo: "")
        self.init(repo: try c.decode(String.self, forKey: .repo),
                  memberLabel: try c.decodeIfPresent(String.self, forKey: .memberLabel) ?? d.memberLabel,
                  failedLabel: try c.decodeIfPresent(String.self, forKey: .failedLabel) ?? d.failedLabel,
                  trainTitlePrefix: try c.decodeIfPresent(String.self, forKey: .trainTitlePrefix) ?? d.trainTitlePrefix,
                  base: try c.decodeIfPresent(String.self, forKey: .base) ?? d.base,
                  trainBranchPrefix: try c.decodeIfPresent(String.self, forKey: .trainBranchPrefix) ?? d.trainBranchPrefix,
                  deployBranch: c.contains(.deployBranch) ? try c.decodeIfPresent(String.self, forKey: .deployBranch) : d.deployBranch)
    }

    public var labels: Set<String> { [memberLabel, failedLabel] }

    /// The names that reach request paths and branch matching come from a file in the repo, so they are checked before use:
    /// only `[A-Za-z0-9._/-]`, at most 100 characters, no `..`, nothing that starts or (for branches) ends with `/`.
    public var isValid: Bool {
        URLSafety.isSafeRefName(base) && URLSafety.isSafeRefName(trainBranchPrefix, prefix: true) && (deployBranch.map { URLSafety.isSafeRefName($0) } ?? true)
            && RepoRef(slug: repo).map { URLSafety.isSafeRefName($0.owner) && URLSafety.isSafeRefName($0.name) && !$0.owner.contains("/") && !$0.name.contains("/") } == true
    }

    /// A repo's `.github/merge-train.json`; keys it leaves out get the defaults.
    public static func parse(_ data: Data, repo: String) -> TrainConfig? {
        guard let o = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else { return nil }
        let d = TrainConfig(repo: repo)
        func text(_ key: String, _ fallback: String) -> String {
            (o[key] as? String).flatMap { $0.isEmpty ? nil : $0 } ?? fallback
        }
        // `deploy` left out: the kit's default deploy branch; `null`: no deploy; an object: its `branch` (default staging)
        var deploy: String? = d.deployBranch
        if let o = o["deploy"] as? [String: Any] { deploy = (o["branch"] as? String).flatMap { $0.isEmpty ? nil : $0 } ?? d.deployBranch }
        else if o["deploy"] is NSNull { deploy = nil }
        return TrainConfig(repo: repo, memberLabel: text("memberLabel", d.memberLabel),
                           failedLabel: text("failedLabel", d.failedLabel), trainTitlePrefix: text("trainTitlePrefix", d.trainTitlePrefix),
                           base: text("base", d.base), trainBranchPrefix: text("trainBranchPrefix", d.trainBranchPrefix), deployBranch: deploy)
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
