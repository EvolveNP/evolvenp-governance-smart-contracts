import { Address, BigInt, ethereum, log } from '@graphprotocol/graph-ts';
import { FoundationGrantTreasury } from '../generated/Treasury/FoundationGrantTreasury';
import { Treasury, Asset, Contribution, ConversionAttempt, Ticket, Operation } from '../generated/schema';

export function entityId(event: ethereum.Event, suffix: string): string {
  return event.address.toHexString() + '-' + suffix;
}

export function getTreasury(event: ethereum.Event): Treasury {
  let id = event.address.toHexString();
  let treasury = Treasury.load(id);
  if (treasury == null) {
    treasury = new Treasury(id);
    let contract = FoundationGrantTreasury.bind(event.address);
    // Fixed identity getters only. Accounting is replayed from events in log order.
    treasury.address = event.address;
    treasury.foundation = contract.foundationAddress();
    treasury.usdc = contract.usdc();
    treasury.weth = contract.weth();
    treasury.conversionPaused = true;
    treasury.totalManagementFeeUSDC = BigInt.zero();
    treasury.availableUSDC = BigInt.zero();
    treasury.totalDirectUSDC = BigInt.zero();
    treasury.totalConvertedUSDC = BigInt.zero();
    treasury.totalPaidUSDC = BigInt.zero();
    treasury.pendingTicketUSDC = BigInt.zero();
    treasury.contributionCount = BigInt.zero();
    treasury.ticketCount = BigInt.zero();
  }
  treasury.lastBlock = event.block.number;
  treasury.lastTimestamp = event.block.timestamp;
  return treasury;
}

export function getAsset(event: ethereum.Event, token: Address): Asset {
  let id = entityId(event, token.toHexString());
  let asset = Asset.load(id);
  if (asset == null) {
    asset = new Asset(id);
    asset.treasury = event.address.toHexString();
    asset.address = token;
    asset.allowed = false;
    asset.totalContributed = BigInt.zero();
    asset.pendingBalance = BigInt.zero();
  }
  asset.updatedAtBlock = event.block.number;
  return asset;
}

export function getContribution(event: ethereum.Event, id: BigInt): Contribution {
  let contribution = Contribution.load(entityId(event, id.toString()));
  if (contribution == null) {
    log.critical('Missing contribution {}. Index from the proxy deployment block.', [id.toString()]);
  }
  return contribution as Contribution;
}

export function getTicket(event: ethereum.Event, id: BigInt): Ticket {
  let ticket = Ticket.load(entityId(event, id.toString()));
  if (ticket == null) {
    log.critical('Missing ticket {}. Index from the proxy deployment block.', [id.toString()]);
  }
  return ticket as Ticket;
}

export function getAttempt(event: ethereum.Event, contribution: Contribution): ConversionAttempt {
  let sequence = contribution.attemptCount.plus(BigInt.fromI32(1));
  let id = contribution.id + '-' + sequence.toString();
  let attempt = ConversionAttempt.load(id);
  if (attempt == null) {
    attempt = new ConversionAttempt(id);
    attempt.treasury = contribution.treasury;
    attempt.contribution = contribution.id;
    attempt.sequence = sequence;
    attempt.transactionHash = event.transaction.hash;
    attempt.timestamp = event.block.timestamp;
    attempt.blockNumber = event.block.number;
    attempt.status = 'EXECUTING';
    attempt.inputSpent = BigInt.zero();
    attempt.usdcReceived = BigInt.zero();
  }
  return attempt;
}

export function recordOperation(event: ethereum.Event, treasury: Treasury, type: string): Operation {
  let id = event.address.concat(event.transaction.hash).concatI32(event.logIndex.toI32());
  let operation = new Operation(id);
  operation.treasury = treasury.id;
  operation.type = type;
  operation.sequence = event.block.number.leftShift(32).plus(event.logIndex);
  operation.transactionHash = event.transaction.hash;
  operation.logIndex = event.logIndex;
  operation.blockNumber = event.block.number;
  operation.timestamp = event.block.timestamp;
  operation.sender = event.transaction.from;
  return operation;
}
