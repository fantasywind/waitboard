import type { Fanout, ServerMessage } from '../core/ports';

export interface SocketAttachment {
  deviceId: string;
  kind: string;
  connectedAt: number;
}

/** Fanout over hibernatable WebSockets: sockets are tagged with the device id when accepted. */
export class DoFanout implements Fanout {
  constructor(private readonly ctx: DurableObjectState) {}

  send(deviceId: string, msg: ServerMessage): boolean {
    const sockets = this.ctx.getWebSockets(deviceId);
    if (sockets.length === 0) return false;
    const text = JSON.stringify(msg);
    let sent = false;
    for (const ws of sockets) {
      try {
        ws.send(text);
        sent = true;
      } catch {
        // socket already closing; the device catches up over HTTP
      }
    }
    return sent;
  }

  broadcast(msg: ServerMessage, filter?: (deviceId: string) => boolean): void {
    const text = JSON.stringify(msg);
    for (const ws of this.ctx.getWebSockets()) {
      const att = ws.deserializeAttachment() as SocketAttachment | null;
      if (!att || (filter && !filter(att.deviceId))) continue;
      try {
        ws.send(text);
      } catch {
        // ignore
      }
    }
  }

  close(deviceId: string, code: number): void {
    for (const ws of this.ctx.getWebSockets(deviceId)) {
      try {
        ws.close(code, 'closed by relay');
      } catch {
        // already closed
      }
    }
  }
}
