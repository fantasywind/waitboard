// The only ambient APIs this package uses; every JS runtime it targets (Node, Workers, QuickJS with the host's text codec) provides them.
declare class TextEncoder {
  encode(input?: string): Uint8Array;
}
declare class TextDecoder {
  constructor(label?: string, options?: { fatal?: boolean });
  decode(input?: Uint8Array): string;
}
