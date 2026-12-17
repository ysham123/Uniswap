<div align="center">

# VolumeTierHook

**A Uniswap v4 hook giving traders cumulative volume-based dynamic fee discounts.**

![Solidity](https://img.shields.io/badge/Solidity-Uniswap_v4-0F172A?style=flat-square&logo=solidity&logoColor=38BDF8)
![Foundry](https://img.shields.io/badge/Framework-Foundry-0F172A?style=flat-square)
![Hook](https://img.shields.io/badge/Hook-beforeSwap_Dynamic_Fee-0F172A?style=flat-square)

[How it works](#how-it-works) · [Limitations](#limitations) · [Build & test](#build-and-test) · [Gas](#gas) · [Design decisions](#design-decisions) · [Layout](#layout)

</div>

---

Each pool using `VolumeTierHook` tracks cumulative swap volume per trader address. Once a trader's volume crosses one of three configured thresholds, every subsequent swap receives a lower fee via Uniswap v4's dynamic-fee override in `beforeSwap`. Thresholds and tier fees are configured once per pool before initialization.

```mermaid
flowchart LR
    C["setTierConfig(poolKey, config)"] --> I["Pool Initialize<br/>afterInitialize guard"]
    I --> S["Trader Swap<br/>hookData = trader"]
    S --> B["beforeSwap()<br/>lookup prior cumulative volume"]
    B --> F["Return Tier Fee<br/>OVERRIDE_FEE_FLAG"]
    B --> V["Credit |amountSpecified|<br/>for future swaps"]
```

Built and verified against pinned upstream commits: [v4-core `a7cf038`](https://github.com/Uniswap/v4-core/tree/a7cf038cd568801a79a9b4cf92cd5b52c95c8585) and [v4-periphery `eeb3eff`](https://github.com/Uniswap/v4-periphery/tree/eeb3eff28dd5f5f17aa94180fa3610ff59b0e1c8), the commit pair the official v4-template ecosystem builds against. (v4-core's only release tag, `v4.0.0`, predates the current hook API and does not compile against today's `BaseHook`; v4-periphery has no release tags.)

## How it works

- A pool creator calls `setTierConfig(poolKey, config)` with a base fee, three strictly decreasing tier fees, and three strictly increasing volume thresholds, then initializes the pool. The pool key must use `DYNAMIC_FEE_FLAG` and point at this hook; initialization reverts for unconfigured pools (`afterInitialize` guard).
- On every swap, `beforeSwap` reads the trader's cumulative volume, picks the fee for the highest threshold already reached (a tier unlocks at exactly `volume >= threshold`), returns it with `OVERRIDE_FEE_FLAG`, and then credits `|amountSpecified|` to the trader's counter.
- The fee is always computed from volume accrued strictly before the current swap, so no swap can discount itself, and splitting a large swap into many small ones changes nothing except gas paid.
- Trader identity comes from `hookData` (`abi.encode(traderAddress)`); with empty `hookData` the volume is credited to the hook's `sender`, which is the swap router.

## Limitations

This is a learning project. It is not audited and not production-ready.

- **Sybil- and spoof-gameable identity.** Volume is keyed per address, claimed via caller-supplied `hookData`. Anyone can encode a high-volume address and ride its tier, and one trader can consolidate volume from many wallets into one address. `test_hookDataSpoofing_attackerRidesVictimTier` pins this behavior deliberately.
- **No oracle pricing.** Volume is the raw magnitude of `amountSpecified`, so it mixes token0 and token1 units, and input units with output units (exactIn vs exactOut). Thresholds are therefore only meaningful for pools where that approximation is acceptable.
- **Volume is credited pre-execution.** The requested amount is counted, not the filled amount; a swap that partially fills at its price limit overcounts.
- **Single-pool accounting.** Volume never aggregates across pools; a trader's tier in one pool says nothing about another.
- **Permissionless one-shot config.** Anyone who knows a planned pool key can front-run `setTierConfig` with a hostile schedule. The damage is bounded by the 10% `MAX_BASE_FEE` cap, but a production deployment should gate configuration or bundle config + initialize atomically.

## Build and test

Requires [Foundry](https://getfoundry.sh) (tested with forge 1.7.1) and git.

```bash
git clone <this-repo>
cd <this-repo>
git submodule update --init --recursive
forge build
forge test
forge snapshot --check   # verify gas against the committed .gas-snapshot
```

Dependencies are git submodules pinned to exact commits; no version resolution happens at build time.

## Gas

From the committed `.gas-snapshot` (steady-state swaps, warm storage, solc 0.8.26, optimizer runs 200):

| Test | Gas |
|---|---|
| `testGas_swap_hookPool` | 136,164 |
| `testGas_swap_vanillaPool` | 110,461 |

The hook adds ~25.7k gas per swap: one cold config read, one volume-slot read and write, the fee computation, and the hook-call dispatch overhead.

## Design decisions

**Why volume lives in hook storage.** The PoolManager has no per-trader state and hooks cannot add any to it; the hook contract is the only place this accounting can live while remaining readable synchronously during `beforeSwap`. It also keeps the system self-contained: no external keeper, oracle, or off-chain indexer is needed to price a swap.

**Why beforeSwap rather than afterSwap.** The fee must be decided before the swap is priced; v4 only honors a fee override returned from `beforeSwap`, so the fee decision has no other home. Volume crediting could have gone in `afterSwap` (where the actual filled amounts are visible), but that would buy accuracy only for partial fills at the cost of a second permission flag, a second hook call on every swap, and more gas; this project prices the fee off prior volume anyway, so the credit can happen in the same callback.

**What would break under production load.** The identity model breaks first: the moment a discount is worth more than the gas to claim it, hookData spoofing and Sybil consolidation make tiers meaningless, so production would need verified identity (e.g. router-enforced sender attestation) rather than claimed identity. Unit-mixing volume would need normalization through an oracle or a single accounting currency to survive volatile pairs. Per-swap storage writes add cost to every trade forever, while the counter only ever grows, so long-lived pools would want epoch-based decay or checkpointing. And the one-shot permissionless config would need access control before anyone deployed real liquidity behind it.

## Layout

```
src/VolumeTierHook.sol                  the hook (93 lines excluding comments)
test/utils/Fixtures.sol                 shared fixture: manager, hook at flagged address, twin-pool helpers
test/VolumeTierHook.unit.t.sol          config validation, tier math, boundary semantics
test/VolumeTierHook.integration.t.sol   fee actually charged, proven via twin pools + Swap event
test/VolumeTierHook.adversarial.t.sol   tiny-swap manipulation, exact boundaries, identity spoofing
test/VolumeTierHook.gas.t.sol           hook vs vanilla swap for forge snapshot
```
