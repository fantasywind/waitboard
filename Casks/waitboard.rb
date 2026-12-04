cask "waitboard" do
  version "0.4.0"
  sha256 "1eacb6a83d4131d911169f39434da6830e31c8b33fbcd4944ef84bf27b5f161f"

  url "https://github.com/fantasywind/waitboard/releases/download/v#{version}/WaitBoard-#{version}.zip"
  name "WaitBoard"
  desc "Menu bar monitor for what you are waiting on: Claude Code sessions, CI and runners"
  homepage "https://github.com/fantasywind/waitboard"

  depends_on macos: :ventura

  app "WaitBoard.app"
  binary "#{appdir}/WaitBoard.app/Contents/Resources/bin/waitboard"

  uninstall quit: "io.github.fantasywind.waitboard"

  zap trash: [
    "~/Library/Application Support/WaitBoard",
    "~/Library/Logs/WaitBoard",
    "~/Library/Preferences/io.github.fantasywind.waitboard.plist",
  ]
end
