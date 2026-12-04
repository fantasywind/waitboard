cask "waitboard" do
  version "0.3.1"
  sha256 "e6334c0883c6c9028f678d3ffc90e571585c70b36cc3e0b893cda682547f46e5"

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
