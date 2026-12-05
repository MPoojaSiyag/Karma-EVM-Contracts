// SPDX-License-Identifier: AEL
pragma solidity ^0.8.23;

import { Test } from "forge-std/Test.sol";
import { PriceAverager } from "../src/lib/PriceAverager.sol";

// Thin wrapper to expose PriceAverager library methods for testing.
contract PriceAveragerWrapper {
    using PriceAverager for PriceAverager.State;

    PriceAverager.State public state;

    uint256 public constant DEFAULT_TAU = 124651;

    function update(uint256 price, uint256 weight, uint256 tau) external returns (uint64) {
        return state.update(price, weight, tau);
    }

    function removeContribution(
        uint256 prevPrice,
        uint256 prevWeight,
        uint64 prevTimestamp,
        uint64 prevEpoch,
        uint256 tau
    ) external {
        state.removeContribution(prevPrice, prevWeight, prevTimestamp, prevEpoch, tau);
    }

    function getPrice() external view returns (uint256) {
        return state.getPrice();
    }

    function hasPrice() external view returns (bool) {
        return state.hasPrice();
    }

    function getState()
        external
        view
        returns (uint256 weightedPrice, uint256 totalWeight, uint64 lastUpdateTime)
    {
        return (state.weightedPrice, state.totalWeight, state.lastUpdateTime);
    }
}

