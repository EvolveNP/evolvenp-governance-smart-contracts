# Conversion

The treasury converts pending assets into USDC using 1inch Classic Swap or typed Uniswap V3 paths through `attemptRoutedConversion(plan)`. The planner prefers backend ID 1 (1inch) as primary and selects ID 2 (V3) directly when aggregation is unavailable. Fallback is a V3 path or `None`. Signed intake quotes use the same policy.

Configuration requires the 1inch router, Universal Router, V3 QuoterV2 and V3 factory. The integration contains only these four active endpoints and requires a fresh deployment. See [ROUTING.md](ROUTING.md) for encoding, deployment, safeguards, retries and extension rules.
