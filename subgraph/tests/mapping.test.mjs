import test from 'node:test';
import assert from 'node:assert/strict';
import { readFileSync } from 'node:fs';
import { stripTypeScriptTypes } from 'node:module';

// Run actual handler code with an in-memory Graph host. graph build checks WASM separately.
const read = file => readFileSync(new URL(`../${file}`, import.meta.url), 'utf8');
const schema = read('schema.graphql');
const nativeBigInt = globalThis.BigInt;
class Integer {
  constructor(value) { this.value = nativeBigInt(value); }
  static zero() { return new Integer(0); }
  static fromI32(value) { return new Integer(value); }
  plus(other) { return new Integer(this.value + other.value); }
  minus(other) { return new Integer(this.value - other.value); }
  leftShift(bits) { return new Integer(this.value << nativeBigInt(bits)); }
  isZero() { return this.value === 0n; }
  toI32() { return Number(this.value); }
  toString() { return this.value.toString(); }
}
class Hex {
  constructor(value) { this.value = value.toLowerCase(); }
  toHexString() { return this.value; }
  equals(other) { return this.value === other.value; }
  concat(other) { return new Hex(this.value + other.value.slice(2)); }
  concatI32(value) {
    const buffer = Buffer.alloc(4);
    buffer.writeInt32LE(value);
    return new Hex(this.value + buffer.toString('hex'));
  }
}
const hex = number => new Hex('0x' + nativeBigInt(number).toString(16).padStart(40, '0'));
const integer = value => new Integer(value);
const proxy = hex(1), usdc = hex(2), weth = hex(3), donor = hex(4), foundation = hex(5);
const entityNames = [...schema.matchAll(/type (\w+) @entity/g)].map(match => match[1]);
const eventNames = JSON.parse(read('abis/FoundationGrantTreasury.json')).filter(item => item.type === 'event').map(item => item.name);
function harness(metadata = { name: 'USD Coin', symbol: 'USDC', decimals: 6 }) {
  const metadataCalls = [];
  const store = new Map();
  const entities = {};
  const key = value => value instanceof Hex ? value.toHexString() : value;
  for (const name of entityNames) {
    const body = new RegExp(`type ${name} @entity[^]*?\\{([^]*?)\\n\\}`).exec(schema)[1];
    const required = [...body.matchAll(/^\s+(\w+): (\w+)!/gm)].map(match => match[1]);
    entities[name] = class {
      constructor(id) { this.id = id; }
      static load(id) {
        const value = store.get(`${name}:${key(id)}`);
        return value ? Object.assign(new entities[name](id), value) : null;
      }
      save() {
        for (const field of required) assert(this[field] !== undefined && this[field] !== null, `${name}.${field}`);
        store.set(`${name}:${key(this.id)}`, { ...this });
      }
    };
  }
  const source = file => stripTypeScriptTypes(read(file).replace(/import\s*\{[^]*?\}\s*from\s*'[^']+';\n/g, ''), { mode: 'strip' }).replace(/export /g, '');
  const dependencies = {
    ...entities, BigInt: Integer,
    ERC20Metadata: { bind: address => Object.fromEntries(['name', 'symbol', 'decimals'].map(field => [
      `try_${field}`, () => {
        metadataCalls.push({ address, field });
        return { reverted: metadata[field] == null, value: metadata[field] };
      },
    ])) },
    FoundationGrantTreasury: { bind: () => ({ foundationAddress: () => foundation, usdc: () => usdc, weth: () => weth }) },
    log: { critical: message => { throw new Error(message); } },
  };
  const run = new Function(...Object.keys(dependencies), `${source('src/state.ts')}\n${source('src/mapping.ts')}\nreturn {${eventNames.map(name => `handle${name}`).join(',')}};`);
  const handlers = run(...Object.values(dependencies));
  let logIndex = 0;
  const send = (name, params, options = {}) => {
    const event = {
      address: options.address ?? proxy, params, logIndex: integer(logIndex++),
      block: { number: integer(100), timestamp: integer(options.timestamp ?? 1000) },
      transaction: { hash: new Hex('0x' + '01'.repeat(32)), from: donor },
    };
    handlers[`handle${name}`](event);
    const id = event.address.concat(event.transaction.hash).concatI32(event.logIndex.toI32());
    const operation = entities.Operation.load(id);
    assert(operation, `Missing operation for ${name}`);
    assert.equal(operation.type, name.replace(/([a-z0-9])([A-Z])/g, '$1_$2').toUpperCase());
    assert(operation.transactionHash.equals(event.transaction.hash));
    function checkPayload(payload, prefix = '') {
      for (const [key, value] of Object.entries(payload)) {
        const field = prefix ? prefix + key[0].toUpperCase() + key.slice(1) : key;
        if (value instanceof Hex || value instanceof Integer || typeof value !== 'object') {
          assert.deepEqual(operation[field], value, `${name}.${field}`);
        } else checkPayload(value, field);
      }
    }
    checkPayload(params);
  };
  const load = (name, id) => entities[name].load(id);
  const all = name => [...store.entries()].filter(([id]) => id.startsWith(`${name}:`)).map(([, value]) => value);
  return { send, load, all, metadataCalls, treasury: () => load('Treasury', proxy.toHexString()),
    contribution: id => load('Contribution', `${proxy.toHexString()}-${id}`),
    ticket: id => load('Ticket', `${proxy.toHexString()}-${id}`) };
}
const receive = (h, id, asset, amount, options) => h.send('ContributionReceived', {
  contributionId: integer(id), contributor: donor, asset, amount: integer(amount),
}, options);
function convert(h, input, output, remaining, options) {
  h.send('ContributionConverted', { contributionId: integer(2), asset: weth, inputSpent: integer(input), usdcReceived: integer(output), remainingInput: integer(remaining) }, options);
  h.send('RouteSettled', { contributionId: integer(2), backend: 2, usedFallback: true }, options);
}
const createTicket = (h, id, amount) => h.send('TicketCreated', {
  ticketId: integer(id), recipient: donor, amount: integer(amount), applicationHash: hex(99),
});

test('USDC and partial conversions preserve balances across repeated attempts in one transaction', () => {
  const h = harness();
  receive(h, 1, usdc, 100);
  receive(h, 2, weth, 1000);
  h.send('RouteAttemptFailed', { contributionId: integer(2), backend: 2 });
  convert(h, 400, 50, 600);
  assert.equal(h.contribution(2).status, 'PENDING');
  assert.equal(h.contribution(2).nextAttemptAt.toString(), '1000');
  h.send('RouteAttemptFailed', { contributionId: integer(2), backend: 2 });
  h.send('RouteAttemptFailed', { contributionId: integer(2), backend: 2 });
  h.send('ConversionFailed', { contributionId: integer(2), nextAttemptAt: integer(2000) });
  assert.equal(h.contribution(2).nextAttemptAt.toString(), '2000');
  convert(h, 600, 70, 0, { timestamp: 2000 });
  assert.equal(h.treasury().availableUSDC.toString(), '220');
  assert.equal(h.treasury().totalDirectUSDC.toString(), '100');
  assert.equal(h.treasury().totalConvertedUSDC.toString(), '120');
  assert.equal(h.contribution(1).status, 'CONVERTED');
  assert.equal(h.contribution(2).status, 'CONVERTED');
  assert.equal(h.contribution(2).remainingInput.toString(), '0');
  assert.equal(h.contribution(2).cumulativeUSDC.toString(), '120');
  assert.equal(h.contribution(2).failedAttempts.toString(), '1');
  assert.equal(h.contribution(2).attemptCount.toString(), '3');
  assert.equal(h.load('Asset', `${proxy.toHexString()}-${weth.toHexString()}`).pendingBalance.toString(), '0');
  assert.deepEqual(h.all('ConversionAttempt').map(a => a.status), ['SETTLED', 'FAILED', 'SETTLED']);
  const failures = h.all('Operation').filter(operation => operation.type === 'ROUTE_ATTEMPT_FAILED');
  assert.equal(failures[1].attempt, failures[2].attempt);
  assert.notEqual(failures[0].attempt, failures[1].attempt);
});

test('ticket creation reserves no funds and paid and cancelled tickets reduce pending obligations', () => {
  const h = harness();
  receive(h, 1, usdc, 500);
  createTicket(h, 1, 200);
  createTicket(h, 2, 900);
  assert.equal(h.treasury().availableUSDC.toString(), '500');
  assert.equal(h.treasury().pendingTicketUSDC.toString(), '1100');
  h.send('ConversionPauseUpdated', { paused: true });
  h.send('AssetAllowlistUpdated', { token: usdc, allowed: false });
  h.send('GrantPaid', { ticketId: integer(1), recipient: donor, amount: integer(200) });
  h.send('TicketCancelled', { ticketId: integer(2) });
  assert.equal(h.treasury().availableUSDC.toString(), '300');
  assert.equal(h.treasury().totalPaidUSDC.toString(), '200');
  assert.equal(h.treasury().pendingTicketUSDC.toString(), '0');
  assert.equal(h.ticket(1).status, 'PAID');
  assert.equal(h.ticket(2).status, 'CANCELLED');
  assert.equal(h.all('Operation').length, 7);
});

test('configuration and upgrade history retains all event payloads and current values', () => {
  const h = harness();
  h.send('Initialized', { version: integer(1) });
  h.send('Upgraded', { implementation: hex(42) });
  const integration = Object.fromEntries(['universalRouter', 'v3Quoter', 'v3Factory'].map((name, i) => [name, hex(10 + i)]));
  h.send('RoutingIntegrationUpdated', { integration });
  const safeguards = Object.fromEntries(['slippage', 'maxPriceImpact', 'maxDeviation', 'twapWindow', 'maxDeadlineDelay', 'retryDelay', 'executionGasLimit', 'minLiquidity'].map(name => [name, integer(1)]));
  h.send('SafeguardsUpdated', { safeguards });
  h.send('ConversionOperatorUpdated', { operator: donor, allowed: true });
  h.send('ConversionOperatorUpdated', { operator: donor, allowed: false });
  h.send('RoutingPermissionUpdated', { kind: 2, target: donor, allowed: true });
  h.send('RoutingPermissionUpdated', { kind: 2, target: donor, allowed: false });
  h.send('ConversionPauseUpdated', { paused: false });
  assert.equal(h.treasury().initializedVersion.toString(), '1');
  assert(h.treasury().implementation.equals(hex(42)));
  assert.equal(h.treasury().conversionPaused, false);
  assert.equal(h.all('Operator')[0].allowed, false);
  assert.equal(h.all('RoutingPermission')[0].allowed, false);
  assert.equal(h.all('Operation').filter(operation => operation.type === 'ROUTING_PERMISSION_UPDATED').length, 2);
  assert(h.all('Operation').find(operation => operation.type === 'ROUTING_INTEGRATION_UPDATED').integrationV3Factory.equals(integration.v3Factory));
  assert.equal(h.all('Operation').find(operation => operation.type === 'SAFEGUARDS_UPDATED').safeguardsSlippage.toString(), '1');
});

test('IDs separate proxies and retain amounts beyond the JavaScript safe integer range', () => {
  const h = harness();
  receive(h, '9007199254740993', weth, '100000000000000000000');
  receive(h, 1, weth, 2, { address: hex(999) });
  assert.equal(h.all('Treasury').length, 2);
  assert.equal(h.all('Contribution').length, 2);
  assert.equal(h.all('Operation').length, 2);
  assert.equal(h.contribution('9007199254740993').amount.toString(), '100000000000000000000');
});

test('missing creation history fails instead of fabricating a record', () => {
  const h = harness();
  assert.throws(() => h.send('TicketCancelled', { ticketId: integer(1) }), /Missing ticket/);
});

test('one transaction retains separate typed operations with their transaction hash and record links', () => {
  const h = harness();
  receive(h, 1, usdc, 500);
  createTicket(h, 1, 200);
  h.send('GrantPaid', { ticketId: integer(1), recipient: donor, amount: integer(200) });
  const operations = h.all('Operation');
  assert.deepEqual(operations.map(operation => operation.type), ['CONTRIBUTION_RECEIVED', 'TICKET_CREATED', 'GRANT_PAID']);
  assert.equal(new Set(operations.map(operation => operation.id.toHexString())).size, 3);
  assert.equal(new Set(operations.map(operation => operation.transactionHash.toHexString())).size, 1);
  assert.equal(operations[0].contribution, h.contribution(1).id);
  assert.equal(operations[1].ticket, h.ticket(1).id);
  assert.equal(operations[2].ticket, h.ticket(1).id);
});

test('allowlisting saves token metadata and disabling preserves it without token calls', () => {
  const metadata = { name: 'USD Coin', symbol: 'USDC', decimals: 6 };
  const h = harness(metadata);
  const asset = () => h.load('Asset', `${proxy.toHexString()}-${usdc.toHexString()}`);
  h.send('AssetAllowlistUpdated', { token: usdc, allowed: true });
  assert.equal(asset().name, 'USD Coin');
  assert.equal(asset().symbol, 'USDC');
  assert.equal(asset().decimals, 6);
  assert.equal(h.metadataCalls.length, 3);
  assert(h.metadataCalls.every(call => call.address.equals(usdc)));
  h.send('AssetAllowlistUpdated', { token: usdc, allowed: false });
  assert.equal(asset().allowed, false);
  assert.equal(asset().symbol, 'USDC');
  assert.equal(h.metadataCalls.length, 3);
  metadata.name = 'Updated token'; metadata.decimals = 0;
  h.send('AssetAllowlistUpdated', { token: usdc, allowed: true });
  assert.equal(asset().name, 'Updated token');
  assert.equal(asset().decimals, 0);
});

test('metadata failures do not block allowlisting or erase prior successful reads', () => {
  const metadata = { name: null, symbol: 'TOKEN', decimals: null };
  const h = harness(metadata);
  const asset = () => h.load('Asset', `${proxy.toHexString()}-${weth.toHexString()}`);
  h.send('AssetAllowlistUpdated', { token: weth, allowed: true });
  assert.equal(asset().allowed, true);
  assert.equal(asset().name, undefined);
  assert.equal(asset().symbol, 'TOKEN');
  assert.equal(asset().decimals, undefined);
  metadata.symbol = null;
  h.send('AssetAllowlistUpdated', { token: weth, allowed: true });
  assert.equal(asset().symbol, 'TOKEN');
  receive(h, 1, weth, 1000);
  assert.equal(asset().pendingBalance.toString(), '1000');
  assert.equal(asset().totalContributed.toString(), '1000');
  assert.equal(h.metadataCalls.length, 6);
});

test('screening history and direct and partial fees reconcile with net grant funds', () => {
  const h = harness();
  h.send('ScreeningAdminConfigured', { admin: hex(8) });
  h.send('ScreeningSignerUpdated', { previousSigner: hex(0), newSigner: hex(9), version: integer(1) });
  h.send('ManagementFeeRecipientUpdated', { previousRecipient: hex(0), newRecipient: hex(10) });
  const fee = (id, gross, amount) => h.send('ManagementFeeCollected', {
    contributionId: integer(id), recipient: hex(10), grossUSDC: integer(gross),
    feeUSDC: integer(amount), netUSDC: integer(gross - amount),
  });
  h.send('ScreeningAuthorizationUsed', { contributionId: integer(1), contributor: donor, nonce: integer(42), version: integer(1) });
  receive(h, 1, usdc, 1000);
  fee(1, 1000, 25);
  receive(h, 2, weth, 1000);
  fee(2, 396, 9);
  convert(h, 400, 396, 600);
  fee(2, 594, 15);
  convert(h, 600, 594, 0);
  assert.equal(h.treasury().availableUSDC.toString(), '1941');
  assert.equal(h.treasury().totalManagementFeeUSDC.toString(), '49');
  assert.equal(h.contribution(2).managementFeeUSDC.toString(), '24');
  assert.equal(h.contribution(2).cumulativeUSDC.toString(), '990');
});
