// SPDX-License-Identifier: MIT
pragma solidity 0.8.26;

import {Fixtures} from "./utils/Fixtures.sol";
import {PoolKey} from "@uniswap/v4-core/src/types/PoolKey.sol";

/// @notice Gas comparison for `forge snapshot`: the same swap through the hook pool and through
/// a vanilla static-fee pool. Both pools get one throwaway swap in setUp so the snapshot
/// measures steady-state costs (warm storage slots), not one-time first-write costs.
contract VolumeTierHookGasTest is Fixtures {
    PoolKey internal vanillaKey;

    function setUp() public override {
        super.setUp();
        vanillaKey = initControlPool(BASE_FEE);
        swapAs(hookKey, trader, -SWAP_AMOUNT);
        swapAs(vanillaKey, address(0), -SWAP_AMOUNT);
    }

    function testGas_swap_hookPool() public {
        swapAs(hookKey, trader, -SWAP_AMOUNT);
    }

    function testGas_swap_vanillaPool() public {
        swapAs(vanillaKey, address(0), -SWAP_AMOUNT);
    }
}
