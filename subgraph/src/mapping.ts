import { ERC20Metadata } from '../generated/Treasury/ERC20Metadata';
import { BigInt } from '@graphprotocol/graph-ts';
import {
  AssetAllowlistUpdated as AssetAllowlistUpdatedLog,
  ContributionConverted as ContributionConvertedLog,
  ContributionReceived as ContributionReceivedLog,
  ConversionFailed as ConversionFailedLog,
  ConversionOperatorUpdated as ConversionOperatorUpdatedLog,
  ConversionPauseUpdated as ConversionPauseUpdatedLog,
  GrantPaid as GrantPaidLog,
  Initialized as InitializedLog,
  RouteAttemptFailed as RouteAttemptFailedLog,
  RouteSettled as RouteSettledLog,
  RoutingIntegrationUpdated as RoutingIntegrationUpdatedLog,
  RoutingPermissionUpdated as RoutingPermissionUpdatedLog,
  SafeguardsUpdated as SafeguardsUpdatedLog,
  TicketCancelled as TicketCancelledLog,
  TicketCreated as TicketCreatedLog,
  Upgraded as UpgradedLog
} from '../generated/Treasury/FoundationGrantTreasury';
import {
  Operator, RoutingPermission, Contribution, Ticket,
} from '../generated/schema';
import { getTreasury, getAsset, getContribution, getTicket, getAttempt, recordOperation, entityId } from './state';

export function handleAssetAllowlistUpdated(event: AssetAllowlistUpdatedLog): void {
  let treasury = getTreasury(event);
  let operation = recordOperation(event, treasury, "ASSET_ALLOWLIST_UPDATED");
  operation.token = event.params.token;
  operation.allowed = event.params.allowed;
  let asset = getAsset(event, event.params.token);
  asset.allowed = event.params.allowed;
  if (event.params.allowed) {
    let token = ERC20Metadata.bind(event.params.token);
    let name = token.try_name();
    let symbol = token.try_symbol();
    let decimals = token.try_decimals();
    // Metadata is optional in ERC-20. Keep unknown fields null and retain prior successful reads.
    if (!name.reverted) asset.name = name.value;
    if (!symbol.reverted) asset.symbol = symbol.value;
    if (!decimals.reverted) asset.decimals = decimals.value;
  }
  asset.save();
  operation.save();
  treasury.save();
}

export function handleContributionConverted(event: ContributionConvertedLog): void {
  let treasury = getTreasury(event);
  let operation = recordOperation(event, treasury, "CONTRIBUTION_CONVERTED");
  operation.contributionId = event.params.contributionId;
  operation.asset = event.params.asset;
  operation.inputSpent = event.params.inputSpent;
  operation.usdcReceived = event.params.usdcReceived;
  operation.remainingInput = event.params.remainingInput;
  let contribution = getContribution(event, event.params.contributionId);
  let asset = getAsset(event, event.params.asset);
  let attempt = getAttempt(event, contribution);
  operation.attempt = attempt.id;
  contribution.remainingInput = event.params.remainingInput;
  contribution.cumulativeUSDC = contribution.cumulativeUSDC.plus(event.params.usdcReceived);
  contribution.status = event.params.remainingInput.isZero() ? 'CONVERTED' : 'PENDING';
  contribution.nextAttemptAt = event.params.remainingInput.isZero() ? BigInt.zero() : event.block.timestamp;
  contribution.updatedAtBlock = event.block.number;
  contribution.save();
  asset.pendingBalance = asset.pendingBalance.minus(event.params.inputSpent);
  asset.save();
  treasury.availableUSDC = treasury.availableUSDC.plus(event.params.usdcReceived);
  treasury.totalConvertedUSDC = treasury.totalConvertedUSDC.plus(event.params.usdcReceived);
  attempt.inputSpent = event.params.inputSpent;
  attempt.usdcReceived = event.params.usdcReceived;
  attempt.save();
  operation.contribution = contribution.id;
  operation.save();
  treasury.save();
}

export function handleContributionReceived(event: ContributionReceivedLog): void {
  let treasury = getTreasury(event);
  let operation = recordOperation(event, treasury, "CONTRIBUTION_RECEIVED");
  operation.contributionId = event.params.contributionId;
  operation.contributor = event.params.contributor;
  operation.asset = event.params.asset;
  operation.amount = event.params.amount;
  let contribution = new Contribution(entityId(event, event.params.contributionId.toString()));
  let asset = getAsset(event, event.params.asset);
  let isUSDC = event.params.asset.equals(treasury.usdc);
  contribution.treasury = treasury.id;
  contribution.contributionId = event.params.contributionId;
  contribution.contributor = event.params.contributor;
  contribution.asset = asset.id;
  contribution.amount = event.params.amount;
  contribution.timestamp = event.block.timestamp;
  contribution.remainingInput = isUSDC ? BigInt.zero() : event.params.amount;
  contribution.cumulativeUSDC = isUSDC ? event.params.amount : BigInt.zero();
  contribution.nextAttemptAt = isUSDC ? BigInt.zero() : event.block.timestamp;
  contribution.status = isUSDC ? 'CONVERTED' : 'PENDING';
  contribution.failedAttempts = BigInt.zero();
  contribution.attemptCount = BigInt.zero();
  contribution.transactionHash = event.transaction.hash;
  contribution.updatedAtBlock = event.block.number;
  contribution.save();
  asset.totalContributed = asset.totalContributed.plus(event.params.amount);
  if (isUSDC) {
    treasury.availableUSDC = treasury.availableUSDC.plus(event.params.amount);
    treasury.totalDirectUSDC = treasury.totalDirectUSDC.plus(event.params.amount);
  } else {
    asset.pendingBalance = asset.pendingBalance.plus(event.params.amount);
  }
  asset.save();
  treasury.contributionCount = event.params.contributionId;
  operation.contribution = contribution.id;
  operation.save();
  treasury.save();
}

