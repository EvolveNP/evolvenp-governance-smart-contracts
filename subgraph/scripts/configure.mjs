import { readFile, writeFile, rename } from 'node:fs/promises';
import { pathToFileURL } from 'node:url';
import Mustache from 'mustache';

function networkName(value) {
  if (!['mainnet', 'sepolia'].includes(value)) throw new Error('Invalid network');
  return value;
}

export function parseNetworkArgs(args) {
  if (args.length !== 1 || !args[0].startsWith('--network=')) throw new Error('Specify one --network');
  return networkName(args[0].slice(10));
}

export function validateNetworkConfig(config) {
  networkName(config.network);
  const { address, startBlock } = config.Treasury ?? {};
  if (!/^0x[0-9a-f]{40}$/i.test(address) || /^0x0{40}$/i.test(address)) throw new Error('Invalid treasury proxy');
  if (!Number.isSafeInteger(startBlock) || startBlock < 0) throw new Error('Invalid deployment block');
}

export function configureManifest(template, config) {
  validateNetworkConfig(config);
  if (/{{(?!network}}|Treasury\.(address|startBlock)}})/.test(template)) throw new Error('Unknown placeholders');
  return Mustache.render(template, { network: config.network, Treasury: {
    address: config.Treasury.address.toLowerCase(), startBlock: config.Treasury.startBlock,
  } });
}

export async function prepareNetwork(network, root = new URL('../', import.meta.url)) {
  const config = JSON.parse(await readFile(new URL('networks/' + networkName(network) + '.json', root), 'utf8'));
  if (config.network !== network) throw new Error('Network mismatch');
  const template = await readFile(new URL('subgraph.template.yaml', root), 'utf8');
  const temp = new URL('subgraph.yaml.tmp', root);
  await writeFile(temp, configureManifest(template, config));
  await rename(temp, new URL('subgraph.yaml', root));
  return config;
}

if (import.meta.url === pathToFileURL(process.argv[1] ?? '').href) {
  await prepareNetwork(parseNetworkArgs(process.argv.slice(2)));
}
