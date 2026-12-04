cask "waitboard" do
  version "0.5.0"
  sha256 "f7c9c6bcc0c154f2c66d28be76869ea6d3fdb0d88af9ea24b69cf06fdf85702a"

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
