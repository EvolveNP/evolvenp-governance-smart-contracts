import test from 'node:test';
import assert from 'node:assert/strict';
import { AbiCoder } from 'ethers';
import { BACKEND, SCALE, PATH_TYPE, encodePath, discoverPaths, packedV3, selectCandidates,
  buildPlan } from '../../script/routing/planner.mjs';

const asset='0x0000000000000000000000000000000000000011';
const usdc='0x0000000000000000000000000000000000000022';
const bridge='0x0000000000000000000000000000000000000033';
test('discovery considers fee tiers and approved intermediate paths within a strict work budget',()=>{
  const candidates=discoverPaths(asset,usdc,[bridge],[500,3000],32);
  assert(candidates.some(candidate=>candidate.path.tokens.length===3));
  assert(candidates.every(candidate=>candidate.backend===BACKEND.V3));
  assert(candidates.some(candidate=>candidate.path.fees.includes(500)));
  assert.equal(discoverPaths(asset,usdc,[bridge],[100,500,3000,10000],3).length,3);
  assert.throws(()=>discoverPaths(asset,usdc,[],[],32));
  assert.throws(()=>discoverPaths(asset,usdc,[],[500],129));
});

test('path ABI and V3 fee/token packing match contract encoding',()=>{
  const path={tokens:[asset,bridge,usdc],fees:[500,3000]};
  const decoded=AbiCoder.defaultAbiCoder().decode([PATH_TYPE],encodePath(path))[0];
  assert.deepEqual([...decoded.tokens],[asset,bridge,usdc]);
  assert.deepEqual([...decoded.fees],[500n,3000n]);
  assert.equal((packedV3(path).length-2)/2,66);
});


test('fallback is V3, distinct, and cannot weaken the common output floor',()=>{
  const selected=selectCandidates([
    {backend:BACKEND.V3,data:'primary',expectedOut:1000n,estimatedGas:1n},
    {backend:BACKEND.V3,data:'v3',expectedOut:995n,estimatedGas:1n},
    {backend:BACKEND.V2,data:'v2',expectedOut:980n,estimatedGas:1n},
  ],0n,0n,10n**16n);
  assert.equal(selected.fallback.backend,BACKEND.V3);
  const plan=buildPlan(1n,1000n,10000n,selected);
  assert.equal(plan.minimumUSDC,990n);
  assert.equal(plan.fallbackRoute.data,'v3');
});

test('empty, dust, and invalid slippage are rejected',()=>{
  assert.throws(()=>selectCandidates([],0n,0n,0n));
  assert.throws(()=>selectCandidates([],0n,0n,SCALE));
  assert.throws(()=>selectCandidates([{backend:BACKEND.V3,data:'v3',expectedOut:1n,estimatedGas:1n}],0n,0n,10n**16n));
});



test('no fallback is encoded as None and empty bytes',()=>{
  const selected=selectCandidates([{backend:BACKEND.V3,data:'0xab',expectedOut:1000n,estimatedGas:1n}],0n,0n,0n);
  assert.deepEqual(buildPlan(1n,1n,1n,selected).fallbackRoute,{backend:BACKEND.NONE,data:'0x'});
});

test('Inactive protocols cannot become primary or fallback even with better quotes', () => {
  const alternatives = [
    { backend: BACKEND.ONE_INCH, data: 'one', expectedOut: 4000n, estimatedGas: 1n },
    { backend: BACKEND.V2, data: 'v2', expectedOut: 2000n, estimatedGas: 1n },
    { backend: BACKEND.V4, data: 'v4', expectedOut: 3000n, estimatedGas: 1n },
  ];
  const v3 = { backend: BACKEND.V3, data: 'v3', expectedOut: 1000n, estimatedGas: 1n };
  const selected = selectCandidates([...alternatives, v3], 0n, 0n, 0n);
  assert.equal(selected.primary.backend, BACKEND.V3);
  assert.equal(selected.fallback, undefined);
  assert.throws(() => selectCandidates(alternatives, 0n, 0n, 0n), /No eligible route quotes/);
});

test('V3 below the common minimum is excluded from fallback', () => {
  const selected = selectCandidates([
    { backend: BACKEND.V3, data: 'primary', expectedOut: 1000n, estimatedGas: 1n },
    { backend: BACKEND.V3, data: 'v3', expectedOut: 980n, estimatedGas: 1n },
  ], 0n, 0n, 10n ** 16n);
  assert.equal(selected.primary.backend, BACKEND.V3);
  assert.equal(selected.minimum, 990n);
  assert.equal(selected.fallback, undefined);
});

test('V3 alternatives are ranked by output after gas', () => {
  const selected = selectCandidates([
    { backend: BACKEND.V3, data: 'costly', expectedOut: 1001_000000n, estimatedGas: 500000n },
    { backend: BACKEND.V3, data: 'cheap', expectedOut: 1000_000000n, estimatedGas: 100000n },
  ], 1_000000000n, 3000_000000n, 10n ** 16n);
  assert.equal(selected.primary.data, 'cheap');
  assert.equal(selected.fallback.data, 'costly');
});

test('plan construction rejects unsupported primary and fallback backends', () => {
  const v3 = { backend: BACKEND.V3, data: '0xab' };
  assert.throws(() => buildPlan(1n, 1n, 1n, { primary: { backend: BACKEND.ONE_INCH, data: '0xab' }, minimum: 1n }), /Only Uniswap V3/);
  assert.throws(() => buildPlan(1n, 1n, 1n, { primary: v3, fallback: { backend: BACKEND.V4, data: '0xab' }, minimum: 1n }), /Only Uniswap V3/);
});
