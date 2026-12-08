// The ActivityKit attributes of the summary Live Activity, compiled into the app (starts and updates it) and the widget extension (draws it).
// The type name is part of the push protocol: the relay sends it as `attributes-type` with a push-to-start (relay DESIGN 7.5), and the attributes are empty.
// One card for every CI the user wants to hear about, so the attributes carry nothing.
import ActivityKit
import WaitBoardActivity

struct WaitBoardActivityAttributes: ActivityAttributes {
    /// `{v, id, c, s, w}` on the wire; the widget opens `w` with this phone's own widget key from the app group container (`LiveStateOpener`).
    typealias ContentState = LiveActivityWire
}
