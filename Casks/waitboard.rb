cask "waitboard" do
  version "0.1.2"
  sha256 "6bdd6406fc0812f6864ed4dafb51cd90a75b6e725b2b7c4488e091f9c52f2fe0"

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
