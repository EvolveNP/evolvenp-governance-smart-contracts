import test from 'node:test';
import assert from 'node:assert/strict';
import { planContribution, planIntake, prepareContribution } from '../../script/routing/cli.mjs';
import { BACKEND } from '../../script/routing/planner.mjs';

const address=number=>'0x'+number.toString(16).padStart(40,'0');

function fixture() {
  const quotes=[],simulations=[];
  const contribution={id:1n,asset:address(1),remainingInput:1000n,status:0n,nextAttemptAt:0n};
  const context={
    config:{feeTiers:[500],maxCandidates:2,maxPortionChecks:3},operator:address(2),address:address(3),
    integration:{v3Quoter:address(7),v3Factory:address(6)},
    provider:{getBlock:async()=>({timestamp:10000}),getFeeData:async()=>({gasPrice:0n})},
    treasury:{
      routingPermission:async(kind,pool)=>kind===1 && pool===address(11)?1n:0n,
      contributions:async()=>contribution,conversionPaused:async()=>false,
      safeguards:async()=>({slippage:10n**16n,maxDeadlineDelay:120n,executionGasLimit:1500000n}),
      assetAllowed:async()=>true,
      usdc:async()=>address(8),weth:async()=>address(9),
      attemptRoutedConversion:{staticCall:async(plan,options)=>{simulations.push({plan,options});return true;}},
    },
    contractFactory:(target)=>{
      if(target===address(6))return {getPool:async()=>address(11)};
      if(target===address(7))return {
        quoteExactInputSingle:{staticCall:async()=>[3000_000000n]},
        quoteExactInput:{staticCall:async(path,amount)=>{quotes.push(amount);return [amount*99n/100n,[],[],100000n];}},
      };
      throw new Error('Unexpected contract access');
    },
  };
  return {context,contribution,quotes,simulations};
}

test('worker plans native execution and simulates as the authorized operator',async()=>{
  const {context,simulations}=fixture();
  const result=await planContribution(1n,context);
  assert.equal(result.plan.primary.backend,BACKEND.V3);
  assert.equal(result.plan.minimumUSDC,980n);
  assert.equal(simulations[0].options.from,context.operator);
  assert.equal(result.plan.deadline,10060n);
});

test('worker reduces unsafe portions with fresh quotes and bounded work',async()=>{
  const {context,quotes}=fixture();
  context.treasury.attemptRoutedConversion.staticCall=async plan=>plan.amountIn<=500n;
  const result=await planContribution(1n,context);
  assert.equal(result.plan.amountIn,500n);
  assert.deepEqual(quotes,[1000n,500n]);
  context.config.maxPortionChecks=1;
  assert.equal(await planContribution(1n,context),null);
});

const authorization = { nonce: 1n, deadline: 123n, signature: '0x1234' };

test('intake simulates the direct ERC-20 plan from the contributor', async () => {
  const { context, contribution } = fixture();
  const contributor = address(16);
  let simulated;
  context.treasury.contribute = { staticCall: async (asset, amount, plan, auth, options) => {
    assert.equal(asset, contribution.asset);
    assert.equal(amount, 1000n);
    assert.equal(options.from, contributor);
    assert.equal(plan.contributionId, 0n);
    simulated = plan;
    return [2n, true];
  } };
  const result = await planIntake({ authorization, contributor, asset: contribution.asset, amount: 1000n }, context);
  assert.deepEqual(Object.keys(result).sort(), ['gasLimit', 'plan']);
  assert.equal(result.plan, simulated);
  assert.equal(result.plan.primary.backend, BACKEND.V3);
  assert.equal(result.plan.fallbackRoute.backend, BACKEND.NONE);
});

test('native intake simulates the ETH value and skips plans that do not settle', async () => {
  const { context } = fixture();
  const input = { authorization, contributor: address(16), amount: 1000n, nativeETH: true };
  let settles = true;
  context.treasury.contributeETH = { staticCall: async (plan, auth, options) => {
    assert.equal(auth, authorization);
    assert.equal(options.from, input.contributor);
    assert.equal(options.value, input.amount);
    assert.equal(plan.contributionId, 0n);
    return [2n, settles];
  } };
  assert.equal((await planIntake(input, context)).plan.amountIn, input.amount);
  settles = false;
  assert.equal(await planIntake(input, context), null);
});

