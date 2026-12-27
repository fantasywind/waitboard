cask "waitboard" do
  version "0.10.2"
  sha256 "85b2dd57a5ab252244e0d8f14beb4ce1a1e21c6208cdfa244e903eb1e8b2f997"

  url "https://github.com/fantasywind/waitboard/releases/download/v#{version}/WaitBoard-#{version}.zip"
  name "WaitBoard"
  desc "Menu bar monitor for what you are waiting on: Claude Code sessions, CI and runners"
  homepage "https://github.com/fantasywind/waitboard"

  depends_on macos: :ventura

  app "WaitBoard.app"
  binary "#{appdir}/WaitBoard.app/Contents/Resources/bin/waitboard"

  # Runs on install and on `brew upgrade` (Homebrew's upgrade installs the new cask's artifacts, postflight included). A LaunchAgent that is already loaded keeps
  # running the old binary after the app bundle is replaced, so it is restarted; when it is not loaded (first install, or never set up) nothing happens.
  postflight do
    agent = "gui/#{Process.uid}/com.waitboard.agent"
    loaded = system_command("/bin/launchctl", args: ["print", agent], print_stderr: false, must_succeed: false).exit_status.zero?
    system_command "/bin/launchctl", args: ["kickstart", "-k", agent] if loaded
  end

  # `uninstall` also runs on `brew upgrade`, so the LaunchAgent must not be
  # removed here. Run `waitboard daemon uninstall` before removing the cask.
  uninstall quit: "io.github.fantasywind.waitboard"

  # The relay identity of this Mac is kept in generic password items of the service
  # com.waitboard.relay.identity (one per key: signKey, kxKey, config, vault.key.N, ...).
  # `security delete-generic-password -s` removes one item per call, so the script runs it until none is left.
  # macOS may ask once for the login keychain password.
  zap launchctl: "com.waitboard.agent",
      script:    {
        executable: "/bin/sh",
        args:       ["-c", "while /usr/bin/security delete-generic-password -s com.waitboard.relay.identity >/dev/null 2>&1; do :; done"],
      },
      trash:     [
    "~/Library/LaunchAgents/com.waitboard.agent.plist",
    "~/Library/Application Support/WaitBoard",
    "~/Library/Logs/WaitBoard",
    "~/Library/Preferences/io.github.fantasywind.waitboard.plist",
  ]
end
