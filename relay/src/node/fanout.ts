import type { WebSocket } from 'ws';
import type { Fanout, ServerMessage } from '../core/ports';

const CLOSE_GRACE_MS = 2000;

/** Plain-socket Fanout for the Node relay (hibernation is emulated: sockets simply stay open). */
export class WsFanout implements Fanout {
  private readonly sockets = new Map<string, Set<WebSocket>>();

  add(deviceId: string, ws: WebSocket): void {
    const set = this.sockets.get(deviceId) ?? new Set<WebSocket>();
    set.add(ws);
    this.sockets.set(deviceId, set);
  }

  remove(deviceId: string, ws: WebSocket): void {
    const set = this.sockets.get(deviceId);
    set?.delete(ws);
    if (set?.size === 0) this.sockets.delete(deviceId);
  }

  send(deviceId: string, msg: ServerMessage): boolean {
    const set = this.sockets.get(deviceId);
    if (!set || set.size === 0) return false;
    const text = JSON.stringify(msg);
    let sent = false;
    for (const ws of set) {
      if (ws.readyState === ws.OPEN) {
        ws.send(text);
        sent = true;
      }
    }
    return sent;
  }

  broadcast(msg: ServerMessage, filter?: (deviceId: string) => boolean): void {
    for (const id of this.sockets.keys()) if (!filter || filter(id)) this.send(id, msg);
  }

  close(deviceId: string, code: number): void {
    for (const ws of this.sockets.get(deviceId) ?? []) {
      ws.close(code);
      // a peer that ignores the close handshake must not keep the socket (and its place in memory) alive
      setTimeout(() => ws.terminate(), CLOSE_GRACE_MS).unref();
    }
    this.sockets.delete(deviceId);
  }

  closeAll(code: number): void {
    for (const id of [...this.sockets.keys()]) this.close(id, code);
  }
}
