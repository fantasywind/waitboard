// waitboard-agent: a headless device that polls GitHub for the other devices (relay DESIGN 8.1).
//   waitboard-agent run [--simulate mac|ios] [--github-api <url>]
//   waitboard-agent pair '<link>'
//   waitboard-agent leave                       revoke this agent and forget its identity
//   waitboard-agent status
import { errorText, EXIT, leaveCommand, pairCommand, run, statusCommand, stderrLogger } from './node/agent';
import { parseConfig } from './node/config';

async function main(argv: readonly string[]): Promise<number> {
  const command = argv[0] ?? 'run';
  const config = parseConfig(argv, process.env);
  switch (command) {
    case 'run': {
      const stop = new Promise<void>((resolve) => {
        process.once('SIGTERM', resolve);
        process.once('SIGINT', resolve);
      });
      return run(config, process.env, stop);
    }
    case 'pair': {
      const link = argv[1];
      if (link === undefined) {
        stderrLogger("usage: waitboard-agent pair '<link>'");
        return EXIT.usage;
      }
      return pairCommand(config, link);
    }
    case 'leave':
      return leaveCommand(config);
    case 'status':
      return statusCommand(config);
    default:
      stderrLogger(`unknown command ${command}`);
      return EXIT.usage;
  }
}

main(process.argv.slice(2)).then(
  (code) => process.exit(code),
  (e: unknown) => {
    stderrLogger(`error: ${errorText(e)}`);
    process.exit(EXIT.failure);
  },
);
