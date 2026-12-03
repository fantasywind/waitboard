cask "waitboard" do
  version "0.3.0"
  sha256 "7665961c0406679681bdc780304cfbb89a02192d096a94f8f52068334735e71d"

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
