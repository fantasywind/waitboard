// WaitBoard: menu bar monitor for what you are waiting on (Claude Code sessions, CI, runners).
//   WaitBoard                                   run in the menu bar
//   WaitBoard --snapshot <dir> [--demo] [--no-network]   render PNGs (real local data unless --demo) and exit
//   WaitBoard --probe                           print which board the app would show (agent or standalone) as JSON, exit
//   WaitBoard --snapshot-agent <dir>            render the panel with and without the agent, and a refused change, exit
//   WaitBoard --cli wait|hook|hook-mode ...     the command line tool, see Resources/bin/waitboard
//   WaitBoard --selftest                        load real data, open the panel and a pop-up, print frames, exit
import AppKit
import SwiftUI
import WaitBoardAgentLink
import WaitBoardCore
import WaitBoardHost

let args = CommandLine.arguments

// `waitboard` (Contents/Resources/bin/waitboard) runs this executable with --cli: no NSApplication, no Dock icon, no window.
if args.count > 1, args[1] == "--cli" {
    exit(CLIMain.main(Array(args.dropFirst(2))))
}

// `--probe`: read-only, no window; says as JSON where the app would get its board from and what it would draw.
if args.contains("--probe") { exit(AgentProbe.run()) }

if let i = args.firstIndex(of: "--snapshot-agent"), i + 1 < args.count {
    Snapshot.runAgent(dir: URL(fileURLWithPath: args[i + 1]))
    exit(0)
}

if let i = args.firstIndex(of: "--snapshot"), i + 1 < args.count {
    Snapshot.run(dir: URL(fileURLWithPath: args[i + 1]), demo: args.contains("--demo"), network: !args.contains("--no-network"))
    exit(0)
}

// A client that hung up before it was accepted leaves a socket on which SO_NOSIGPIPE cannot be set, and answering it
// would end the process. A handler, not SIG_IGN: child processes start with the default again.
signal(SIGPIPE) { _ in }

let app = NSApplication.shared
app.setActivationPolicy(.accessory)
EditMenu.install(on: app)
let controller = Controller()
controller.start()
if args.contains(where: { $0.hasPrefix("--relay-") }) { controller.relay.runHeadless(args) }

/// `--selftest` helper: prints PASS / FAIL per check and exits non-zero when any failed.
enum SelfTest {
    static var failures = 0
    static func check(_ name: String, _ ok: Bool, _ detail: String = "") {
        if !ok { failures += 1 }
        print(ok ? "PASS" : "FAIL", name, detail)
    }
    /// Run `steps` one after another, each after its own delay in seconds.
    static func run(_ steps: [(delay: TimeInterval, work: () -> Void)], then done: @escaping () -> Void) {
        guard let first = steps.first else { done(); return }
        DispatchQueue.main.asyncAfter(deadline: .now() + first.delay) {
            first.work()
            run(Array(steps.dropFirst()), then: done)
        }
    }
}

/// Hover rules against the real windows: the demo board is pinned so polling cannot replace it, and the pointer events are fed to the
/// same entry points the row and pop-up views call (the OS does not deliver synthetic mouse events reliably, and warping the cursor
/// would fight the user's own).
func hoverSelfTest(then done: @escaping () -> Void) {
    let c = controller
    let demo = Demo.board()
    c.pinnedBoard = demo
    c.model.board = demo
    c.toggle()
    // a click anywhere else on the machine would close the panel mid-test
    c.monitors.forEach { NSEvent.removeMonitor($0) }
    c.monitors.removeAll()
    guard let ci = demo.ci.first.map({ DetailTarget.ci($0.id) }), let train = demo.train.first.map({ DetailTarget.train($0.id) }) else { done(); return }
    var rowTop: CGFloat = 0
    SelfTest.run([
        (0.6, { SelfTest.check("row frames are measured", c.model.rowFrames[ci] != nil && c.model.rowFrames[train] != nil, "\(c.model.rowFrames.count) rows") }),
        (0.0, { c.hover.row(ci, inside: true) }),
        (0.15, { SelfTest.check("no pop-up before the 0.3 s delay", !c.detail.isVisible && c.model.selected == nil) }),
        (0.30, {
            SelfTest.check("pop-up opens after resting on a row", c.detail.isVisible && c.model.selected == ci, "detail=\(c.detail.frame)")
            rowTop = c.panel.frame.maxY - (c.model.rowFrames[ci]?.minY ?? 0)
            SelfTest.check("pop-up lines up with its row", abs(c.detail.frame.maxY - rowTop) < 2, "popupTop=\(c.detail.frame.maxY) rowTop=\(rowTop)")
        }),
        (0.0, { c.hover.row(ci, inside: false); c.hover.row(train, inside: true) }),
        (0.05, { SelfTest.check("another row switches the pop-up at once", c.model.selected == train && c.detail.isVisible) }),
        (0.0, { c.hover.row(train, inside: false) }),
        (0.15, { c.hover.popup(inside: true) }),
        (0.6, { SelfTest.check("pop-up stays while the pointer is inside it", c.detail.isVisible && c.model.selected == train) }),
        (0.0, { c.hover.popup(inside: false) }),
        (0.15, { SelfTest.check("0.3 s grace after leaving", c.detail.isVisible) }),
        (0.30, { SelfTest.check("pop-up closes after leaving row and pop-up", !c.detail.isVisible && c.model.selected == nil) }),
        (0.0, { c.hover.row(ci, inside: true) }),
        (0.1, { c.hover.row(ci, inside: false) }),
        (0.6, { SelfTest.check("passing over a row opens nothing", !c.detail.isVisible) }),
    ], then: {
        c.close()
        c.pinnedBoard = nil
        done()
    })
}

if args.contains("--selftest") {
    DispatchQueue.main.asyncAfter(deadline: .now() + 12) {
        controller.toggle()
        let b = controller.model.board
        print("statusItem", controller.statusItem.button?.window?.frame ?? .zero, "title", controller.statusItem.button?.attributedTitle.string ?? "")
        print("panel", controller.panel.frame, "visible", controller.panel.isVisible)
        print("board ci=\(b.ci.count) train=\(b.train.count) runners=\(b.runners.count) menu=\(b.menu) banners=\(b.banners.map(\.title))")
        controller.close()
        hoverSelfTest {
            controller.relay.refreshCloud()
            SettingsWindow.shared.show()
            DispatchQueue.main.asyncAfter(deadline: .now() + 2.5) {
                SettingsWindow.shared.visitTabs {
                    // the cloud agent dialog, drawn in a window of its own
                    if let dir = ProcessInfo.processInfo.environment["WB_SELFTEST_SHOTS"] {
                        let host = NSHostingView(rootView: CloudAgentEnableSheet(model: controller.settingsModel.relay, isPresented: .constant(true)).background(Color(nsColor: .windowBackgroundColor)))
                        let w = NSWindow(contentRect: NSRect(origin: .zero, size: host.fittingSize), styleMask: [.titled], backing: .buffered, defer: false)
                        w.appearance = NSAppearance(named: .aqua)
                        w.contentView = host
                        w.orderFrontRegardless()
                        DispatchQueue.main.asyncAfter(deadline: .now() + 0.8) {
                            SelfTestShot.write(host, to: dir + "/cloud-agent-sheet.png")
                            exit(SelfTest.failures == 0 ? 0 : 1)
                        }
                    } else { exit(SelfTest.failures == 0 ? 0 : 1) }
                }
            }
        }
    }
}
app.run()
