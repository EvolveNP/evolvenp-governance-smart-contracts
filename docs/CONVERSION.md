# Conversion

The treasury converts pending assets into USDC using typed Uniswap V3 paths through `attemptRoutedConversion(plan)`. A plan uses backend ID 3 as primary and may include an alternative V3 path or `None` as fallback. Signed intake quotes use the same policy.

Configuration requires the Universal Router, V3 QuoterV2 and V3 factory. Other integration fields and historical protocol IDs are reserved for compatible future upgrades. See [ROUTING.md](ROUTING.md) for encoding, deployment, safeguards, retries and extension rules.
