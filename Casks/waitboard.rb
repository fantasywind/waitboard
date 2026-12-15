cask "waitboard" do
  version "0.7.0"
  sha256 "6f5beb5abe79222a4f3ff81c4632d6df81503833162dcd3d42d096baa9e54232"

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