export function handleConversionFailed(event: ConversionFailedLog): void {
  let treasury = getTreasury(event);
  let operation = recordOperation(event, treasury, "CONVERSION_FAILED");
  operation.contributionId = event.params.contributionId;
  operation.nextAttemptAt = event.params.nextAttemptAt;
  let contribution = getContribution(event, event.params.contributionId);
  let attempt = getAttempt(event, contribution);
  operation.attempt = attempt.id;
  attempt.status = 'FAILED';
  attempt.nextAttemptAt = event.params.nextAttemptAt;
  attempt.save();
  contribution.failedAttempts = contribution.failedAttempts.plus(BigInt.fromI32(1));
  contribution.attemptCount = attempt.sequence;
  contribution.nextAttemptAt = event.params.nextAttemptAt;
  contribution.updatedAtBlock = event.block.number;
  contribution.save();
  operation.contribution = contribution.id;
  operation.save();
  treasury.save();
}

export function handleConversionOperatorUpdated(event: ConversionOperatorUpdatedLog): void {
  let treasury = getTreasury(event);
  let operation = recordOperation(event, treasury, "CONVERSION_OPERATOR_UPDATED");
  operation.operator = event.params.operator;
  operation.allowed = event.params.allowed;
  let operator = new Operator(entityId(event, event.params.operator.toHexString()));
  operator.treasury = treasury.id;
  operator.address = event.params.operator;
  operator.allowed = event.params.allowed;
  operator.updatedAtBlock = event.block.number;
  operator.save();
  operation.save();
  treasury.save();
}

export function handleConversionPauseUpdated(event: ConversionPauseUpdatedLog): void {
  let treasury = getTreasury(event);
  let operation = recordOperation(event, treasury, "CONVERSION_PAUSE_UPDATED");
  operation.paused = event.params.paused;
  treasury.conversionPaused = event.params.paused;
  operation.save();
  treasury.save();
}

export function handleGrantPaid(event: GrantPaidLog): void {
  let treasury = getTreasury(event);
  let operation = recordOperation(event, treasury, "GRANT_PAID");
  operation.ticketId = event.params.ticketId;
  operation.recipient = event.params.recipient;
  operation.amount = event.params.amount;
  let ticket = getTicket(event, event.params.ticketId);
  ticket.status = 'PAID';
  ticket.paidAt = event.block.timestamp;
  ticket.paymentTransaction = event.transaction.hash;
  ticket.save();
  treasury.availableUSDC = treasury.availableUSDC.minus(event.params.amount);
  treasury.totalPaidUSDC = treasury.totalPaidUSDC.plus(event.params.amount);
  treasury.pendingTicketUSDC = treasury.pendingTicketUSDC.minus(ticket.amount);
  operation.ticket = ticket.id;
  operation.save();
  treasury.save();
}

export function handleInitialized(event: InitializedLog): void {
  let treasury = getTreasury(event);
  let operation = recordOperation(event, treasury, "INITIALIZED");
  operation.version = event.params.version;
  treasury.initializedVersion = event.params.version;
  operation.save();
  treasury.save();
}

export function handleRouteAttemptFailed(event: RouteAttemptFailedLog): void {
  let treasury = getTreasury(event);
  let operation = recordOperation(event, treasury, "ROUTE_ATTEMPT_FAILED");
  operation.contributionId = event.params.contributionId;
  operation.backend = event.params.backend;
  let contribution = getContribution(event, event.params.contributionId);
  let attempt = getAttempt(event, contribution);
  operation.attempt = attempt.id;
  attempt.save();
  operation.contribution = contribution.id;
  operation.save();
  treasury.save();
}

export function handleRouteSettled(event: RouteSettledLog): void {
  let treasury = getTreasury(event);
  let operation = recordOperation(event, treasury, "ROUTE_SETTLED");
  operation.contributionId = event.params.contributionId;
  operation.backend = event.params.backend;
  operation.usedFallback = event.params.usedFallback;
  let contribution = getContribution(event, event.params.contributionId);
  let attempt = getAttempt(event, contribution);
  operation.attempt = attempt.id;
  attempt.status = 'SETTLED';
  attempt.settledBackend = event.params.backend;
  attempt.usedFallback = event.params.usedFallback;
  attempt.save();
  contribution.attemptCount = attempt.sequence;
  contribution.updatedAtBlock = event.block.number;
  contribution.save();
  operation.contribution = contribution.id;
  operation.save();
  treasury.save();
}

