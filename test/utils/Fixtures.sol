// SPDX-License-Identifier: MIT
pragma solidity 0.8.26;

import {Vm} from "forge-std/Vm.sol";
import {StdStorage, stdStorage} from "forge-std/Test.sol";
import {Deployers} from "@uniswap/v4-core/test/utils/Deployers.sol";
import {Hooks} from "@uniswap/v4-core/src/libraries/Hooks.sol";
import {IHooks} from "@uniswap/v4-core/src/interfaces/IHooks.sol";
import {LPFeeLibrary} from "@uniswap/v4-core/src/libraries/LPFeeLibrary.sol";
import {PoolKey} from "@uniswap/v4-core/src/types/PoolKey.sol";
import {PoolId} from "@uniswap/v4-core/src/types/PoolId.sol";
import {SwapParams, ModifyLiquidityParams} from "@uniswap/v4-core/src/types/PoolOperation.sol";
import {BalanceDelta} from "@uniswap/v4-core/src/types/BalanceDelta.sol";
import {PoolSwapTest} from "@uniswap/v4-core/src/test/PoolSwapTest.sol";
import {VolumeTierHook} from "../../src/VolumeTierHook.sol";

/// @notice Shared fixture: fresh PoolManager + routers, the hook deployed at a flag-encoded
/// address, one configured dynamic-fee hook pool, and helpers for control pools, volume seeding,
/// and reading the fee the PoolManager actually applied.
abstract contract Fixtures is Deployers {
    using stdStorage for StdStorage;

    // Canonical tier schedule used across the suite (fees in hundredths of a bip).
    uint24 constant BASE_FEE = 3000; // 0.30%
    uint24 constant TIER0_FEE = 2500; // 0.25%
    uint24 constant TIER1_FEE = 1500; // 0.15%
    uint24 constant TIER2_FEE = 500; // 0.05%
    uint256 constant T0 = 10e15;
    uint256 constant T1 = 50e15;
    uint256 constant T2 = 200e15;

    // 1e21 liquidity over ticks +-120 holds ~6e18 of each token in range, so a whole suite of
    // 1e15-sized swaps can run in one direction without ever exiting the position (a partial
    // fill would corrupt both the delta comparisons and the volume accounting).
    ModifyLiquidityParams internal DEEP_LIQUIDITY =
        ModifyLiquidityParams({tickLower: -120, tickUpper: 120, liquidityDelta: 1e21, salt: 0});
    int256 constant SWAP_AMOUNT = 1e15;

    // keccak256 of the canonical Swap event signature (PoolId is a bytes32 user-defined type).
    bytes32 constant SWAP_EVENT_SIG = keccak256("Swap(bytes32,address,int128,int128,uint160,uint128,int24,uint24)");

    VolumeTierHook internal hook;
    PoolKey internal hookKey;
    PoolId internal hookPoolId;
    address internal trader = address(0xBEEF);

    function setUp() public virtual {
        deployFreshManagerAndRouters();
        deployMintAndApprove2Currencies();
        // BaseHook's constructor validates that the deploy address encodes exactly the declared
        // permissions, so tests must place the code at a mined/flagged address via deployCodeTo.
        address flags = address(uint160(Hooks.BEFORE_SWAP_FLAG | Hooks.AFTER_INITIALIZE_FLAG) ^ (0x4444 << 144));
        deployCodeTo("VolumeTierHook.sol:VolumeTierHook", abi.encode(manager), flags);
        hook = VolumeTierHook(flags);
        // One PoolKey threaded through config, initialization, and every router call: any field
        // drift would silently change the PoolId and strand the config.
        hookKey = PoolKey(currency0, currency1, LPFeeLibrary.DYNAMIC_FEE_FLAG, 60, IHooks(address(hook)));
        hookPoolId = hookKey.toId();
        hook.setTierConfig(hookKey, defaultConfig());
        manager.initialize(hookKey, SQRT_PRICE_1_1);
        modifyLiquidityRouter.modifyLiquidity(hookKey, DEEP_LIQUIDITY, ZERO_BYTES);
    }

    function defaultConfig() internal pure returns (VolumeTierHook.TierConfig memory) {
        return VolumeTierHook.TierConfig({
            baseFee: BASE_FEE,
            tierFees: [TIER0_FEE, TIER1_FEE, TIER2_FEE],
            thresholds: [T0, T1, T2]
        });
    }

    /// @notice A pristine static-fee pool with no hook but otherwise identical parameters, for
    /// bit-exact output comparison against the hook pool.
    function initControlPool(uint24 staticFee) internal returns (PoolKey memory ctrl) {
        ctrl = PoolKey(currency0, currency1, staticFee, 60, IHooks(address(0)));
        manager.initialize(ctrl, SQRT_PRICE_1_1);
        modifyLiquidityRouter.modifyLiquidity(ctrl, DEEP_LIQUIDITY, ZERO_BYTES);
    }

    /// @notice Write cumulative volume directly into hook storage. Unlike swapping volume in,
    /// this leaves the pool's price and liquidity untouched, which is what makes fresh-state
    /// fee comparisons against control pools possible at all.
    function seedVolume(PoolId id, address who, uint256 amount) internal {
        stdstore.target(address(hook)).sig("volumeOf(bytes32,address)").with_key(PoolId.unwrap(id)).with_key(who)
            .checked_write(amount);
        // A wrong getter signature or key encoding writes to the wrong slot; fail here, loudly,
        // instead of three asserts later with a confusing wrong-fee message.
        assertEq(hook.volumeOf(id, who), amount, "seedVolume: slot miss");
    }

    /// @notice exactInput zeroForOne swap crediting volume to `who` via hookData
    /// (pass address(0) for empty hookData, i.e. the router-fallback path).
    function swapAs(PoolKey memory key, address who, int256 amountSpecified) internal returns (BalanceDelta) {
        SwapParams memory params =
            SwapParams({zeroForOne: true, amountSpecified: amountSpecified, sqrtPriceLimitX96: MIN_PRICE_LIMIT});
        bytes memory hookData = who == address(0) ? ZERO_BYTES : abi.encode(who);
        return swapRouter.swap(
            key, params, PoolSwapTest.TestSettings({takeClaims: false, settleUsingBurn: false}), hookData
        );
    }

    /// @notice Swap and return the fee the PoolManager reports in its Swap event, i.e. the fee
    /// that was actually applied to the swap (works regardless of prior pool-state drift).
    function swapAndGetFee(PoolKey memory key, address who, int256 amountSpecified) internal returns (uint24 fee) {
        vm.recordLogs();
        swapAs(key, who, amountSpecified);
        Vm.Log[] memory logs = vm.getRecordedLogs();
        for (uint256 i = 0; i < logs.length; i++) {
            if (logs[i].emitter == address(manager) && logs[i].topics[0] == SWAP_EVENT_SIG) {
                (,,,,, fee) = abi.decode(logs[i].data, (int128, int128, uint160, uint128, int24, uint24));
                return fee;
            }
        }
        revert("swapAndGetFee: no Swap event");
    }
}