test('worker skips completed, paused, disabled, and cooldown contributions',async()=>{
  const {context,contribution}=fixture();
  contribution.status=1n;assert.equal(await planContribution(1n,context),null);contribution.status=0n;
  contribution.nextAttemptAt=20000n;assert.equal(await planContribution(1n,context),null);contribution.nextAttemptAt=0n;
  context.treasury.conversionPaused=async()=>true;assert.equal(await planContribution(1n,context),null);
  context.treasury.conversionPaused=async()=>false;context.treasury.assetAllowed=async()=>false;
  assert.equal(await planContribution(1n,context),null);
});

test('worker returns no plan when V3 is unavailable', async () => {
  const { context, simulations } = fixture();
  const factory = context.contractFactory;
  context.contractFactory = target => {
    if(target===context.integration.v3Factory)return factory(target);
    const quoter = factory(target);
    quoter.quoteExactInput.staticCall = async () => { throw new Error('Missing V3 liquidity'); };
    return quoter;
  };
  assert.equal(await planContribution(1n, context), null);
  assert.equal(simulations.length, 0);
});

test('unapproved pools are excluded before path quotes and simulation',async()=>{
  const {context,quotes,simulations}=fixture();
  context.treasury.routingPermission=async()=>0n;
  assert.equal(await planContribution(1n,context),null);
  assert.deepEqual(quotes,[]);
  assert.deepEqual(simulations,[]);
});

test('preparation passes the simulated route and gas budget to the wallet', async () => {
  const { context, contribution } = fixture();
  let simulated;
  context.treasury.contribute = {
    staticCall: async (...args) => { simulated = args; return [2n, true]; },
    populateTransaction: async (...args) => {
      assert.deepEqual(args, simulated);
      assert.equal(args[3], authorization); return args[4];
    },
  };
  const result = await prepareContribution({
    authorization, contributor: address(16), asset: contribution.asset, amount: 1000n,
  }, context);
  assert.equal(result.mode, 'swap');
  assert.equal(result.plan.primary.backend, BACKEND.V3);
  assert.ok(result.transaction.gasLimit > 0n);
});

test('quote service failure still prepares an empty ETH plan with the full value', async () => {
  const { context } = fixture();
  context.provider.getFeeData = async () => { throw new Error('unavailable'); };
  let simulated;
  context.treasury.contributeETH = {
    staticCall: async (...args) => { simulated = args; return [2n, false]; },
    populateTransaction: async (...args) => {
      assert.deepEqual(args, simulated);
      assert.equal(args[1], authorization); return args[2];
    },
  };
  const result = await prepareContribution({
    authorization, contributor: address(16), nativeETH: true, amount: 1000n,
  }, context);
  assert.equal(result.mode, 'deposit');
  assert.equal(result.reason, 'planning-unavailable');
  assert.deepEqual(result.transaction, { from: address(16), value: 1000n });
  assert.equal(result.plan.amountIn, 0n);
  assert.equal(result.plan.primary.backend, BACKEND.NONE);
  assert.equal(result.plan.fallbackRoute.backend, BACKEND.NONE);
});

test('no approved route falls back to deposit and preserves approval errors', async () => {
  const { context, contribution } = fixture();
  context.treasury.routingPermission = async () => 0n;
  const input = { authorization, contributor: address(16), asset: contribution.asset, amount: 1000n };
  context.treasury.contribute = {
    staticCall: async () => { throw new Error('insufficient allowance'); },
    populateTransaction: async (asset, amount, plan, auth, options) => ({asset, amount, plan, options}),
  };
  await assert.rejects(prepareContribution(input, context), /insufficient allowance/);
  context.treasury.contribute.staticCall = async () => [2n, false];
  const result = await prepareContribution(input, context);
  assert.equal(result.mode, 'deposit');
  assert.equal(result.reason, 'no-route');
  assert.equal(result.transaction.asset, input.asset);
  assert.equal(result.transaction.amount, input.amount);
  assert.equal(result.transaction.plan.primary.backend, BACKEND.NONE);
});
