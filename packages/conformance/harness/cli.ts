// `tsx harness/cli.ts -- <driver command...>`: runs every case against that driver and exits non-zero when any fails.
import { dirname, join } from 'node:path';
import { fileURLToPath } from 'node:url';
import { report, runAll, startDriver } from './run';

const root = join(dirname(fileURLToPath(import.meta.url)), '..');
const argv = process.argv.slice(process.argv.indexOf('--') + 1);
if (argv.length === 0) {
  console.error('usage: cli.ts -- <driver command...>');
  process.exit(2);
}
const driver = startDriver(argv, process.env['WB_DRIVER_CWD'] ?? root);
const results = await runAll(driver, root, process.env['WB_DRIVER']);
await driver.close();
console.log(report(results));
process.exit(results.every((r) => r.passed) ? 0 : 1);
