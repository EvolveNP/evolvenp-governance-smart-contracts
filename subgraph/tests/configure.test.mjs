import test from 'node:test';
import assert from 'node:assert/strict';
import { mkdtemp, readFile, writeFile, mkdir, rm } from 'node:fs/promises';
import { tmpdir } from 'node:os';
import { join } from 'node:path';
import { pathToFileURL } from 'node:url';
import { configureManifest, parseNetworkArgs, prepareNetwork, validateNetworkConfig } from '../scripts/configure.mjs';
import { deploymentArguments } from '../scripts/deploy.mjs';
const template = await readFile(new URL('../subgraph.template.yaml', import.meta.url), 'utf8');
const config = network => ({ network, subgraphName: `foundation-grant-treasury-${network}`, Treasury: {
  address: '0x00000000000000000000000000000000000000AB', startBlock: 123,
} });

test('both network configs render the full event manifest and deployment block', () => {
  for (const network of ['sepolia', 'mainnet']) {
    const manifest = configureManifest(template, config(network));
    assert(manifest.includes(`network: ${network}`));
    assert(manifest.includes('address: "0x00000000000000000000000000000000000000ab"'));
    assert(manifest.includes('startBlock: 123'));
    assert(!manifest.includes('{{'));
    assert.equal([...manifest.matchAll(/- event:/g)].length, 16);
  }
});

test('unconfigured networks, malformed addresses and unsafe blocks are rejected', async () => {
  for (const network of ['sepolia', 'mainnet']) {
    const actual = JSON.parse(await readFile(new URL(`../networks/${network}.json`, import.meta.url), 'utf8'));
    assert.equal(actual.network, network);
  }
  for (const address of [null, '', '0x123', '0x' + '00'.repeat(20)]) {
    assert.throws(() => validateNetworkConfig({ ...config('sepolia'), Treasury: { address, startBlock: 123 } }), /proxy/);
  }
  for (const startBlock of [null, '', '123', -1, 1.5, Number.MAX_SAFE_INTEGER + 1]) {
    assert.throws(() => validateNetworkConfig({ ...config('sepolia'), Treasury: { ...config('sepolia').Treasury, startBlock } }), /deployment block/);
  }
  assert.throws(() => configureManifest(template, config('../mainnet')));
  assert.throws(() => configureManifest(template + '\n{{Unknown.address}}', config('mainnet')), /placeholders/);
});

test('network CLI accepts one explicit network and rejects overrides and path traversal', () => {
  assert.equal(parseNetworkArgs(['--network=mainnet']), 'mainnet');
  for (const args of [[], ['--network=../mainnet'], ['--network=mainnet', '--network=sepolia'], ['--address=0x123']]) {
    assert.throws(() => parseNetworkArgs(args));
  }
});

test('generation switches networks atomically and preserves previous manifest on invalid config', async () => {
  const directory = await mkdtemp(join(tmpdir(), 'treasury-subgraph-'));
  const root = pathToFileURL(directory + '/');
  try {
    await mkdir(join(directory, 'networks'));
    await writeFile(new URL('subgraph.template.yaml', root), template);
    for (const network of ['sepolia', 'mainnet']) {
      await writeFile(new URL(`networks/${network}.json`, root), JSON.stringify(config(network)));
      await prepareNetwork(network, root);
      assert.equal(await readFile(new URL('subgraph.yaml', root), 'utf8'), configureManifest(template, config(network)));
    }
    const before = await readFile(new URL('subgraph.yaml', root), 'utf8');
    await writeFile(new URL('networks/sepolia.json', root), JSON.stringify({ ...config('sepolia'), Treasury: {} }));
    await assert.rejects(prepareNetwork('sepolia', root), /proxy/);
    assert.equal(await readFile(new URL('subgraph.yaml', root), 'utf8'), before);
    await writeFile(new URL('networks/sepolia.json', root), JSON.stringify(config('mainnet')));
    await assert.rejects(prepareNetwork('sepolia', root), /match/);
  } finally { await rm(directory, { recursive: true, force: true }); }
});

test('deploy uses each network target and requires a key without embedding credentials', () => {
  for (const network of ['sepolia', 'mainnet']) {
    const settings = config(network);
    assert.deepEqual(deploymentArguments(settings, { DEPLOY_KEY: 'test-only' }), [
      'deploy', settings.subgraphName, '--deploy-key', 'test-only',
    ]);
    assert.throws(() => deploymentArguments(settings, {}), /DEPLOY_KEY/);
    assert.throws(() => deploymentArguments({ ...settings, subgraphName: null }, { DEPLOY_KEY: 'test-only' }), /subgraphName/);
  }
});
