# WaitBoard iOS

`xcodegen generate` in this directory creates `WaitBoardiOS.xcodeproj` (not committed). Targets: app, `NotificationService` (NSE), `WaitBoardWidgets` (Live Activity).
Logic lives in the SwiftPM targets `WaitBoardPhone` and `WaitBoardActivity` (`swift test` on macOS).

Simulator build: `xcodebuild -project WaitBoardiOS.xcodeproj -scheme WaitBoard -destination 'platform=iOS Simulator,name=<device>' build` (ad hoc signed, entitlements applied).
Launch flags for screenshots: `--demo`, `--tab <0-4>`, `--appearance light|dark`.

`scripts/sync-strings.sh` rebuilds `Resources/*/Localizable.strings` = Core strings + `Strings/*.strings`; run it after editing either.

Device and TestFlight builds need an Apple Developer team, App IDs for the three bundle ids, the app group `group.io.github.fantasywind.waitboard`, the keychain group `io.github.fantasywind.waitboard.shared`, and an APNs key.

## Device build and install

Team `XPUEJJ8E4J`, automatic signing for `iphoneos` (the simulator stays ad-hoc). The App Group
`group.io.github.fantasywind.waitboard` is created by Xcode on the first signed build.

```sh
heavy xcodebuild -project ios/WaitBoardiOS.xcodeproj -scheme WaitBoard \
  -destination 'id=<device-udid>' -allowProvisioningUpdates build
xcrun devicectl device install app --device <device-udid> <DerivedData>/Build/Products/Debug-iphoneos/WaitBoard.app
xcrun devicectl device process launch --device <device-udid> io.github.fantasywind.waitboard.ios
```

Use the Apple ID signed in to Xcode (Settings > Accounts). Passing an App Store Connect API key
(`-authenticationKeyPath/ID/IssuerID`, key `88452V73JP`) fails with "Authentication failed" for the
App Manager role; the key still works for the App Store Connect REST API. The device must be
unlocked when launching, and the developer profile trusted on first run.
