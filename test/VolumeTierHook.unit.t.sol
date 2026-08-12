// SPDX-License-Identifier: MIT
pragma solidity 0.8.26;

import {Fixtures} from "./utils/Fixtures.sol";
import {VolumeTierHook} from "../src/VolumeTierHook.sol";
import {LPFeeLibrary} from "@uniswap/v4-core/src/libraries/LPFeeLibrary.sol";
import {IHooks} from "@uniswap/v4-core/src/interfaces/IHooks.sol";
import {PoolKey} from "@uniswap/v4-core/src/types/PoolKey.sol";

/// @notice Unit tests: config validation, tier math, and boundary semantics. No swaps here;
/// the real PoolManager is only touched by the initialization guard tests.
contract VolumeTierHookUnitTest is Fixtures {
    // Same currencies and hook but tickSpacing 120: a distinct, never-configured PoolId.
    PoolKey internal freshKey;

    function setUp() public override {
        super.setUp();
        freshKey = PoolKey(currency0, currency1, LPFeeLibrary.DYNAMIC_FEE_FLAG, 120, IHooks(address(hook)));
    }

    function test_setTierConfig_storesConfigAndEmits() public {
        vm.expectEmit(true, false, false, true, address(hook));
        emit VolumeTierHook.TierConfigSet(freshKey.toId(), defaultConfig());
        hook.setTierConfig(freshKey, defaultConfig());
        VolumeTierHook.TierConfig memory stored = hook.tierConfigOf(freshKey.toId());
        assertEq(stored.baseFee, BASE_FEE);
        assertEq(stored.tierFees[0], TIER0_FEE);
        assertEq(stored.tierFees[1], TIER1_FEE);
        assertEq(stored.tierFees[2], TIER2_FEE);
        assertEq(stored.thresholds[0], T0);
        assertEq(stored.thresholds[1], T1);
        assertEq(stored.thresholds[2], T2);
    }

    function test_setTierConfig_revertsOnWrongHook() public {
        PoolKey memory bad = freshKey;
        bad.hooks = IHooks(address(0));
        vm.expectRevert(VolumeTierHook.WrongHook.selector);
        hook.setTierConfig(bad, defaultConfig());
    }

    function test_setTierConfig_revertsOnStaticFeeKey() public {
        PoolKey memory bad = freshKey;
        bad.fee = 3000;
        vm.expectRevert(VolumeTierHook.NotDynamicFeeKey.selector);
        hook.setTierConfig(bad, defaultConfig());
    }

    // isDynamicFee is strict equality with the sentinel: extra bits on top of the flag must be
    // rejected, or the PoolManager would silently ignore the hook's fee override for that pool.
    function test_setTierConfig_revertsOnDynamicFlagWithExtraBits() public {
        PoolKey memory bad = freshKey;
        bad.fee = LPFeeLibrary.DYNAMIC_FEE_FLAG | 3000;
        vm.expectRevert(VolumeTierHook.NotDynamicFeeKey.selector);
        hook.setTierConfig(bad, defaultConfig());
    }

    function test_setTierConfig_revertsWhenAlreadyConfigured() public {
        // hookKey was configured in setUp.
        vm.expectRevert(VolumeTierHook.AlreadyConfigured.selector);
        hook.setTierConfig(hookKey, defaultConfig());
    }

    function test_setTierConfig_revertsOnZeroBaseFee() public {
        VolumeTierHook.TierConfig memory cfg = defaultConfig();
        cfg.baseFee = 0;
        vm.expectRevert(VolumeTierHook.InvalidConfig.selector);
        hook.setTierConfig(freshKey, cfg);
    }

    function test_setTierConfig_revertsOnBaseFeeAboveCap() public {
        VolumeTierHook.TierConfig memory cfg = defaultConfig();
        cfg.baseFee = hook.MAX_BASE_FEE() + 1;
        vm.expectRevert(VolumeTierHook.InvalidConfig.selector);
        hook.setTierConfig(freshKey, cfg);
    }

    function test_setTierConfig_acceptsBaseFeeAtCap() public {
        VolumeTierHook.TierConfig memory cfg = defaultConfig();
        cfg.baseFee = hook.MAX_BASE_FEE();
        hook.setTierConfig(freshKey, cfg);
        assertEq(hook.tierConfigOf(freshKey.toId()).baseFee, hook.MAX_BASE_FEE());
    }

    function test_setTierConfig_revertsOnTierFeeNotBelowBase() public {
        VolumeTierHook.TierConfig memory cfg = defaultConfig();
        cfg.tierFees[0] = cfg.baseFee;
        vm.expectRevert(VolumeTierHook.InvalidConfig.selector);
        hook.setTierConfig(freshKey, cfg);
    }

    function test_setTierConfig_revertsOnNonDecreasingTierFees() public {
        VolumeTierHook.TierConfig memory cfg = defaultConfig();
        cfg.tierFees[1] = cfg.tierFees[0];
        vm.expectRevert(VolumeTierHook.InvalidConfig.selector);
        hook.setTierConfig(freshKey, cfg);
    }

    function test_setTierConfig_revertsOnZeroFirstThreshold() public {
        VolumeTierHook.TierConfig memory cfg = defaultConfig();
        cfg.thresholds[0] = 0;
        vm.expectRevert(VolumeTierHook.InvalidConfig.selector);
        hook.setTierConfig(freshKey, cfg);
    }

    function test_setTierConfig_revertsOnNonIncreasingThresholds() public {
        VolumeTierHook.TierConfig memory cfg = defaultConfig();
        cfg.thresholds[2] = cfg.thresholds[1];
        vm.expectRevert(VolumeTierHook.InvalidConfig.selector);
        hook.setTierConfig(freshKey, cfg);
    }

    // The PoolManager wraps hook reverts in Hooks.HookCallFailed context, so these two assert
    // "initialization is impossible", not the inner selector (pinned above via direct calls).
    function test_initialize_revertsWithoutConfig() public {
        vm.expectRevert();
        manager.initialize(freshKey, SQRT_PRICE_1_1);
    }

    function test_initialize_revertsForStaticFeePoolUsingHook() public {
        // A static-fee key can never be configured, so _afterInitialize must reject it too.
        PoolKey memory staticKey = PoolKey(currency0, currency1, 3000, 60, IHooks(address(hook)));
        vm.expectRevert();
        manager.initialize(staticKey, SQRT_PRICE_1_1);
    }

    /// @dev Pins the tier function across every boundary: tiers unlock at exactly volume ==
    /// threshold (>= semantics), one wei below stays in the previous tier.
    function test_feeFor_tierProgression() public {
        uint256[8] memory volumes = [uint256(0), T0 - 1, T0, T1 - 1, T1, T2 - 1, T2, T2 * 100];
        uint24[8] memory expected =
            [BASE_FEE, BASE_FEE, TIER0_FEE, TIER0_FEE, TIER1_FEE, TIER1_FEE, TIER2_FEE, TIER2_FEE];
        for (uint256 i = 0; i < volumes.length; i++) {
            seedVolume(hookPoolId, trader, volumes[i]);
            assertEq(hook.feeFor(hookPoolId, trader), expected[i], "wrong tier fee at checkpoint");
        }
    }

    function test_feeFor_revertsWhenUnconfigured() public {
        vm.expectRevert(VolumeTierHook.NotConfigured.selector);
        hook.feeFor(freshKey.toId(), trader);
    }

    function test_volumeIsPerPoolAndPerTrader() public {
        seedVolume(hookPoolId, trader, T2);
        // Another trader in the same pool and the same trader in another pool both stay at base.
        assertEq(hook.feeFor(hookPoolId, address(0xCAFE)), BASE_FEE);
        assertEq(hook.volumeOf(freshKey.toId(), trader), 0);
    }
}
