import XCTest
@testable import WaitBoardCore

func pr(_ n: Int, _ title: String, ago: TimeInterval = 600) -> TrainPassenger {
    TrainPassenger(number: n, title: title, url: "https://github.com/Acme/Widget/pull/\(n)", updatedAt: t0.addingTimeInterval(-ago))
}

func data(train: Bool = false, members: [Int] = [101, 102], passengers: [Int] = [], removed: [Int] = [], ci: TrainCI? = nil, trainAge: TimeInterval = 60,
                  release: TimeInterval? = nil, comment: TimeInterval? = nil, passengerAge: TimeInterval = 3600) -> TrainData {
    var d = TrainData(repo: "Acme/Widget", fetchedAt: t0)
    d.driver = "bot"
    if train {
        d.train = TrainPRInfo(number: 120, title: "train: #101 #102", url: "https://github.com/Acme/Widget/pull/120", author: "bot", headSha: "abc", updatedAt: t0.addingTimeInterval(-trainAge), members: members)
    }
    d.ci = ci
    d.passengers = passengers.map { pr($0, "PR \($0)", ago: passengerAge) }
    d.removed = removed.map { pr($0, "PR \($0)") }
    d.lastRelease = release.map { t0.addingTimeInterval(-$0) }
    d.lastComment = comment.map { t0.addingTimeInterval(-$0) }
    return d
}
