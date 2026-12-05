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
        // Decayed accumulator of weight contributions
        uint256 totalWeight;
        // Timestamp of the last update (0 = no submissions yet)
        uint64 lastUpdateTime;
    }

    // Update the averager with a new (price, weight) contribution.
    // Removes the effect of elapsed time on the existing accumulators,
    // then adds the new contribution on top.
    function update(State storage self, uint256 price, uint256 weight, uint256 tau) internal {
        if (tau == 0) revert ZeroTau();
        if (price == 0 || weight < 1) return;

        uint256 contrib = price * weight;
        uint64 lastUpdate = self.lastUpdateTime;
        uint256 curWeight = self.totalWeight;

        if (lastUpdate == 0 || curWeight == 0) {
            self.weightedPrice = contrib;
            self.totalWeight = weight;
            self.lastUpdateTime = uint64(block.timestamp);
            return;
        }

        uint256 dt = block.timestamp - uint256(lastUpdate);
        if (dt == 0) {
            // Skip expWad and redundant lastUpdateTime SSTORE on same-block updates or right after removal.
            self.weightedPrice += contrib;
            self.totalWeight = curWeight + weight;
            return;
        }

        uint256 decay = _decayFactor(dt, tau);
        if (decay == 0) {
            self.weightedPrice = contrib;
            self.totalWeight = weight;
        } else {
            self.weightedPrice = _mulWad(self.weightedPrice, decay) + contrib;
            self.totalWeight = _mulWad(curWeight, decay) + weight;
        }
        self.lastUpdateTime = uint64(block.timestamp);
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
        uint256 curWeight = self.totalWeight;
        if (lastUpdate == 0 || curWeight == 0) return;

        uint256 curWeightedPrice = self.weightedPrice;
        uint256 elapsed = block.timestamp - uint256(lastUpdate);
        if (elapsed > 0) {
            uint256 factor = _decayFactor(elapsed, tau);
            if (factor == 0) {
                _reset(self);
                return;
            }
            curWeightedPrice = _mulWad(curWeightedPrice, factor);
            curWeight = _mulWad(curWeight, factor);
            self.lastUpdateTime = uint64(block.timestamp);
        }

        uint256 dt = block.timestamp - uint256(prevTimestamp);
        uint256 decayedPrice;
        uint256 decayedWeight;
        if (dt == 0) {
            decayedPrice = prevPrice * prevWeight;
            decayedWeight = prevWeight;
        } else {
            uint256 decay = _decayFactor(dt, tau);
            if (decay == 0) {
                if (curWeight == 0 || curWeightedPrice == 0) {
                    _reset(self);
                } else if (elapsed > 0) {
                    if (curWeightedPrice < curWeight) curWeight = curWeightedPrice;
                    self.weightedPrice = curWeightedPrice;
                    self.totalWeight = curWeight;
                }
                return;
            }
            decayedPrice = _mulWad(prevPrice * prevWeight, decay);
            decayedWeight = _mulWad(prevWeight, decay);
        }

        // Clear all fields together if rounding exhausts either accumulator so hasPrice() implies getPrice() > 0.
        if (curWeight <= decayedWeight || curWeightedPrice <= decayedPrice) {
            _reset(self);
            return;
        }

        uint256 newWeight = curWeight - decayedWeight;
        uint256 newWeightedPrice = curWeightedPrice - decayedPrice;
        // Multi-term floor rounding on decay can leave totalWeight 1 wei above weightedPrice when a 1-wei price remains.
        if (newWeightedPrice < newWeight) newWeight = newWeightedPrice;

        self.totalWeight = newWeight;
        self.weightedPrice = newWeightedPrice;
    }

    // Current weighted average price. Returns 0 when no submissions exist
    // so downstream consumer pools do not revert on construction.
    function getPrice(State storage self) internal view returns (uint256 price) {
        uint256 totalWeight = self.totalWeight;
        if (self.lastUpdateTime == 0 || totalWeight == 0) return 0;
        // Decay cancels in numerator/denominator ratio - no read-time decay needed.
        price = self.weightedPrice / totalWeight;
    }

    // True once at least one submission has been recorded.
    function hasPrice(State storage self) internal view returns (bool) {
        return self.lastUpdateTime > 0 && self.totalWeight > 0;
    }

    function _reset(State storage self) private {
        self.weightedPrice = 0;
        self.totalWeight = 0;
        self.lastUpdateTime = 0;
    }

    function _mulWad(uint256 x, uint256 y) private pure returns (uint256) {
        if (y == 0) return 0;
        // Safe: x * y <= type(uint256).max is verified before multiplying on the fast path.
        unchecked {
            if (x <= type(uint256).max / y) {
                return (x * y) / WAD;
            }
        }
        return Math.mulDiv(x, y, WAD);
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