// Unit and fuzz tests for PriceAverager.
contract PriceAveragerTest is Test {
    PriceAveragerWrapper wrapper;
    uint256 constant WAD = 1e18;
    uint256 constant TAU = 124651; // ~1-day half-life

    function setUp() public {
        wrapper = new PriceAveragerWrapper();
    }

    // -- Initial state --

    function test_initial_no_price() public view {
        assertFalse(wrapper.hasPrice(), "Should have no price initially");
    }

    function test_initial_getPrice_returns_zero() public view {
        assertEq(wrapper.getPrice(), 0, "Initial price should be 0");
    }

    // -- Single submission --

    function test_single_submission() public {
        uint256 price = 67000e18;
        uint256 weight = 0.5e18;

        wrapper.update(price, weight, TAU);

        assertTrue(wrapper.hasPrice(), "Should have price after submission");
        assertEq(wrapper.getPrice(), price, "Single submission -> exact price");
    }

    function test_zero_weight_ignored() public {
        wrapper.update(67000e18, 0, TAU);
        assertFalse(wrapper.hasPrice(), "Zero weight should not count as submission");
    }

    // -- Multiple submissions --

    function test_two_equal_weight_same_time() public {
        uint256 w = 0.5e18;

        wrapper.update(100e18, w, TAU);
        wrapper.update(200e18, w, TAU);

        uint256 result = wrapper.getPrice();
        assertApproxEqAbs(result, 150e18, 1e15, "Equal weight average should be 150");
    }

    function test_two_different_weight_same_time() public {
        wrapper.update(100e18, 0.5e18, TAU);
        wrapper.update(200e18, 0.1e18, TAU);

        // weighted avg = (100*0.5 + 200*0.1) / (0.5 + 0.1) = 70/0.6 ~= 116.67
        uint256 result = wrapper.getPrice();
        assertApproxEqAbs(result, 116666666666666666666, 1e15, "Weighted avg ~= 116.67");
    }

    // -- Resubmission / Remove contribution --

    function test_remove_contribution_on_resubmit() public {
        uint64 t0 = uint64(block.timestamp);
        uint64 epoch = wrapper.update(100e18, 0.5e18, TAU);

        // Fast forward 1 hour
        vm.warp(block.timestamp + 3600);

        // Remove old contribution and replace with new price
        wrapper.removeContribution(100e18, 0.5e18, t0, epoch, TAU);
        wrapper.update(200e18, 0.5e18, TAU);

        // Since it's the sole contributor, price should be exactly 200
        uint256 result = wrapper.getPrice();
        assertApproxEqRel(result, 200e18, 1e15, "Resubmitted price should replace old price");
    }

    // -- Time decay --

    function test_decay_fresh_submission_dominates() public {
        wrapper.update(100e18, 0.5e18, TAU);
        vm.warp(block.timestamp + 86400);
        wrapper.update(200e18, 0.5e18, TAU);

        uint256 result = wrapper.getPrice();
        assertGt(result, 150e18, "Fresh submission should pull price toward 200");
        assertLt(result, 200e18, "Old submission should still have some influence");
    }

    function test_decay_very_old_almost_zero() public {
        wrapper.update(100e18, 0.5e18, TAU);
        vm.warp(block.timestamp + 864000);
        wrapper.update(500e18, 0.5e18, TAU);

        uint256 result = wrapper.getPrice();
        assertApproxEqAbs(result, 500e18, 5e18, "Very old submission nearly irrelevant");
    }

    function test_decay_no_time_elapsed() public {
        wrapper.update(100e18, 0.5e18, TAU);
        wrapper.update(200e18, 0.5e18, TAU);

        uint256 result = wrapper.getPrice();
        assertApproxEqAbs(result, 150e18, 1e15, "No time elapsed -> no decay -> simple avg");
    }

    // -- Edge cases --

    function test_large_delta_t() public {
        wrapper.update(100e18, 0.5e18, TAU);
        vm.warp(block.timestamp + 365 days);
        wrapper.update(42e18, 0.1e18, TAU);

        uint256 result = wrapper.getPrice();
        assertApproxEqAbs(result, 42e18, 1e16, "After 1 year, old data fully decayed");
    }

    function test_many_submissions_different_times() public {
        for (uint256 i = 0; i < 5; i++) {
            vm.warp(block.timestamp + 3600);
            wrapper.update((100 + i * 10) * 1e18, 0.3e18, TAU);
        }

        uint256 result = wrapper.getPrice();
        assertGt(result, 100e18, "Should be above earliest price");
        assertLt(result, 150e18, "Should be below latest + margin");
    }

    // -- Fuzz tests --

    function testFuzz_single_submission_returns_exact(uint256 price, uint256 weight) public {
        price = bound(price, 1e15, 1e30);
        weight = bound(weight, 1e12, 0.5e18);

        wrapper.update(price, weight, TAU);

        uint256 result = wrapper.getPrice();
        assertApproxEqRel(result, price, 1e14, "Single submission must return ~exact price");
    }

    function testFuzz_price_always_positive(
        uint256 p1,
        uint256 w1,
        uint256 p2,
        uint256 w2,
        uint256 timeDelta
    ) public {
        p1 = bound(p1, 1e15, 1e30);
        w1 = bound(w1, 1e12, 0.5e18);
        p2 = bound(p2, 1e15, 1e30);
        w2 = bound(w2, 1e12, 0.5e18);
        timeDelta = bound(timeDelta, 0, 30 days);

        wrapper.update(p1, w1, TAU);
        vm.warp(block.timestamp + timeDelta);
        wrapper.update(p2, w2, TAU);

        uint256 result = wrapper.getPrice();
        assertGt(result, 0, "Price must always be positive");
    }

    function testFuzz_no_overflow(uint256 price, uint256 weight) public {
        price = bound(price, 1, 1e30);
        weight = bound(weight, 1, 0.5e18);

        wrapper.update(price, weight, TAU);
        wrapper.getPrice();
    }

    // -- Regression tests for Issue #22 --

    function test_smallContributionPreservesFullPrecision() public {
        wrapper.update(1e15, 500, TAU);

        (uint256 weightedPrice, uint256 totalWeight,) = wrapper.getState();
        assertEq(totalWeight, 500 * WAD);
        assertEq(weightedPrice, 5e17);
        assertTrue(wrapper.hasPrice());
        assertEq(wrapper.getPrice(), 1e15);
    }

    function test_smallContributionDoesNotDiluteAverage() public {
        wrapper.update(100e18, 1000, TAU);
        wrapper.update(1e15, 500, TAU);

        uint256 expected = (100e18 * 1000 + 1e15 * 500) / 1500;
        assertEq(wrapper.getPrice(), expected);
    }

    function test_removeContributionPreservesSmallRemainingPrice() public {
        uint64 t0 = uint64(block.timestamp);
        wrapper.update(1e15, 500, TAU);
        uint64 epoch = wrapper.update(100e18, 100e18, TAU);

        vm.warp(t0 + 3600);
        wrapper.removeContribution(100e18, 100e18, t0, epoch, TAU);

        (uint256 weightedPrice, uint256 totalWeight,) = wrapper.getState();
        assertGt(totalWeight, 0);
        assertGt(weightedPrice, 0);
        assertTrue(wrapper.hasPrice());
        // Total weight scales by WAD (exact); weightedPrice loses at most 1 wei truncating 0.5e18 * factor / WAD.
        assertApproxEqAbs(wrapper.getPrice(), 1e15, 1);
    }

    function test_fullRemovalResetsLastUpdateTime() public {
        uint64 t0 = uint64(block.timestamp);
        uint64 epoch = wrapper.update(100e18, 1e18, TAU);

        vm.warp(t0 + 100);
        wrapper.removeContribution(100e18, 1e18, t0, epoch, TAU);

        (uint256 weightedPrice, uint256 totalWeight, uint64 lastUpdateTime) = wrapper.getState();
        assertEq(weightedPrice, 0);
        assertEq(totalWeight, 0);
        assertEq(lastUpdateTime, 0);
        assertFalse(wrapper.hasPrice());
        assertEq(wrapper.getPrice(), 0);
    }

    function test_removeContributionAfterFullDecayResetsState() public {
        uint64 t0 = uint64(block.timestamp);
        uint64 epoch = wrapper.update(100e18, 1e18, TAU);

        vm.warp(t0 + 365 days);
        wrapper.removeContribution(100e18, 1e18, t0, epoch, TAU);

        (uint256 weightedPrice, uint256 totalWeight, uint64 lastUpdateTime) = wrapper.getState();
        assertEq(weightedPrice, 0);
        assertEq(totalWeight, 0);
        assertEq(lastUpdateTime, 0);

        wrapper.update(250e18, 2e18, TAU);
        assertEq(wrapper.getPrice(), 250e18);
    }

    function test_zeroTauReverts() public {
        vm.expectRevert(PriceAverager.ZeroTau.selector);
        wrapper.update(100e18, 1e18, 0);

        vm.expectRevert(PriceAverager.ZeroTau.selector);
        wrapper.removeContribution(100e18, 1e18, uint64(block.timestamp), 0, 0);
    }

    function test_zeroPriceIgnored() public {
        wrapper.update(0, 1e18, TAU);
        assertFalse(wrapper.hasPrice());
        assertEq(wrapper.getPrice(), 0);
    }

    function test_sameBlockUpdatesAndRemovalExact() public {
        uint64 t0 = uint64(block.timestamp);
        uint64 epoch = wrapper.update(100e18, 2e18, TAU);
        wrapper.update(200e18, 3e18, TAU);
        assertEq(wrapper.getPrice(), 160e18);

        wrapper.removeContribution(100e18, 2e18, t0, epoch, TAU);
        assertEq(wrapper.getPrice(), 200e18);
    }

    function test_largeAccumulatorDecayUsesMulDivWithoutOverflow() public {
        uint256 bigPrice = 1e40;
        uint256 bigWeight = 1e24;
        uint64 t0 = uint64(block.timestamp);
        wrapper.update(bigPrice, bigWeight, TAU);

        vm.warp(t0 + 60);
        wrapper.update(bigPrice, bigWeight, TAU);
        assertApproxEqRel(wrapper.getPrice(), bigPrice, 1e14);
    }

    function test_oneWeiRemainingPriceStaysPositiveAfterRemoval() public {
        uint64 t0 = uint64(block.timestamp);
        wrapper.update(1, 1e23, TAU);
        uint64 epoch = wrapper.update(1e29, 1e14, TAU);

        vm.warp(t0 + 100);
        wrapper.removeContribution(1e29, 1e14, t0, epoch, TAU);

        assertTrue(wrapper.hasPrice());
        assertEq(wrapper.getPrice(), 1);
    }

    function test_oneWeiWeightAfterDecayPreservesExactPrice() public {
        // Explicit constant avoids solc --via-ir rematerializing block.timestamp after vm.warp.
        uint64 t0 = 1_000;
        vm.warp(t0);
        // tau = 2 at dt = 1 gives WAD/2 < F < WAD (0 < F < WAD rounds unscaled weight=1 to 0).
        wrapper.update(1e18, 1, 2);

        vm.warp(t0 + 1);
        wrapper.update(1e18, 1, 2);

        assertEq(wrapper.getPrice(), 1e18);
    }

    function test_discardStaleAccumulatorWhenDecayRoundsEitherToZero() public {
        uint64 t0 = uint64(block.timestamp);
        // Sub-WAD price (1 wei) decays its numerator to 0 after 1s even though decay factor > 0.
        wrapper.update(1, 1, TAU);
        vm.warp(t0 + 1);
        wrapper.update(1e18, 1, TAU);

        (uint256 weightedPrice, uint256 totalWeight,) = wrapper.getState();
        assertEq(weightedPrice, 1e18);
        assertEq(totalWeight, WAD);
        assertEq(wrapper.getPrice(), 1e18);
    }

    function test_sequentialResubmissionsDoNotLeaveResidualWeight() public {
        uint256 price = 1e18;
        // Explicit constant prevents solc --via-ir from re-reading warped block.timestamp for t0.
        uint64 t0 = 1_000;
        vm.warp(t0);
        // tau = 2 with dt = 1 yields WAD / 2 < F < WAD (~0.6065e18), where unscaled weight 2 -> 1 while 1 -> 0.
        uint256 tau = 2;

        uint64 epA = wrapper.update(price, 1, tau);
        uint64 epB = wrapper.update(price, 1, tau);

        vm.warp(t0 + 1);
        wrapper.removeContribution(price, 1, t0, epA, tau);
        wrapper.update(price, 1, tau);
        wrapper.removeContribution(price, 1, t0, epB, tau);
        wrapper.update(price, 1, tau);

        (uint256 weightedPrice, uint256 totalWeight,) = wrapper.getState();
        assertEq(weightedPrice, 2 * price);
        assertEq(totalWeight, 2 * WAD);
        assertEq(wrapper.getPrice(), price);
    }

    function test_sequentialResubmissionsWithDifferentPricesAreExact() public {
        uint64 t0 = 1_000;
        vm.warp(t0);
        uint256 tau = 2;

        uint64 epA = wrapper.update(1e18, 1, tau);
        uint64 epB = wrapper.update(1e18, 1, tau);

        vm.warp(t0 + 1);
        wrapper.removeContribution(1e18, 1, t0, epA, tau);
        wrapper.update(2e18, 1, tau);
        wrapper.removeContribution(1e18, 1, t0, epB, tau);
        wrapper.update(4e18, 1, tau);

        (, uint256 totalWeight,) = wrapper.getState();
        assertEq(totalWeight, 2 * WAD);
        assertEq(wrapper.getPrice(), 3e18);
    }

    function test_resetDiscardsPriorEligibilityOnResubmit() public {
        uint64 t0 = 1_000;
        vm.warp(t0);
        uint256 tau = 2;

        // Account A submits (price=1, weight=1); decayed numerator truncates to 0 at t0 + 1.
        uint64 epA0 = wrapper.update(1, 1, tau);

        vm.warp(t0 + 1);
        // Account B resets aggregate state when A's decayed weightedPrice rounds to 0.
        uint64 epB1 = wrapper.update(WAD, 1, tau);
        // A resubmits WAD in the same block; discarded submission at t0 must not be subtracted.
        wrapper.removeContribution(1, 1, t0, epA0, tau);
        uint64 epA1 = wrapper.update(WAD, 1, tau);

        (uint256 weightedPrice, uint256 totalWeight,) = wrapper.getState();
        assertEq(weightedPrice, 2 * WAD);
        assertEq(totalWeight, 2 * WAD);
        assertEq(wrapper.getPrice(), WAD);

        // Contributions submitted in the new epoch remain removable sequentially.
        vm.warp(t0 + 2);
        wrapper.removeContribution(WAD, 1, t0 + 1, epB1, tau);
        wrapper.update(WAD, 1, tau);
        wrapper.removeContribution(WAD, 1, t0 + 1, epA1, tau);
        wrapper.update(WAD, 1, tau);

        (uint256 afterWeightedPrice, uint256 afterTotalWeight,) = wrapper.getState();
        assertEq(afterWeightedPrice, 2 * WAD);
        assertEq(afterTotalWeight, 2 * WAD);
        assertEq(wrapper.getPrice(), WAD);
    }

    function test_sameSecondRemovalAfterResetIgnoresDiscardedAndAllowsPostReset() public {
        uint64 t0 = 1_000;
        uint256 tau = 2;

        // Step 1 (t0): A submits (WAD, WAD).
        vm.warp(t0);
        uint64 epA0 = wrapper.update(WAD, WAD, tau);

        // Step 2 (t0 + 1): C submits (1, 1).
        vm.warp(t0 + 1);
        uint64 epC0 = wrapper.update(1, 1, tau);

        // Step 3 (t0 + 2): B submits (1, 1) before the reset in the same second.
        vm.warp(t0 + 2);
        uint64 epB0 = wrapper.update(1, 1, tau);

        // Step 4 (t0 + 2): A removes old entry (triggers _reset due to F*F+1 <= WAD*G) and submits (WAD, 1).
        wrapper.removeContribution(WAD, WAD, t0, epA0, tau);
        uint64 epA1 = wrapper.update(WAD, 1, tau);

        // Step 5 (t0 + 2): B resubmits 2*WAD; B's discarded same-second contribution (epB0) must be ignored.
        wrapper.removeContribution(1, 1, t0 + 2, epB0, tau);
        uint64 epB1 = wrapper.update(2 * WAD, 1, tau);

        (uint256 weightedPrice, uint256 totalWeight,) = wrapper.getState();
        assertEq(weightedPrice, 3 * WAD);
        assertEq(totalWeight, 2 * WAD);
        assertEq(wrapper.getPrice(), (3 * WAD) / 2);

        // Post-reset submission (epB1) made at t0 + 2 must remain removable in that same second.
        wrapper.removeContribution(2 * WAD, 1, t0 + 2, epB1, tau);
        wrapper.update(3 * WAD, 1, tau);
        // C's discarded t0 + 1 entry (epC0) is also ignored later.
        wrapper.removeContribution(1, 1, t0 + 1, epC0, tau);
        // Post-reset submission epA1 remains removable.
        wrapper.removeContribution(WAD, 1, t0 + 2, epA1, tau);
        assertEq(wrapper.getPrice(), 3 * WAD);
    }

    function test_delayedOneWeiUpdateClampsTotalWeight() public {
        uint64 t0 = 1_000;
        vm.warp(t0);
        uint256 tau = 2;

        wrapper.update(1, 2, tau);

        vm.warp(t0 + 1);
        wrapper.update(1, 1, tau);

        assertTrue(wrapper.hasPrice());
        assertEq(wrapper.getPrice(), 1);
    }

    function testFuzz_delayedUpdateImpliesPositivePrice(
        uint256 p1,
        uint256 w1,
        uint256 p2,
        uint256 w2,
        uint256 dt,
        uint256 tau
    ) public {
        p1 = bound(p1, 1, 1e30);
        w1 = bound(w1, 1, 1e24);
        p2 = bound(p2, 1, 1e30);
        w2 = bound(w2, 1, 1e24);
        dt = bound(dt, 0, 30 days);
        tau = bound(tau, 1, TAU);

        uint64 t0 = 1_000;
        vm.warp(t0);
        wrapper.update(p1, w1, tau);

        vm.warp(t0 + dt);
        wrapper.update(p2, w2, tau);

        assertTrue(wrapper.hasPrice());
        assertGt(wrapper.getPrice(), 0);
    }

    function testFuzz_hasPriceImpliesPositivePrice(
        uint256 p1,
        uint256 w1,
        uint256 p2,
        uint256 w2,
        uint256 dt
    ) public {
        p1 = bound(p1, 1, 1e30);
        w1 = bound(w1, 1, 1e24);
        p2 = bound(p2, 1, 1e30);
        w2 = bound(w2, 1, 1e24);
        dt = bound(dt, 0, 30 days);

        uint64 t0 = uint64(block.timestamp);
        wrapper.update(p1, w1, TAU);
        uint64 ep2 = wrapper.update(p2, w2, TAU);

        vm.warp(t0 + dt);
        wrapper.removeContribution(p2, w2, t0, ep2, TAU);

        if (wrapper.hasPrice()) {
            assertGt(wrapper.getPrice(), 0);
        } else {
            assertEq(wrapper.getPrice(), 0);
        }
    }
}
