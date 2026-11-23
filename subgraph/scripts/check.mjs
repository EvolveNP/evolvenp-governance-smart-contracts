import assert from 'node:assert/strict';
import { readFile } from 'node:fs/promises';
const read = file => readFile(new URL(`../${file}`, import.meta.url), 'utf8');
const [abiText, manifest, mapping, schema] = await Promise.all([
  read('abis/FoundationGrantTreasury.json'), read('subgraph.yaml'), read('src/mapping.ts'), read('schema.graphql'),
]);
function type(input) {
  return input.type === 'tuple' ? `(${input.components.map(type).join(',')})` : input.type;
}
const expected = JSON.parse(abiText).filter(item => item.type === 'event').map(event => ({
  name: event.name,
  operationType: event.name.replace(/([a-z0-9])([A-Z])/g, '$1_$2').toUpperCase(),
  signature: `${event.name}(${event.inputs.map(input => `${input.indexed ? 'indexed ' : ''}${type(input)}`).join(',')})`,
}));
const handlers = [...manifest.matchAll(/- event: (.+)\n\s+handler: (\w+)/g)];
assert.equal(handlers.length, expected.length, 'Every ABI event needs exactly one handler');
for (const event of expected) {
  assert.equal(handlers.filter(match => match[1] === event.signature && match[2] === `handle${event.name}`).length, 1, event.name);
  assert(mapping.includes(`export function handle${event.name}(`), `Missing handler for ${event.name}`);
  assert(schema.includes(`  ${event.operationType}\n`), `Missing operation type for ${event.name}`);
  assert(mapping.includes(`recordOperation(event, treasury, "${event.operationType}")`), `Missing operation for ${event.name}`);
}
assert(schema.includes('type Operation @entity(immutable: true)'));
assert(schema.includes('  type: OperationType!'));
assert(schema.includes('  transactionHash: Bytes!'));
assert(!/type (Activity|\w+Event) @entity/.test(schema), 'Use the unified Operation entity for event history');
console.log(`Checked all ${expected.length} ABI events, handlers, and operation types.`);
