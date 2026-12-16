# Conversion

The treasury converts pending assets into USDC using typed Uniswap V3 paths. Signed intake quotes and operator retries share the same pool permissions, independent TWAP floor, and measured settlement checks. The optional fallback is another V3 path.

Review [routing configuration](ROUTING.md) before enabling conversions. Each swap hop and each reference pool must be independently approved by the Foundation Safe.
