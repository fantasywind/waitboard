// Runs case files against a driver process that speaks JSON lines on stdin and stdout.
import { spawn, type ChildProcessWithoutNullStreams } from 'node:child_process';
import { readdirSync, readFileSync, statSync } from 'node:fs';
import { join } from 'node:path';
import { createInterface } from 'node:readline';
import { mismatches, type Case, type CaseFile, type Json } from './protocol';

export interface Driver {
  call(command: Record<string, Json>): Promise<Record<string, Json>>;
  close(): Promise<void>;
}

export interface DriverTimeouts {
  /** One step once the driver has answered at least once. */
  readonly stepMs: number;
  /** The first step: a driver may have to build itself first (`swift run`, the esbuild bundle). */
  readonly startupMs: number;
}

const fromEnv = (name: string, fallback: number): number => {
  const n = Number(process.env[name]);
  return Number.isFinite(n) && n > 0 ? n : fallback;
};

export const defaultTimeouts = (): DriverTimeouts => ({
  stepMs: fromEnv('WB_STEP_TIMEOUT_MS', 10_000),
  startupMs: fromEnv('WB_STARTUP_TIMEOUT_MS', 300_000),
});

/**
 * Starts `argv[0]` with the rest as arguments and talks to it line by line. A step the driver does not answer in time fails with
 * `driverTimeout` and the driver is killed, so every later step fails at once instead of hanging the run.
 */
export function startDriver(
  argv: readonly string[],
  cwd: string,
  timeouts: DriverTimeouts = defaultTimeouts(),
): Driver {
  const child: ChildProcessWithoutNullStreams = spawn(argv[0] ?? '', argv.slice(1), {
    cwd,
    stdio: ['pipe', 'pipe', 'pipe'],
  });
  const pending = new Map<number, (r: Record<string, Json>) => void>();
  let stderr = '';
  let exited: string | null = null;
  child.stderr.on('data', (d: Buffer) => {
    stderr += d.toString();
  });
  createInterface({ input: child.stdout }).on('line', (line) => {
    try {
      const r = JSON.parse(line) as Record<string, Json>;
      const resolve = typeof r['id'] === 'number' ? pending.get(r['id']) : undefined;
      if (resolve !== undefined) {
        pending.delete(r['id'] as number);
        resolve(r);
      }
    } catch {
      // a driver may print build noise; only lines that parse and carry a known id count
    }
  });
  child.on('exit', (code) => {
    exited = `driver exited with ${String(code)}\n${stderr.slice(-2000)}`;
    for (const [id, resolve] of pending) resolve({ id, ok: false, error: 'driverExited', detail: exited });
    pending.clear();
  });
  let next = 1;
  let answered = false;
  return {
    call: (command) =>
      new Promise((resolve) => {
        if (exited !== null) return resolve({ ok: false, error: 'driverExited', detail: exited });
        const id = next++;
        const limit = answered ? timeouts.stepMs : timeouts.startupMs;
        const timer = setTimeout(() => {
          pending.delete(id);
          exited = `driver did not answer ${String(command['cmd'])} within ${String(limit)} ms\n${stderr.slice(-2000)}`;
          child.kill();
          resolve({ id, ok: false, error: 'driverTimeout', detail: exited });
        }, limit);
        pending.set(id, (r) => {
          clearTimeout(timer);
          answered = true;
          resolve(r);
        });
        child.stdin.write(JSON.stringify({ ...command, id }) + '\n');
      }),
    close: () =>
      new Promise((resolve) => {
        if (child.exitCode !== null || child.signalCode !== null) return resolve();
        child.once('exit', () => resolve());
        child.stdin.end();
        setTimeout(() => child.kill(), 3000).unref();
      }),
  };
}

export interface CaseResult {
  readonly file: string;
  readonly name: string;
  readonly requirements: readonly number[];
  readonly passed: boolean;
  readonly failures: readonly string[];
}

export async function runCase(driver: Driver, file: string, c: Case): Promise<CaseResult> {
  const failures: string[] = [];
  for (const [i, step] of c.steps.entries()) {
    const { expect: expected, ...command } = step;
    const reply = await driver.call(command as Record<string, Json>);
    const { id: _id, ...rest } = reply;
    for (const m of mismatches(expected, rest as Json)) failures.push(`step ${i} (${step.cmd}) ${m}`);
  }
  return { file, name: c.name, requirements: c.requirements, passed: failures.length === 0, failures };
}

export function caseFiles(root: string): string[] {
  const walk = (dir: string): string[] =>
    readdirSync(dir).flatMap((n) => {
      const p = join(dir, n);
      return statSync(p).isDirectory() ? walk(p) : n.endsWith('.json') ? [p] : [];
    });
  return ['vectors/v1', 'scenarios'].flatMap((d) => walk(join(root, d))).sort();
}

export const loadFile = (path: string): CaseFile => JSON.parse(readFileSync(path, 'utf8')) as CaseFile;

/** `name` is the driver's name (`ts`, `swift`): cases that list other drivers in `only` are left out. */
export async function runAll(driver: Driver, root: string, name?: string): Promise<CaseResult[]> {
  const out: CaseResult[] = [];
  for (const path of caseFiles(root)) {
    const rel = path.slice(root.length + 1);
    for (const c of loadFile(path).cases) {
      if (c.only !== undefined && name !== undefined && !c.only.includes(name)) continue;
      out.push(await runCase(driver, rel, c));
    }
  }
  return out;
}

export function report(results: readonly CaseResult[]): string {
  const failed = results.filter((r) => !r.passed);
  const lines = [`${results.length - failed.length} of ${results.length} cases passed`];
  for (const r of failed) {
    lines.push(`FAIL ${r.file} :: ${r.name} (requirements ${r.requirements.join(', ')})`);
    for (const f of r.failures) lines.push(`  ${f}`);
  }
  return lines.join('\n');
}
