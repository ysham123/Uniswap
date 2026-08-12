// SPDX-License-Identifier: MIT
pragma solidity 0.8.26;

import {BaseHook} from "@uniswap/v4-periphery/src/utils/BaseHook.sol";
import {Hooks} from "@uniswap/v4-core/src/libraries/Hooks.sol";
import {LPFeeLibrary} from "@uniswap/v4-core/src/libraries/LPFeeLibrary.sol";
import {IPoolManager} from "@uniswap/v4-core/src/interfaces/IPoolManager.sol";
import {IHooks} from "@uniswap/v4-core/src/interfaces/IHooks.sol";
import {PoolKey} from "@uniswap/v4-core/src/types/PoolKey.sol";
import {PoolId} from "@uniswap/v4-core/src/types/PoolId.sol";
import {SwapParams} from "@uniswap/v4-core/src/types/PoolOperation.sol";
import {BeforeSwapDelta, BeforeSwapDeltaLibrary} from "@uniswap/v4-core/src/types/BeforeSwapDelta.sol";

/// @title VolumeTierHook
/// @notice Per-pool, per-trader volume-tiered swap fee discounts for Uniswap v4 dynamic-fee pools.
/// Traders accumulate volume with every swap; crossing a configured threshold reduces the fee
/// charged on all subsequent swaps. Three tiers, configured once per pool before initialization.
/// @dev Learning project. Not audited. See README for limitations (Sybil/hookData spoofing,
/// unit-mixing volume accounting, pre-execution volume credit).
contract VolumeTierHook is BaseHook {
    using LPFeeLibrary for uint24;

    struct TierConfig {
        uint24 baseFee; // fee before any threshold is crossed, in hundredths of a bip
        uint24[3] tierFees; // strictly decreasing, each below baseFee
        uint256[3] thresholds; // strictly increasing cumulative-volume cutoffs, thresholds[0] > 0
    }

    // Policy cap (10%), far below the protocol's MAX_LP_FEE (100%): setTierConfig is permissionless
    // and one-shot, so without a cap a griefer could permanently register a 100%-fee config
    // for a predictable PoolKey before the legitimate creator does.
    uint24 public constant MAX_BASE_FEE = 100_000;

    // baseFee != 0 doubles as the "configured" flag: validation forces baseFee > tierFees[0] >= 2,
    // so no valid config can have baseFee == 0 and no separate boolean mapping is needed.
    mapping(PoolId => TierConfig) private _configs;

    /// @notice Cumulative volume per pool per trader, in raw |amountSpecified| units.
    mapping(PoolId => mapping(address => uint256)) public volumeOf;

    event TierConfigSet(PoolId indexed poolId, TierConfig config);

    error AlreadyConfigured();
    error NotConfigured();
    error NotDynamicFeeKey();
    error WrongHook();
    error InvalidConfig();

    constructor(IPoolManager _manager) BaseHook(_manager) {}

    function getHookPermissions() public pure override returns (Hooks.Permissions memory) {
        return Hooks.Permissions({
            beforeInitialize: false,
            afterInitialize: true, // reject pools that were never configured
            beforeAddLiquidity: false,
            afterAddLiquidity: false,
            beforeRemoveLiquidity: false,
            afterRemoveLiquidity: false,
            beforeSwap: true, // fee override + volume accounting
            afterSwap: false,
            beforeDonate: false,
            afterDonate: false,
            beforeSwapReturnDelta: false, // we always return ZERO_DELTA; no delta permission needed
            afterSwapReturnDelta: false,
            afterAddLiquidityReturnDelta: false,
            afterRemoveLiquidityReturnDelta: false
        });
    }

    /// @notice Register the tier schedule for a pool. Must be called with the exact PoolKey the
    /// pool will be initialized with, and before initialization (v4's initialize carries no
    /// hookData, so configuration cannot happen inside the initialize flow).
    /// @dev Permissionless and one-shot per PoolId. A production deployment would gate this or
    /// bundle it atomically with initialization; see README.
    function setTierConfig(PoolKey calldata key, TierConfig calldata cfg) external {
        // Reject keys that could never route to this hook, so no config is stranded under a
        // PoolId that will never pass _afterInitialize.
        if (key.hooks != IHooks(address(this))) revert WrongHook();
        // isDynamicFee is strict equality with the sentinel: DYNAMIC_FEE_FLAG | anything is NOT
        // a dynamic pool and the PoolManager would ignore our fee override for it.
        if (!key.fee.isDynamicFee()) revert NotDynamicFeeKey();
        PoolId id = key.toId();
        if (_configs[id].baseFee != 0) revert AlreadyConfigured();
        if (cfg.baseFee == 0 || cfg.baseFee > MAX_BASE_FEE) revert InvalidConfig();
        if (cfg.tierFees[0] >= cfg.baseFee || cfg.tierFees[1] >= cfg.tierFees[0] || cfg.tierFees[2] >= cfg.tierFees[1])
        {
            revert InvalidConfig();
        }
        if (cfg.thresholds[0] == 0 || cfg.thresholds[1] <= cfg.thresholds[0] || cfg.thresholds[2] <= cfg.thresholds[1])
        {
            revert InvalidConfig();
        }
        _configs[id] = cfg;
        emit TierConfigSet(id, cfg);
    }

    function _afterInitialize(address, PoolKey calldata key, uint160, int24) internal view override returns (bytes4) {
        // PoolId is the hash of the full key, and setTierConfig only accepts dynamic-fee keys
        // pointing at this hook, so "configured" already implies both of those properties here.
        if (_configs[key.toId()].baseFee == 0) revert NotConfigured();
        return BaseHook.afterInitialize.selector;
    }

    function _beforeSwap(address sender, PoolKey calldata key, SwapParams calldata params, bytes calldata hookData)
        internal
        override
        returns (bytes4, BeforeSwapDelta, uint24)
    {
        PoolId id = key.toId();
        // `sender` is the swap router, not the trader; routers forward the trader address in
        // hookData. Anyone can encode any address here, which is why this is Sybil/spoof-gameable
        // (README). Empty hookData falls back to the router, giving a shared per-router bucket.
        address trader = hookData.length == 32 ? abi.decode(hookData, (address)) : sender;
        // Fee is computed from volume accrued BEFORE this swap: crossing a threshold unlocks the
        // discount for subsequent swaps, so the fee can never depend on the size of the swap
        // currently being priced.
        uint24 fee = _feeForVolume(_configs[id], volumeOf[id][trader]);
        // amountSpecified < 0 means exactInput. We credit the requested magnitude, not the filled
        // amount: a swap that partially fills at its price limit overcounts (README limitation).
        uint256 amount = uint256(params.amountSpecified < 0 ? -params.amountSpecified : params.amountSpecified);
        volumeOf[id][trader] += amount;
        // OVERRIDE_FEE_FLAG tells the PoolManager to use our fee for this swap instead of the
        // pool's stored LP fee (which stays at the dynamic-pool default of 0 and is never used).
        return (BaseHook.beforeSwap.selector, BeforeSwapDeltaLibrary.ZERO_DELTA, fee | LPFeeLibrary.OVERRIDE_FEE_FLAG);
    }

    /// @notice The fee `trader` would currently be charged in pool `id`.
    function feeFor(PoolId id, address trader) external view returns (uint24) {
        TierConfig memory cfg = _configs[id];
        if (cfg.baseFee == 0) revert NotConfigured();
        return _feeForVolume(cfg, volumeOf[id][trader]);
    }

    function tierConfigOf(PoolId id) external view returns (TierConfig memory) {
        return _configs[id];
    }

    // Single source of truth for tier math, shared by _beforeSwap and feeFor so tests of the view
    // exercise exactly the swap path. Highest tier first; >= means landing exactly on a threshold
    // unlocks that tier.
    function _feeForVolume(TierConfig memory cfg, uint256 volume) internal pure returns (uint24) {
        if (volume >= cfg.thresholds[2]) return cfg.tierFees[2];
        if (volume >= cfg.thresholds[1]) return cfg.tierFees[1];
        if (volume >= cfg.thresholds[0]) return cfg.tierFees[0];
        return cfg.baseFee;
    }
}
