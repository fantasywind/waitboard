/**
 * One error type for the whole client protocol. `code` is the fixed name the conformance suite compares (DESIGN engine 11.3); it is the
 * Swift case name (`EnvelopeError`, `EnrollmentError`, `RequestRejection`, ...), so both implementations report the same word.
 */
export class RelayError extends Error {
  readonly code: string;
  constructor(code: string, detail?: string) {
    super(detail === undefined ? code : `${code}: ${detail}`);
    this.name = 'RelayError';
    this.code = code;
  }
}

export const fail = (code: string, detail?: string): never => {
  throw new RelayError(code, detail);
};

/** The code of an error thrown by this package, or `other` for anything else. */
export const codeOf = (e: unknown): string => (e instanceof RelayError ? e.code : 'other');