export function handleRoutingIntegrationUpdated(event: RoutingIntegrationUpdatedLog): void {
  let treasury = getTreasury(event);
  let operation = recordOperation(event, treasury, "ROUTING_INTEGRATION_UPDATED");
  operation.integrationOneInchRouter = event.params.integration.oneInchRouter;
  operation.integrationUniversalRouter = event.params.integration.universalRouter;
  operation.integrationV2Factory = event.params.integration.v2Factory;
  operation.integrationV4StateView = event.params.integration.v4StateView;
  operation.integrationV4Quoter = event.params.integration.v4Quoter;
  operation.integrationV3Quoter = event.params.integration.v3Quoter;
  operation.integrationV3Factory = event.params.integration.v3Factory;
  treasury.integration = operation.id;
  operation.save();
  treasury.save();
}

export function handleRoutingPermissionUpdated(event: RoutingPermissionUpdatedLog): void {
  let treasury = getTreasury(event);
  let operation = recordOperation(event, treasury, "ROUTING_PERMISSION_UPDATED");
  operation.kind = event.params.kind;
  operation.target = event.params.target;
  operation.allowed = event.params.allowed;
  let permission = new RoutingPermission(entityId(event, event.params.kind.toString() + '-' + event.params.target.toHexString()));
  permission.treasury = treasury.id;
  permission.kind = event.params.kind;
  permission.target = event.params.target;
  permission.allowed = event.params.allowed;
  permission.updatedAtBlock = event.block.number;
  permission.save();
  operation.save();
  treasury.save();
}

export function handleSafeguardsUpdated(event: SafeguardsUpdatedLog): void {
  let treasury = getTreasury(event);
  let operation = recordOperation(event, treasury, "SAFEGUARDS_UPDATED");
  operation.safeguardsSlippage = event.params.safeguards.slippage;
  operation.safeguardsMaxPriceImpact = event.params.safeguards.maxPriceImpact;
  operation.safeguardsMaxDeviation = event.params.safeguards.maxDeviation;
  operation.safeguardsTwapWindow = event.params.safeguards.twapWindow;
  operation.safeguardsMaxDeadlineDelay = event.params.safeguards.maxDeadlineDelay;
  operation.safeguardsRetryDelay = event.params.safeguards.retryDelay;
  operation.safeguardsExecutionGasLimit = event.params.safeguards.executionGasLimit;
  operation.safeguardsMinLiquidity = event.params.safeguards.minLiquidity;
  treasury.safeguards = operation.id;
  operation.save();
  treasury.save();
}

export function handleTicketCancelled(event: TicketCancelledLog): void {
  let treasury = getTreasury(event);
  let operation = recordOperation(event, treasury, "TICKET_CANCELLED");
  operation.ticketId = event.params.ticketId;
  let ticket = getTicket(event, event.params.ticketId);
  ticket.status = 'CANCELLED';
  ticket.cancelledAt = event.block.timestamp;
  ticket.cancellationTransaction = event.transaction.hash;
  ticket.save();
  treasury.pendingTicketUSDC = treasury.pendingTicketUSDC.minus(ticket.amount);
  operation.ticket = ticket.id;
  operation.save();
  treasury.save();
}

export function handleTicketCreated(event: TicketCreatedLog): void {
  let treasury = getTreasury(event);
  let operation = recordOperation(event, treasury, "TICKET_CREATED");
  operation.ticketId = event.params.ticketId;
  operation.recipient = event.params.recipient;
  operation.amount = event.params.amount;
  operation.applicationHash = event.params.applicationHash;
  let ticket = new Ticket(entityId(event, event.params.ticketId.toString()));
  ticket.treasury = treasury.id;
  ticket.ticketId = event.params.ticketId;
  ticket.recipient = event.params.recipient;
  ticket.amount = event.params.amount;
  ticket.applicationHash = event.params.applicationHash;
  ticket.status = 'PENDING';
  ticket.createdAt = event.block.timestamp;
  ticket.createdAtBlock = event.block.number;
  ticket.creationTransaction = event.transaction.hash;
  ticket.save();
  treasury.ticketCount = event.params.ticketId;
  treasury.pendingTicketUSDC = treasury.pendingTicketUSDC.plus(event.params.amount);
  operation.ticket = ticket.id;
  operation.save();
  treasury.save();
}

export function handleUpgraded(event: UpgradedLog): void {
  let treasury = getTreasury(event);
  let operation = recordOperation(event, treasury, "UPGRADED");
  operation.implementation = event.params.implementation;
  treasury.implementation = event.params.implementation;
  operation.save();
  treasury.save();
}
