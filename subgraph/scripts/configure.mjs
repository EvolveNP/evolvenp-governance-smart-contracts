import { readFile, writeFile } from 'node:fs/promises';
import { pathToFileURL } from 'node:url';

export function configureManifest(template, { address, startBlock, network = 'mainnet' }) {
  if (!/^0x[0-9a-fA-F]{40}$/.test(address ?? '') || /^0x0{40}$/i.test(address)) {
    throw new Error('Supply a nonzero treasury proxy with --address=0x...');
  }
  if (!/^(0|[1-9][0-9]*)$/.test(startBlock ?? '') || !Number.isSafeInteger(Number(startBlock))) {
    throw new Error('Supply the proxy deployment block with --start-block=NUMBER');
  }
  if (!/^[a-z0-9][a-z0-9-]*$/.test(network)) throw new Error('Invalid Graph network name');
  return template.replace('network: mainnet', `network: ${network}`)
    .replace('address: "0x0000000000000000000000000000000000000000"', `address: "${address.toLowerCase()}"`)
    .replace('startBlock: 0', `startBlock: ${startBlock}`);
}

if (process.argv[1] && import.meta.url === pathToFileURL(process.argv[1]).href) {
  const options = Object.fromEntries(process.argv.slice(2).map(argument => {
    const match = /^--(address|start-block|network)=(.+)$/.exec(argument);
    if (!match) throw new Error(`Unknown option ${argument}`);
    return [match[1] === 'start-block' ? 'startBlock' : match[1], match[2]];
  }));
  const template = await readFile(new URL('../subgraph.yaml', import.meta.url), 'utf8');
  await writeFile(new URL('../subgraph.deployment.yaml', import.meta.url), configureManifest(template, options));
  console.log('Wrote subgraph.deployment.yaml. Verify its proxy and deployment block before deployment.');
}
