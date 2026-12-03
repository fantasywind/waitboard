cask "waitboard" do
  version "0.1.1"
  sha256 "e2bcaf3c6aadbbcd4259d432898af26ebc4123a5a5a6d700a1c2d6c4d6b1d2aa"

  url "https://github.com/fantasywind/waitboard/releases/download/v#{version}/WaitBoard-#{version}.zip"
  name "WaitBoard"
  desc "Menu bar monitor for what you are waiting on: Claude Code sessions, CI and runners"
  homepage "https://github.com/fantasywind/waitboard"

  depends_on macos: ">= :ventura"

  app "WaitBoard.app"

  uninstall quit: "io.github.fantasywind.waitboard"

  zap trash: [
    "~/Library/Application Support/WaitBoard",
    "~/Library/Preferences/io.github.fantasywind.waitboard.plist",
  ]
end
