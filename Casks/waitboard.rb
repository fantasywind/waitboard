cask "waitboard" do
  version "0.3.3"
  sha256 "deef21dc8255849df0d93bedb514a54b2ee356ea31c0a4bf2c667e0d509d68a8"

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
