// SPDX-License-Identifier: MIT
pragma solidity 0.8.26;

import {Fixtures} from "./utils/Fixtures.sol";
import {PoolKey} from "@uniswap/v4-core/src/types/PoolKey.sol";
import {BalanceDelta} from "@uniswap/v4-core/src/types/BalanceDelta.sol";

/// @notice Integration tests against a real PoolManager: proves the fee the pool actually
/// charges at each tier, two independent ways.
///
/// Method A (twin pools): seed trader volume directly in hook storage (pool state untouched),
/// then run one identical swap on the pristine hook pool and on a pristine no-hook control pool
/// whose static fee equals the expected tier fee. Identical AMM state + identical fee must give
/// bit-for-bit identical BalanceDeltas; zero tolerance needed. setUp reruns per test, so each
/// tier measures from fresh state.
///
/// Method B (Swap event): the PoolManager emits the applied fee on every swap, which also works
/// after real volume accumulation has moved the pool's price (where Method A cannot).
contract VolumeTierHookIntegrationTest is Fixtures {
    function assertChargedFee(uint24 expectedFee, uint256 seededVolume) internal {
        seedVolume(hookPoolId, trader, seededVolume);
        PoolKey memory ctrl = initControlPool(expectedFee);
        BalanceDelta dHook = swapAs(hookKey, trader, -SWAP_AMOUNT);
        BalanceDelta dCtrl = swapAs(ctrl, address(0), -SWAP_AMOUNT);
        // Full fill sanity: a partial fill would invalidate the comparison.
        assertEq(dHook.amount0(), -int128(int256(SWAP_AMOUNT)), "hook swap not fully filled");
        assertEq(dHook.amount0(), dCtrl.amount0(), "amount0 mismatch vs control");
        assertEq(dHook.amount1(), dCtrl.amount1(), "output differs from control pool: wrong fee charged");
        assertEq(hook.volumeOf(hookPoolId, trader), seededVolume + uint256(SWAP_AMOUNT), "volume not accrued");
    }

    function test_chargedFee_baseTier() public {
        assertChargedFee(BASE_FEE, 0);
    }

    // The discriminating boundary test: one wei below the first threshold must still price at
    // the base fee, i.e. matching a TIER0_FEE control here would mean broken boundary semantics.
    function test_chargedFee_oneWeiBelowFirstThreshold() public {
        assertChargedFee(BASE_FEE, T0 - 1);
    }

    function test_chargedFee_tier0_atExactThreshold() public {
        assertChargedFee(TIER0_FEE, T0);
    }

    function test_chargedFee_tier1_atExactThreshold() public {
        assertChargedFee(TIER1_FEE, T1);
    }

    function test_chargedFee_tier2_atExactThreshold() public {
        assertChargedFee(TIER2_FEE, T2);
    }

    // Negative control: proves the twin-pool harness can actually fail. If the hook pool at
    // tier2 matched a base-fee control, every green assertChargedFee above would be meaningless
    // (e.g. a forgotten OVERRIDE_FEE_FLAG makes every hook swap fee-free and detectably cheaper).
    function test_twinPoolHarness_discriminatesWrongFee() public {
        seedVolume(hookPoolId, trader, T2);
        PoolKey memory ctrl = initControlPool(BASE_FEE);
        BalanceDelta dHook = swapAs(hookKey, trader, -SWAP_AMOUNT);
        BalanceDelta dCtrl = swapAs(ctrl, address(0), -SWAP_AMOUNT);
        assertTrue(dHook.amount1() != dCtrl.amount1(), "harness cannot distinguish tier2 from base fee");
    }

    function test_swapEventFee_matchesTierAtEachSeed() public {
        assertEq(swapAndGetFee(hookKey, trader, -SWAP_AMOUNT), BASE_FEE);
        seedVolume(hookPoolId, trader, T0);
        assertEq(swapAndGetFee(hookKey, trader, -SWAP_AMOUNT), TIER0_FEE);
        seedVolume(hookPoolId, trader, T1);
        assertEq(swapAndGetFee(hookKey, trader, -SWAP_AMOUNT), TIER1_FEE);
        seedVolume(hookPoolId, trader, T2);
        assertEq(swapAndGetFee(hookKey, trader, -SWAP_AMOUNT), TIER2_FEE);
    }

    // Method B end-to-end: volume earned through real swaps (price actually drifts), fee read
    // from the PoolManager's own event. Ten 1e15 swaps land exactly on T0 = 10e15.
    function test_chargedFee_afterRealVolumeAccumulation() public {
        for (uint256 i = 0; i < 10; i++) {
            // Volume before swap i is i * 1e15 < T0, so every swap up to and including the
            // crossing swap itself is charged the base fee.
            assertEq(swapAndGetFee(hookKey, trader, -SWAP_AMOUNT), BASE_FEE, "premature discount");
        }
        assertEq(hook.volumeOf(hookPoolId, trader), T0);
        // The first swap after crossing gets the discount.
        assertEq(swapAndGetFee(hookKey, trader, -SWAP_AMOUNT), TIER0_FEE, "tier0 not applied after crossing");
    }
}
