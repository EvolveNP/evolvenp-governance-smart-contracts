import test from 'node:test';
import assert from 'node:assert/strict';
import { Wallet } from 'ethers';
import { planContribution, planIntake } from '../../script/routing/cli.mjs';
import { BACKEND } from '../../script/routing/planner.mjs';

const address=number=>'0x'+number.toString(16).padStart(40,'0');

function fixture() {
  const quotes=[],simulations=[];
  const contribution={id:1n,asset:address(1),remainingInput:1000n,status:0n,nextAttemptAt:0n};
  const context={
    config:{feeTiers:[500],maxCandidates:2,maxPortionChecks:3},operator:address(2),address:address(3),
    integration:{v3Quoter:address(7)},
    provider:{getBlock:async()=>({timestamp:10000}),getFeeData:async()=>({gasPrice:0n})},
    treasury:{
      contributions:async()=>contribution,conversionPaused:async()=>false,
      safeguards:async()=>({slippage:10n**16n,maxDeadlineDelay:120n,executionGasLimit:1500000n}),
      assetAllowed:async()=>true,
      usdc:async()=>address(8),weth:async()=>address(9),
      attemptRoutedConversion:{staticCall:async(plan,options)=>{simulations.push({plan,options});return true;}},
    },
    contractFactory:(target)=>{
      if(target===address(7))return {
        quoteExactInputSingle:{staticCall:async()=>[3000_000000n]},
        quoteExactInput:{staticCall:async(path,amount)=>{quotes.push(amount);return [amount*99n/100n,[],[],100000n];}},
      };
      throw new Error('Unexpected contract access');
    },
  };
  return {context,contribution,quotes,simulations};
}

test('worker plans native execution without an API key and simulates as the authorized operator',async()=>{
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
    assert.equal(target, context.integration.v3Quoter);
    const quoter = factory(target);
    quoter.quoteExactInput.staticCall = async () => { throw new Error('Missing V3 liquidity'); };
    return quoter;
  };
  assert.equal(await planContribution(1n, context), null);
  assert.equal(simulations.length, 0);
});

test('intake signs and simulates a V3 plan for the donor', async () => {
  const { context, contribution } = fixture();
  const signer = Wallet.createRandom();
  const donor = address(11);
  context.provider.getNetwork = async () => ({ chainId: 1n });
  context.treasury.foundationAddress = async () => address(12);
  context.treasury.conversionOperators = async candidate => candidate === signer.address;
  context.treasury.contribute = { staticCall: async (asset, amount, quote, options) => {
    assert.equal(asset, contribution.asset);
    assert.equal(amount, 1000n);
    assert.equal(options.from, donor);
    assert.equal(quote.plan.contributionId, 0n);
    assert.equal(quote.signer, signer.address);
    assert.equal(quote.signature.length, 132);
    return [2n, true];
  } };
  const { quote } = await planIntake({ contributor: donor, asset: contribution.asset, amount: 1000n }, context, signer);
  assert.equal(quote.plan.primary.backend, BACKEND.V3);
  assert.equal(quote.plan.fallbackRoute.backend, BACKEND.NONE);
});

test('legacy aggregation settings never trigger an API request', async () => {
  const { context } = fixture();
  context.apiKey = 'unused';
  context.config.oneInchProtocols = ['UNISWAP_V3'];
  context.fetcher = async () => { assert.fail('An aggregation API must never be called'); };
  const { plan } = await planContribution(1n, context);
  assert.equal(plan.primary.backend, BACKEND.V3);
});
