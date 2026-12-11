import test from 'node:test';
import assert from 'node:assert/strict';
import { AbiCoder, Interface } from 'ethers';
import { BACKEND, SCALE, PATH_TYPE, encodePath, discoverPaths, packedV3, selectCandidates,
  buildPlan, oneInchRequest, validateAggregationResponse } from '../../script/routing/planner.mjs';

const asset='0x0000000000000000000000000000000000000011';
const usdc='0x0000000000000000000000000000000000000022';
const bridge='0x0000000000000000000000000000000000000033';
const treasury='0x0000000000000000000000000000000000000044';
const router='0x0000000000000000000000000000000000000055';
const executor='0x0000000000000000000000000000000000000066';
const aggregation=new Interface(['function swap(address,(address srcToken,address dstToken,address srcReceiver,address dstReceiver,uint256 amount,uint256 minReturnAmount,uint256 flags),bytes) payable returns(uint256,uint256)']);
const context={router,asset,usdc,treasury,amount:1000n,minimum:980n};
const description={srcToken:asset,dstToken:usdc,srcReceiver:executor,dstReceiver:treasury,amount:1000n,minReturnAmount:980n,flags:0n};
const response=(changes={})=>({tx:{to:router,value:'0',data:aggregation.encodeFunctionData('swap',[executor,{...description,...changes},'0x1234'])}});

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

test('1inch stays primary even when V3 has better output after gas',()=>{
  const selected=selectCandidates([
    {backend:BACKEND.ONE_INCH,data:'one',expectedOut:1001_000000n,estimatedGas:500000n},
    {backend:BACKEND.V3,data:'v3',expectedOut:1000_000000n,estimatedGas:100000n},
  ],1_000000000n,3000_000000n,10n**16n);
  assert.equal(selected.primary.backend,BACKEND.ONE_INCH);
  assert.equal(selected.fallback.backend,BACKEND.V3);
  assert.equal(selected.minimum,990_990000n);
});

test('fallback is V3, distinct, and cannot weaken the common output floor',()=>{
  const selected=selectCandidates([
    {backend:BACKEND.ONE_INCH,data:'one',expectedOut:1000n,estimatedGas:1n},
    {backend:BACKEND.V3,data:'v3',expectedOut:995n,estimatedGas:1n},
    {backend:99,data:'unsupported',expectedOut:980n,estimatedGas:1n},
  ],0n,0n,10n**16n);
  assert.equal(selected.fallback.backend,BACKEND.V3);
  const plan=buildPlan(1n,1000n,10000n,selected,{backend:BACKEND.ONE_INCH,data:'0xab'});
  assert.equal(plan.minimumUSDC,990n);
  assert.equal(plan.fallbackRoute.data,'v3');
});

test('empty, dust, and invalid slippage are rejected',()=>{
  assert.throws(()=>selectCandidates([],0n,0n,0n));
  assert.throws(()=>selectCandidates([],0n,0n,SCALE));
  assert.throws(()=>selectCandidates([{backend:BACKEND.V3,data:'v3',expectedOut:1n,estimatedGas:1n}],0n,0n,10n**16n));
});

test('aggregation envelope and full-fill description are bound before submission',()=>{
  assert.equal(validateAggregationResponse(response(),context).backend,BACKEND.ONE_INCH);
  for(const change of [{srcToken:bridge},{dstToken:bridge},{srcReceiver:bridge},{dstReceiver:bridge},
    {amount:999n},{minReturnAmount:979n},{flags:1n}]){
    assert.throws(()=>validateAggregationResponse(response(change),context));
  }
  const invalidTo=response();invalidTo.tx.to=bridge;
  assert.throws(()=>validateAggregationResponse(invalidTo,context));
  const invalidValue=response();invalidValue.tx.value='1';
  assert.throws(()=>validateAggregationResponse(invalidValue,context));
  assert.throws(()=>validateAggregationResponse({tx:{to:router,value:'0',data:'0x12345678'}},context));
});

test('API requests are authenticated only at the fixed endpoint and never follow redirects',async()=>{
  const result=await oneInchRequest('quote',{src:asset,dst:usdc,amount:1000n},'test-key',async(url,options)=>{
    assert.equal(new URL(url).origin,'https://api.1inch.com');
    assert.equal(new URL(url).searchParams.get('amount'),'1000');
    assert.equal(options.headers.Authorization,'Bearer test-key');
    assert.equal(options.redirect,'error');
    return {ok:true,json:async()=>({dstAmount:'1000'})};
  });
  assert.equal(result.dstAmount,'1000');
  await assert.rejects(oneInchRequest('swap',{},'test-key',async()=>({ok:false,status:429})),/HTTP 429/);
});

test('no fallback is encoded as None and empty bytes',()=>{
  const selected=selectCandidates([{backend:BACKEND.V3,data:'0xab',expectedOut:1000n,estimatedGas:1n}],0n,0n,0n);
  assert.deepEqual(buildPlan(1n,1n,1n,selected).fallbackRoute,{backend:BACKEND.NONE,data:'0x'});
});

test('Unsupported IDs cannot become primary or fallback even with better quotes', () => {
  const alternatives = [
    { backend: 99, data: 'unsupported', expectedOut: 2000n, estimatedGas: 1n },
    { backend: 100, data: 'unsupported-other', expectedOut: 3000n, estimatedGas: 1n },
  ];
  const v3 = { backend: BACKEND.V3, data: 'v3', expectedOut: 1000n, estimatedGas: 1n };
  const selected = selectCandidates([...alternatives, v3], 0n, 0n, 0n);
  assert.equal(selected.primary.backend, BACKEND.V3);
  assert.equal(selected.fallback, undefined);
  assert.throws(() => selectCandidates(alternatives, 0n, 0n, 0n), /No eligible route quotes/);
});

test('V3 below the common minimum is excluded from fallback', () => {
  const selected = selectCandidates([
    { backend: BACKEND.ONE_INCH, data: 'one', expectedOut: 1000n, estimatedGas: 1n },
    { backend: BACKEND.V3, data: 'v3', expectedOut: 980n, estimatedGas: 1n },
  ], 0n, 0n, 10n ** 16n);
  assert.equal(selected.primary.backend, BACKEND.ONE_INCH);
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

test('plan construction requires supported backends and a validated aggregation route', () => {
  const v3 = { backend: BACKEND.V3, data: '0xab' };
  const oneInch = { backend: BACKEND.ONE_INCH, data: '0xab' };
  assert.throws(() => buildPlan(1n, 1n, 1n, { primary: { backend: 99, data: '0xab' }, minimum: 1n }), /Unsupported/);
  assert.throws(() => buildPlan(1n, 1n, 1n, { primary: v3, fallback: oneInch, minimum: 1n }), /Unsupported/);
  assert.throws(() => buildPlan(1n, 1n, 1n, { primary: oneInch, minimum: 1n }), /Validated aggregation route required/);
});
