// SPDX-License-Identifier: MIT
pragma solidity 0.8.26;

import {Fixtures} from "./utils/Fixtures.sol";
import {BalanceDelta} from "@uniswap/v4-core/src/types/BalanceDelta.sol";

/// @notice Adversarial tests: volume-accounting manipulation attempts, exact threshold
/// boundaries under real swaps, and the hookData identity weaknesses this design accepts
/// (each pinned here so the limitation is explicit, not accidental).
contract VolumeTierHookAdversarialTest is Fixtures {
    // Splitting a given volume into many tiny swaps must not unlock any tier earlier than one
    // big swap would: accounting is purely additive and the fee is always priced on volume
    // accrued strictly before the current swap.
    function test_manyTinySwaps_noEarlyDiscount() public {
        for (uint256 i = 0; i < 9; i++) {
            assertEq(swapAndGetFee(hookKey, trader, -SWAP_AMOUNT), BASE_FEE, "tiny swap unlocked discount early");
            assertEq(hook.volumeOf(hookPoolId, trader), (i + 1) * uint256(SWAP_AMOUNT), "volume not additive");
            assertEq(hook.feeFor(hookPoolId, trader), BASE_FEE, "tier crossed below threshold");
        }
        // Tenth swap lands total volume exactly on T0, but is itself still priced pre-crossing.
        assertEq(swapAndGetFee(hookKey, trader, -SWAP_AMOUNT), BASE_FEE, "crossing swap discounted itself");
        assertEq(hook.feeFor(hookPoolId, trader), TIER0_FEE, "tier0 not unlocked at exact threshold");
    }

    // A single threshold-sized swap can't discount itself either, and ends in the same
    // accounting state as ten tiny swaps: splitting buys nothing (except more gas paid).
    function test_oneBigSwap_cannotDiscountItself() public {
        assertEq(swapAndGetFee(hookKey, trader, -int256(T0)), BASE_FEE, "big swap discounted itself");
        assertEq(hook.volumeOf(hookPoolId, trader), T0, "big-swap volume differs from split-swap volume");
        assertEq(hook.feeFor(hookPoolId, trader), TIER0_FEE);
    }

    // Boundary under real swaps: two swaps summing to exactly T0 unlock tier0; summing to
    // T0 - 1 does not. One wei of volume is the difference between the two outcomes.
    function test_exactThresholdBoundary_viaRealSwaps() public {
        swapAs(hookKey, trader, -int256(T0 / 2));
        swapAs(hookKey, trader, -int256(T0 - T0 / 2));
        assertEq(hook.feeFor(hookPoolId, trader), TIER0_FEE, "exact-sum crossing missed");

        address traderB = address(0xB0B);
        swapAs(hookKey, traderB, -int256(T0 / 2));
        swapAs(hookKey, traderB, -int256(T0 - T0 / 2 - 1));
        assertEq(hook.feeFor(hookPoolId, traderB), BASE_FEE, "tier unlocked one wei early");
    }

    // KNOWN LIMITATION, pinned: hookData is caller-supplied, so anyone can name a high-volume
    // address and ride its tier. The discount is keyed to a claimed identity, not a proven one.
    function test_hookDataSpoofing_attackerRidesVictimTier() public {
        seedVolume(hookPoolId, trader, T2);
        // The attacker executes the swap but encodes the victim's address in hookData.
        assertEq(swapAndGetFee(hookKey, trader, -SWAP_AMOUNT), TIER2_FEE, "spoofed identity did not get tier2");
        // Side effect: the victim's counter absorbs the attacker's volume.
        assertEq(hook.volumeOf(hookPoolId, trader), T2 + uint256(SWAP_AMOUNT));
    }

    // KNOWN LIMITATION, pinned: with empty hookData all swaps fall back to the hook's `sender`
    // param, which is the router. Every bare swap through the same router shares one bucket.
    function test_emptyHookData_sharesRouterBucket() public {
        swapAs(hookKey, address(0), -SWAP_AMOUNT);
        swapAs(hookKey, address(0), -SWAP_AMOUNT);
        assertEq(hook.volumeOf(hookPoolId, address(swapRouter)), 2 * uint256(SWAP_AMOUNT), "router bucket not shared");
    }

    // KNOWN LIMITATION, pinned: volume counts |amountSpecified| whatever it denominates. An
    // exactOutput swap credits output-token units, so the counter mixes units across swap modes.
    function test_exactOutput_creditsOutputUnits() public {
        BalanceDelta delta = swapAs(hookKey, trader, int256(SWAP_AMOUNT));
        assertEq(delta.amount1(), int128(int256(SWAP_AMOUNT)), "exactOutput not honored");
        assertEq(hook.volumeOf(hookPoolId, trader), uint256(SWAP_AMOUNT), "output units not credited");
    }
}
