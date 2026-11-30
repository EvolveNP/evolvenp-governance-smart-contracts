# Conversion

The treasury converts pending assets into USDC using 1inch Classic Swap or typed Uniswap V3 paths through `attemptRoutedConversion(plan)`. The planner prefers backend ID 1 (1inch) as primary and selects ID 3 (V3) directly when aggregation is unavailable. Fallback is a V3 path or `None`. Signed intake quotes use the same policy.

Configuration requires the 1inch router, Universal Router, V3 QuoterV2 and V3 factory. Other integration fields and historical protocol IDs are reserved for compatible future upgrades. See [ROUTING.md](ROUTING.md) for encoding, deployment, safeguards, retries and extension rules.
