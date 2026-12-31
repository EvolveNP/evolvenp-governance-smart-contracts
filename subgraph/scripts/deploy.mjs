import { spawnSync } from 'node:child_process';
import { pathToFileURL } from 'node:url';
import { parseNetworkArgs, prepareNetwork } from './configure.mjs';

export function deploymentArguments(config, env) {
  if (typeof config.subgraphName !== 'string' || !/^[a-z0-9-]+$/.test(config.subgraphName)) throw new Error('Invalid subgraphName');
  if (!env.DEPLOY_KEY?.trim()) throw new Error('Missing DEPLOY_KEY');
  return ['deploy', config.subgraphName, '--deploy-key', env.DEPLOY_KEY];
}

if (import.meta.url === pathToFileURL(process.argv[1] ?? '').href) {
  const network = parseNetworkArgs(process.argv.slice(2));
  const args = deploymentArguments(await prepareNetwork(network), process.env);
  process.exitCode = spawnSync('graph', args, { stdio: 'inherit' }).status ?? 1;
}
