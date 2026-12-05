// SPDX-License-Identifier: AEL
pragma solidity ^0.8.23;

import { Math } from "@openzeppelin/contracts/utils/math/Math.sol";
import { WadExp } from "./WadExp.sol";

// Time-decayed weighted price averaging for Karma.
//
// Maintains two decaying accumulators (weightedPrice and totalWeight) whose
// ratio gives the current consensus price. Each new submission decays the
// existing accumulators by exp(-dt/tau) before folding in the new value.
//
// Decay cancels in the ratio (numerator and denominator both multiplied by
// the same factor), so applying additional decay at read time is not needed.
library PriceAverager {
    uint256 internal constant WAD = 1e18;

    error ZeroTau();

    struct State {
        // Decayed accumulator of (price * weight) contributions (full precision avoids sub-WAD truncation)
        uint256 weightedPrice;
        // Decayed accumulator of WAD-scaled weight contributions
        uint256 totalWeight;
        // Timestamp of the last update (0 = no submissions yet)
        uint64 lastUpdateTime;
        // Timestamp of the latest aggregate reset; prior contributions are no longer in the accumulators
        uint64 resetTime;
    }

    // Update the averager with a new (price, weight) contribution.
    // Removes the effect of elapsed time on the existing accumulators,
    // then adds the new contribution on top.
    function update(State storage self, uint256 price, uint256 weight, uint256 tau) internal {
        if (tau == 0) revert ZeroTau();
        if (price == 0 || weight < 1) return;

        uint256 contrib = price * weight;
        uint256 scaledWeight = weight * WAD;
        uint64 lastUpdate = self.lastUpdateTime;
        uint256 curWeight = self.totalWeight;

        if (lastUpdate == 0 || curWeight == 0) {
            self.weightedPrice = contrib;
            self.totalWeight = scaledWeight;
            self.lastUpdateTime = uint64(block.timestamp);
            return;
        }

        uint256 dt = block.timestamp - uint256(lastUpdate);
        if (dt == 0) {
            // Skip expWad and redundant lastUpdateTime SSTORE on same-block updates or right after removal.
            self.weightedPrice += contrib;
            self.totalWeight = curWeight + scaledWeight;
            return;
        }

        uint256 decay = _decayFactor(dt, tau);
        uint256 decayedPrice = _mulDiv(self.weightedPrice, decay, WAD);
        uint256 decayedWeight = _mulDiv(curWeight, decay, WAD);
        uint64 nowTs = uint64(block.timestamp);
        if (decayedWeight == 0 || decayedPrice == 0) {
            // Reset empty or truncated history and block later removals of discarded contributions.
            self.weightedPrice = contrib;
            self.totalWeight = scaledWeight;
            self.resetTime = nowTs;
        } else {
            uint256 newWeightedPrice = decayedPrice + contrib;
            self.weightedPrice = newWeightedPrice;
            self.totalWeight = _clampWeight(newWeightedPrice, decayedWeight + scaledWeight);
        }
        self.lastUpdateTime = nowTs;
    }

    // Remove a prior contribution (used when the same account resubmits).
    // prevPrice and prevWeight are the stored values from the user's previous submission.
    // This is called before folding in the new submission so old entries do not accumulate.
    function removeContribution(
        State storage self,
        uint256 prevPrice,
        uint256 prevWeight,
        uint64 prevTimestamp,
        uint256 tau
    ) internal {
        if (tau == 0) revert ZeroTau();
        if (prevPrice == 0 || prevWeight == 0 || prevTimestamp == 0) return;

        uint64 lastUpdate = self.lastUpdateTime;
        if (lastUpdate == 0 || prevTimestamp < self.resetTime) return;

        uint256 curWeight = self.totalWeight;
        if (curWeight == 0) return;

        uint256 curWeightedPrice = self.weightedPrice;
        uint256 elapsed = block.timestamp - uint256(lastUpdate);
        if (elapsed > 0) {
            uint256 factor = _decayFactor(elapsed, tau);
            curWeightedPrice = _mulDiv(curWeightedPrice, factor, WAD);
            curWeight = _mulDiv(curWeight, factor, WAD);
            if (curWeight == 0 || curWeightedPrice == 0) {
                _reset(self);
                return;
            }
        }

        uint256 scaledPrevWeight = prevWeight * WAD;
        uint256 dt = block.timestamp - uint256(prevTimestamp);
        uint256 decayedPrice;
        uint256 decayedWeight;
        if (dt == 0) {
            decayedPrice = prevPrice * prevWeight;
            decayedWeight = scaledPrevWeight;
        } else {
            uint256 decay = _decayFactor(dt, tau);
            if (decay == 0) {
                if (elapsed > 0) {
                    self.weightedPrice = curWeightedPrice;
                    self.totalWeight = _clampWeight(curWeightedPrice, curWeight);
                    self.lastUpdateTime = uint64(block.timestamp);
                }
                return;
            }
            decayedPrice = _mulDiv(prevPrice * prevWeight, decay, WAD);
            decayedWeight = _mulDiv(scaledPrevWeight, decay, WAD);
        }

        // Clear all fields together if rounding exhausts either accumulator so hasPrice() implies getPrice() > 0.
        if (curWeight <= decayedWeight || curWeightedPrice <= decayedPrice) {
            _reset(self);
            return;
        }

        uint256 newWeight = curWeight - decayedWeight;
        uint256 newWeightedPrice = curWeightedPrice - decayedPrice;
        self.totalWeight = _clampWeight(newWeightedPrice, newWeight);
        self.weightedPrice = newWeightedPrice;
        if (elapsed > 0) {
            self.lastUpdateTime = uint64(block.timestamp);
        }
    }

    // Current weighted average price. Returns 0 when no submissions exist
    // so downstream consumer pools do not revert on construction.
    function getPrice(State storage self) internal view returns (uint256 price) {
        uint256 totalWeight = self.totalWeight;
        if (self.lastUpdateTime == 0 || totalWeight == 0) return 0;
        // Decay cancels in numerator/denominator ratio - no read-time decay needed.
        price = _mulDiv(self.weightedPrice, WAD, totalWeight);
    }

    // True once at least one submission has been recorded.
    function hasPrice(State storage self) internal view returns (bool) {
        return self.lastUpdateTime > 0 && self.totalWeight > 0;
    }

    function _reset(State storage self) private {
        self.weightedPrice = 0;
        self.totalWeight = 0;
        self.lastUpdateTime = 0;
        self.resetTime = uint64(block.timestamp);
    }

    function _clampWeight(uint256 weightedPrice, uint256 weight) private pure returns (uint256) {
        if (weightedPrice <= type(uint256).max / WAD) {
            // Safe: guarded above so weightedPrice * WAD cannot overflow.
            uint256 maxWeight;
            unchecked {
                maxWeight = weightedPrice * WAD;
            }
            // Multi-term floor rounding on decay can leave totalWeight above scaled weightedPrice at 1-wei prices.
            if (weight > maxWeight) return maxWeight;
        }
        return weight;
    }

    function _mulDiv(uint256 x, uint256 y, uint256 d) private pure returns (uint256) {
        if (x == 0 || y == 0) return 0;
        // Safe: x * y <= type(uint256).max is verified before multiplying on the fast path.
        unchecked {
            if (x <= type(uint256).max / y) {
                return (x * y) / d;
            }
        }
        return Math.mulDiv(x, y, d);
    }

    // exp(-dt / tau) in WAD. Returns WAD when dt == 0.
    function _decayFactor(uint256 dt, uint256 tau) internal pure returns (uint256 factor) {
        if (tau == 0) revert ZeroTau();
        if (dt == 0) return WAD;

        int256 x = -int256((dt * WAD) / tau);
        int256 expResult = WadExp.expWad(x);

        if (expResult < 0) return 0;
        factor = uint256(expResult);
        if (factor > WAD) factor = WAD;
    }
}
