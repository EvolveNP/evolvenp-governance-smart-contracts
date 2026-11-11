# Asset conversion to USDC

The treasury uses `attemptRoutedConversion(plan)` for every conversion. Set the primary route to a supported Uniswap backend for standalone swaps. Set the fallback backend to `None` when the plan has one candidate.

For configuration, pricing safeguards, and fallback behavior, see [ROUTING.md](ROUTING.md).
