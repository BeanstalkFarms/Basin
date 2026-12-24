// SPDX-License-Identifier: MIT

pragma solidity ^0.8.20;

import {IPump} from "src/interfaces/pumps/IPump.sol";
import {IMultiFlowPumpErrors} from "src/interfaces/pumps/IMultiFlowPumpErrors.sol";
import {IWell, Call} from "src/interfaces/IWell.sol";
import {IInstantaneousPump} from "src/interfaces/pumps/IInstantaneousPump.sol";
import {IMultiFlowPumpWellFunction} from "src/interfaces/IMultiFlowPumpWellFunction.sol";
import {ICumulativePump} from "src/interfaces/pumps/ICumulativePump.sol";
import {ABDKMathQuad} from "src/libraries/ABDKMathQuad.sol";
import {LibBytes16} from "src/libraries/LibBytes16.sol";
import {LibLastReserveBytes} from "src/libraries/LibLastReserveBytes.sol";
import {Math} from "oz/utils/math/Math.sol";
import {SafeCast} from "oz/utils/math/SafeCast.sol";
import {LibMath} from "src/libraries/LibMath.sol";

/**
 * @title MultiFlowPump
 * @author Brendan
 * @notice Stores a geometric EMA and cumulative geometric SMA for each reserve.
 * @dev A Pump designed for use in Beanstalk with 2 tokens.
 *
 * This Pump has 3 main features:
 *  1. Multi-block MEV resistence reserves
 *  2. MEV-resistant Geometric EMA intended for instantaneous reserve queries
 *  3. MEV-resistant Cumulative Geometric intended for SMA reserve queries
 *
 * Note: If an `update` call is made with a reserve of 0, the Geometric mean oracles will be set to 0.
 * Each Well is responsible for ensuring that an `update` call cannot be made with a reserve of 0.
 *
 * Capped reserves are only ever calculated by the Well Function. If any Well Function call that capping needs
 * fails, for any reason, the Pump holds its last capped reserves: the stored last reserves, and the reserves every
 * read function is based on, are either the previous last reserves or a value produced entirely by Well Function
 * calls that succeeded. No placeholder value stands in for a failed call. See {_capReserves}.
 */
contract MultiFlowPump is IPump, IMultiFlowPumpErrors, IInstantaneousPump, ICumulativePump {
    using LibLastReserveBytes for bytes32;
    using LibBytes16 for bytes32;
    using ABDKMathQuad for bytes16;
    using ABDKMathQuad for uint256;
    using SafeCast for int256;
    using Math for uint256;
    using LibMath for uint256;

    uint256 constant CAP_PRECISION = 1e18;
    uint256 constant CAP_PRECISION2 = 2 ** 128;
    bytes16 constant MAX_CONVERT_TO_128x128 = 0x407dffffffffffffffffffffffffffff;
    uint256 constant MAX_SEARCH_STEPS = 10;
    uint256 constant MAX_FAILED_STEPS = 2;
    bytes16 constant LOG2_MAX = 0x40060000000000000000000000000000; // 128
    bytes16 constant STORED_BITS = 0xffffffffffffffffffffffffff000000; // the 104 bits {LibLastReserveBytes} keeps
    uint256 constant MAX_NUDGES = 1;
    uint256 constant NUDGE_PRECISION = 1e6;
    /**
     * The most gas the Well Function gets for one `calcLpTokenSupply`, `calcRate` or `calcReserve`.
     *
     * A Well calls its Pump with all but 1/64 of its gas and goes on if the Pump runs out. So if an update can cost
     * more than about 63 times what the Well still has to do afterwards (43,000 gas for a `sync`), whoever calls
     * the Well can choose a gas limit with which the Well completes and the Pump is not updated: above 2.7 million
     * gas. Stable2 uses 485,000 gas on reserves it does not converge on and at most 87,000 on any others (measured
     * up to one reserve a billion times the other, with 6 and with 18 decimals). With this limit, and with the
     * limits on how many such reserves one update tries ({MAX_NUDGES}, {MAX_FAILED_STEPS}) and on how long it
     * searches ({MAX_SEARCH_STEPS}), an update stays under 2 million gas.
     *
     * A Well Function that needs more for one of these calculations cannot be used with this Pump: every update
     * would hold.
     */
    uint256 constant MAX_CALCULATION_GAS = 120_000;
    /**
     * The most gas the Well Function gets for one `calcReserveAtRatioSwap`. Stable2 uses up to 320,000 for a price
     * its table covers, in the order {calcReservesAtRatioSwap} solves in, and about 20,000 to refuse one it does
     * not cover. If a solve needs more, the reserves are searched for instead.
     */
    uint256 constant MAX_SOLVE_GAS = 400_000;

    struct PumpState {
        uint40 lastTimestamp;
        uint256[] lastReserves;
        bytes16[] emaReserves;
        bytes16[] cumulativeReserves;
    }

    struct CapReservesParameters {
        bytes16[][] maxRateChanges;
        bytes16 maxLpSupplyIncrease;
        bytes16 maxLpSupplyDecrease;
    }

    struct CapRatesVariables {
        uint256 r;
        uint256 rLast;
        uint256 rLimit;
        uint256[] ratios;
    }

    struct SearchVariables {
        uint256 lpTokenSupply;
        bool increased; // the rate of the reserves is above the limit (otherwise below it)
        uint256 eighth; // an eighth of the step from the last rate to the limit
        uint256 tolerance; // how far inside the limit a point is close enough to it
        uint256 within; // reserve `j` of the best point found so far: its rate is within the limit
        uint256 reserveI; // reserve `i` of that point
        uint256 beyond; // reserve `j` of a point whose rate is beyond the limit
        uint256 failed; // how many points could not be calculated
        uint256 retry; // reserve `j` of the point tried last, if it could not be calculated (otherwise 0)
        bool interpolate; // whether the values below are set
        bytes16 target; // log2 of the rate each step aims for: just inside the limit
        // log2 of reserve `j` and of the rate, for the two points calculated last
        bytes16 x0;
        bytes16 r0;
        bytes16 x1;
        bytes16 r1;
    }

    //////////////////// PUMP ////////////////////

    /**
     * @dev Update the Pump's manipulation resistant reserve balances for a given `well` with `reserves`.
     */
    function update(uint256[] calldata reserves, bytes calldata data) external {
        // Require two token well
        if (reserves.length != 2) {
            revert TooManyTokens();
        }

        (bytes16 alpha, uint256 capInterval, CapReservesParameters memory crp) =
            abi.decode(data, (bytes16, uint256, CapReservesParameters));
        uint256 numberOfReserves = reserves.length;
        PumpState memory pumpState;

        // All reserves are stored starting at the msg.sender address slot in storage.
        bytes32 slot = _getSlotForAddress(msg.sender);

        // Read: Last Timestamp & Last Reserves
        (, pumpState.lastTimestamp, pumpState.lastReserves) = slot.readLastReserves();

        // If the last timestamp is 0, then the pump has never been used before.
        if (pumpState.lastTimestamp == 0) {
            _init(slot, uint40(block.timestamp), reserves);
            return;
        }

        if (reserves[0] == 0 && reserves[1] == 0) {
            slot.resetLastReserves(numberOfReserves);
            return;
        }

        bytes16 alphaN;
        bytes16 deltaTimestampBytes;
        uint256 capExponent;
        // Isolate in brackets to prevent stack too deep errors
        {
            uint256 deltaTimestamp = _getDeltaTimestamp(pumpState.lastTimestamp);
            // If no time has passed, don't update the pump reserves.
            if (deltaTimestamp == 0) return;
            alphaN = alpha.powu(deltaTimestamp);
            deltaTimestampBytes = deltaTimestamp.fromUInt();
            // Round up in case capInterval > block time to guarantee capExponent > 0 if time has passed since the last update.
            capExponent = calcCapExponent(deltaTimestamp, capInterval);
        }

        pumpState.lastReserves = _capReserves(msg.sender, pumpState.lastReserves, reserves, capExponent, crp);

        // If the last reserves have been manipulated to 0, reset the pump.
        if (pumpState.lastReserves[0] == 0 && pumpState.lastReserves[1] == 0) {
            slot.resetLastReserves(numberOfReserves);
            return;
        }

        // Read: Cumulative & EMA Reserves
        // Start at the slot after `pumpState.lastReserves`
        uint256 numSlots = _getSlotsOffset(numberOfReserves);
        assembly {
            slot := add(slot, numSlots)
        }
        pumpState.emaReserves = slot.readBytes16(numberOfReserves);
        assembly {
            slot := add(slot, numSlots)
        }
        pumpState.cumulativeReserves = slot.readBytes16(numberOfReserves);

        bytes16 lastReserve;
        for (uint256 i; i < numberOfReserves; ++i) {
            lastReserve = pumpState.lastReserves[i].fromUIntToLog2();
            pumpState.emaReserves[i] =
                lastReserve.mul((ABDKMathQuad.ONE.sub(alphaN))).add(pumpState.emaReserves[i].mul(alphaN));
            pumpState.cumulativeReserves[i] = pumpState.cumulativeReserves[i].add(lastReserve.mul(deltaTimestampBytes));
        }

        // Write: Cumulative & EMA Reserves
        // Order matters: work backwards to avoid using a new memory var to count up
        slot.storeBytes16(pumpState.cumulativeReserves);
        assembly {
            slot := sub(slot, numSlots)
        }
        slot.storeBytes16(pumpState.emaReserves);
        assembly {
            slot := sub(slot, numSlots)
        }

        // Write: Last Timestamp & Last Reserves
        slot.storeLastReserves(uint40(block.timestamp), pumpState.lastReserves);
    }

    /**
     * @dev On first update for a particular Well, initialize oracle with
     * reserves data.
     *
     * The first reserves are stored as they are, without a call to the Well Function. If the Well Function cannot
     * calculate the LP token supply and the rate of these reserves, the Pump holds them for as long as that stays
     * so (see {_capReserves}). Whoever adds this Pump to a Well that already has reserves should check this first.
     */
    function _init(bytes32 slot, uint40 lastTimestamp, uint256[] memory reserves) internal {
        uint256 numberOfReserves = reserves.length;
        bytes16[] memory byteReserves = new bytes16[](numberOfReserves);

        // Skip {_capReserve} since we have no prior reference

        for (uint256 i; i < numberOfReserves; ++i) {
            uint256 _reserve = reserves[i];
            if (_reserve == 0) return;
            byteReserves[i] = _reserve.fromUIntToLog2();
        }

        // Write: Last Timestamp & Last Reserves
        slot.storeLastReserves(lastTimestamp, reserves);

        // Write: EMA Reserves
        // Start at the slot after `byteReserves`
        uint256 numSlots = _getSlotsOffset(numberOfReserves);
        assembly {
            slot := add(slot, numSlots)
        }
        slot.storeBytes16(byteReserves); // EMA Reserves
    }

    //////////////////// LAST RESERVES ////////////////////

    /**
     * @dev Reads the last capped reserves from the Pump from storage.
     */
    function readLastCappedReserves(
        address well,
        bytes memory
    ) public view returns (uint256[] memory lastCappedReserves) {
        uint8 numberOfReserves;
        (numberOfReserves,, lastCappedReserves) = _getSlotForAddress(well).readLastReserves();
        if (numberOfReserves == 0) {
            revert NotInitialized();
        }
    }

    /**
     * @dev Reads the capped reserves from the Pump updated to the current block using the current reserves of `well`.
     */
    function readCappedReserves(
        address well,
        bytes calldata data
    ) external view returns (uint256[] memory cappedReserves) {
        (, uint256 capInterval, CapReservesParameters memory crp) =
            abi.decode(data, (bytes16, uint256, CapReservesParameters));
        bytes32 slot = _getSlotForAddress(well);
        uint256[] memory currentReserves = IWell(well).getReserves();
        uint8 numberOfReserves;
        uint40 lastTimestamp;
        (numberOfReserves, lastTimestamp, cappedReserves) = slot.readLastReserves();
        if (numberOfReserves == 0) {
            revert NotInitialized();
        }
        uint256 deltaTimestamp = _getDeltaTimestamp(lastTimestamp);
        if (deltaTimestamp == 0) {
            return cappedReserves;
        }

        uint256 capExponent = calcCapExponent(deltaTimestamp, capInterval);
        cappedReserves = _capReserves(well, cappedReserves, currentReserves, capExponent, crp);
    }

    /**
     * @notice Cap `reserves` to have at most a maximum % increase/decrease in rate and a maximum % increase/decrease in total liquidity
     * in relation to `lastReserves` based on the parameters defined in `crp` and the time passed since the last update, which is used
     * to calculate `capExponent`.
     * @param well The address of the Well
     * @param lastReserves The last capped reserves.
     * @param reserves The current reserves being capped.
     * @param capExponent The exponent to raise the all % changes to.
     * @param crp The parameters for capping reserves. See {CapReservesParameters}.
     * @return cappedReserves The current reserves capped to the maximum % changes defined by `crp`.
     *
     * @dev If a Well Function call needed to cap the reserves fails, a copy of `lastReserves` is returned (the Pump
     * "holds"). A failure is never replaced by a placeholder value and never lifts a cap.
     *
     * The Pump also holds if the Well Function cannot calculate the LP token supply and the rate of the capped
     * reserves themselves. Those are the two calculations the next call starts from, so reserves that fail them
     * could never be left again: every later call would hold. Holding one step earlier keeps the Pump able to
     * follow the Well as soon as the Well Function can calculate again.
     *
     * A hold still records the time of the update. A step that was refused because Stable2 does not converge on some
     * exact reserves is not refused for good, even if the Pump is updated with the same reserves at a constant
     * interval (as in every block of Base): see {_tryCalcLpTokenSupplyNear}.
     *
     * The check is made on the capped reserves as they will be read back from storage, which keeps the first 104
     * bits of each reserve as a quadruple-precision float (see {LibLastReserveBytes}): exact for reserves below 2^89,
     * rounded down above that.
     *
     * The returned array is always newly allocated or the (possibly modified) `reserves` array. It is never
     * `lastReserves`, and `lastReserves` is never modified.
     */
    function _capReserves(
        address well,
        uint256[] memory lastReserves,
        uint256[] memory reserves,
        uint256 capExponent,
        CapReservesParameters memory crp
    ) internal view returns (uint256[] memory cappedReserves) {
        Call memory wf = IWell(well).wellFunction();
        IMultiFlowPumpWellFunction mfpWf = IMultiFlowPumpWellFunction(wf.target);

        bool success;
        // The order that the LP token supply and the rates are capped are dependent upon the values of the reserves to maximize precision.
        (success, cappedReserves) = _capLpTokenSupply(lastReserves, reserves, capExponent, crp, mfpWf, wf.data, true);

        if (success) {
            // If `_capLpTokenSupply` returns an empty array, then the rates should be capped first.
            if (cappedReserves.length == 0) {
                (success, cappedReserves) = _capRates(lastReserves, reserves, capExponent, crp, mfpWf, wf.data);
                if (success) {
                    (success, cappedReserves) =
                        _capLpTokenSupply(lastReserves, cappedReserves, capExponent, crp, mfpWf, wf.data, false);
                }
            } else {
                (success, cappedReserves) = _capRates(lastReserves, cappedReserves, capExponent, crp, mfpWf, wf.data);
            }
        }

        // Hold if a Well Function call failed, or if the Pump could not continue from the capped reserves.
        if (!success || !_canCapFrom(cappedReserves, mfpWf, wf.data)) {
            cappedReserves = _copyReserves(lastReserves);
        }
    }

    /**
     * @dev Returns whether the Well Function can perform, on `reserves`, the two calculations that capping starts
     * from when `reserves` are the last capped reserves: the LP token supply and the rate, in the orientation
     * {_capRates} uses. May move `reserves` by less than a millionth: see {_tryCalcLpTokenSupplyNear}.
     *
     * The calculations are made on the reserves as the Pump will read them back: see {_asStored}. A reserve of 2^89
     * or more is rounded down when it is stored, and Stable2 can fail on the rounded reserves where it succeeds on
     * the exact ones.
     */
    function _canCapFrom(
        uint256[] memory reserves,
        IMultiFlowPumpWellFunction mfpWf,
        bytes memory data
    ) internal view returns (bool success) {
        uint256[] memory stored = _asStored(reserves);
        (success,) = tryCalcLpTokenSupply(mfpWf, stored, data);
        if (!success) {
            // As in {_tryCalcLpTokenSupplyNear}, for the reserves as they are stored.
            uint256 k = reserves[0] > reserves[1] ? 0 : 1;
            uint256 reserve = reserves[k];
            uint256 range = reserve / NUDGE_PRECISION;
            // Too small to be changed by so little.
            if (range == 0) return false;
            for (uint256 n; n < MAX_NUDGES && !success; ++n) {
                reserves[k] = reserve - 1 - uint256(keccak256(abi.encode(block.timestamp, n))) % range;
                stored = _asStored(reserves);
                (success,) = tryCalcLpTokenSupply(mfpWf, stored, data);
            }
            if (!success) return false;
        }
        (uint256 i, uint256 j) = stored[0] > stored[1] ? (0, 1) : (1, 0);
        (success,) = tryCalcRate(mfpWf, stored, i, j, data);
    }

    /**
     * @dev Returns `reserves` as the Pump reads them back once they are stored as its last capped reserves:
     * {LibLastReserveBytes} keeps the first 104 bits of each as a quadruple-precision float, which rounds a reserve
     * of 2^89 or more down.
     */
    function _asStored(
        uint256[] memory reserves
    ) internal pure returns (uint256[] memory stored) {
        stored = new uint256[](reserves.length);
        for (uint256 k; k < reserves.length; ++k) {
            stored[k] = (reserves[k].fromUInt() & STORED_BITS).toUInt();
        }
    }

    /**
     * @dev Cap the change in ratio of `reserves` to a maximum % change from `lastReserves`.
     * Returns `success = false` and a copy of `lastReserves` if a Well Function call fails.
     * `reserves` may be modified and returned.
     */
    function _capRates(
        uint256[] memory lastReserves,
        uint256[] memory reserves,
        uint256 capExponent,
        CapReservesParameters memory crp,
        IMultiFlowPumpWellFunction mfpWf,
        bytes memory data
    ) internal view returns (bool success, uint256[] memory cappedReserves) {
        cappedReserves = reserves;
        // Part 1: Cap Rates
        // Use the larger reserve as the numerator for the ratio to maximize precision
        (uint256 i, uint256 j) = lastReserves[0] > lastReserves[1] ? (0, 1) : (1, 0);
        CapRatesVariables memory crv;
        (success, crv.rLast) = tryCalcRate(mfpWf, lastReserves, i, j, data);
        if (success) {
            (success, crv.r) = tryCalcRate(mfpWf, cappedReserves, i, j, data);
            if (!success) {
                // The rate needs the LP token supply.
                (success,) = _tryCalcLpTokenSupplyNear(mfpWf, cappedReserves, data);
                if (success) (success, crv.r) = tryCalcRate(mfpWf, cappedReserves, i, j, data);
            }
        }
        // The rate of the last or of the current reserves cannot be calculated: hold.
        if (!success) return (false, _copyReserves(lastReserves));

        // A rate that the Well Function itself returns as the maximum is infinite, which can only be due to
        // unintended behavior. Therefore, to get the reseves back to a normal state, return the current reserves.
        // (A rate that could not be calculated at all holds, above.)
        if (crv.rLast == type(uint256).max) {
            return (true, reserves);
        }

        // If the ratio increased, check that it didn't increase above the max.
        if (crv.r > crv.rLast) {
            bytes16 tempExp = ABDKMathQuad.ONE.add(crp.maxRateChanges[i][j]).powu(capExponent);
            crv.rLimit = tempExp.cmp(MAX_CONVERT_TO_128x128) != -1
                ? crv.rLimit = type(uint256).max
                : crv.rLast.mulDivOrMax(tempExp.to128x128().toUint256(), CAP_PRECISION2);
            if (crv.r > crv.rLimit) {
                success = calcReservesAtRatioSwap(mfpWf, crv, lastReserves, cappedReserves, i, j, data);
            }
            // If the ratio decreased, check that it didn't overflow during calculation
        } else if (crv.r < crv.rLast) {
            bytes16 tempExp = ABDKMathQuad.ONE.div(ABDKMathQuad.ONE.add(crp.maxRateChanges[j][i])).powu(capExponent);
            // Check for overflow before converting to 128x128
            if (tempExp.cmp(MAX_CONVERT_TO_128x128) != -1) {
                crv.rLimit = 0; // Set limit to 0 in case of overflow
            } else {
                crv.rLimit = crv.rLast.mulDiv(tempExp.to128x128().toUint256(), CAP_PRECISION2);
            }
            if (crv.r < crv.rLimit) {
                success = calcReservesAtRatioSwap(mfpWf, crv, lastReserves, cappedReserves, i, j, data);
            }
        }
        // The Well Function cannot calculate the reserves at the rate limit: hold.
        if (!success) cappedReserves = _copyReserves(lastReserves);
    }

    /**
     * @dev Cap the change in LP Token Supply of `reserves` to a maximum % change from `lastReserves`.
     * Returns `success = false` and a copy of `lastReserves` if a Well Function call fails.
     * Returns `success = true` and an empty array if `returnIfBelowMin` is set and the LP Token Supply has to be
     * capped down: the caller then caps the rates first. An empty array never signals a failure.
     */
    function _capLpTokenSupply(
        uint256[] memory lastReserves,
        uint256[] memory reserves,
        uint256 capExponent,
        CapReservesParameters memory crp,
        IMultiFlowPumpWellFunction mfpWf,
        bytes memory data,
        bool returnIfBelowMin
    ) internal view returns (bool success, uint256[] memory cappedReserves) {
        cappedReserves = reserves;
        // Part 2: Cap LP Token Supply Change
        uint256 lastLpTokenSupply;
        uint256 lpTokenSupply;
        (success, lastLpTokenSupply) = tryCalcLpTokenSupply(mfpWf, lastReserves, data);
        if (success) (success, lpTokenSupply) = _tryCalcLpTokenSupplyNear(mfpWf, cappedReserves, data);
        // The LP Token Supply of the last or of the current reserves cannot be calculated: hold.
        if (!success) return (false, _copyReserves(lastReserves));

        // If LP Token Supply increased, check that it didn't increase above the max.
        if (lpTokenSupply > lastLpTokenSupply) {
            bytes16 tempExp = ABDKMathQuad.ONE.add(crp.maxLpSupplyIncrease).powu(capExponent);
            uint256 maxLpTokenSupply = tempExp.cmp(MAX_CONVERT_TO_128x128) != -1
                ? type(uint256).max
                : lastLpTokenSupply.mulDiv(tempExp.to128x128().toUint256(), CAP_PRECISION2);

            if (lpTokenSupply > maxLpTokenSupply) {
                // If `_capLpTokenSupply` decreases the reserves, cap the ratio first, to maximize precision.
                if (returnIfBelowMin) return (true, new uint256[](0));
                (success, cappedReserves) =
                    tryCalcLPTokenUnderlying(mfpWf, maxLpTokenSupply, cappedReserves, lpTokenSupply, data);
            }
            // If LP Token Supply decreased, check that it didn't decrease below the min.
        } else if (lpTokenSupply < lastLpTokenSupply) {
            uint256 minLpTokenSupply = lastLpTokenSupply
                * (ABDKMathQuad.ONE.sub(crp.maxLpSupplyDecrease)).powu(capExponent).to128x128().toUint256() / CAP_PRECISION2;
            if (lpTokenSupply < minLpTokenSupply) {
                (success, cappedReserves) =
                    tryCalcLPTokenUnderlying(mfpWf, minLpTokenSupply, cappedReserves, lpTokenSupply, data);
            }
        }
        // The Well Function cannot calculate the reserves at the capped LP Token Supply: hold.
        if (!success) cappedReserves = _copyReserves(lastReserves);
    }

    //////////////////// EMA RESERVES ////////////////////

    function readLastInstantaneousReserves(
        address well,
        bytes memory
    ) external view returns (uint256[] memory emaReserves) {
        bytes32 slot = _getSlotForAddress(well);
        uint8 numberOfReserves = slot.readNumberOfReserves();
        if (numberOfReserves == 0) {
            revert NotInitialized();
        }
        uint256 offset = _getSlotsOffset(numberOfReserves);
        assembly {
            slot := add(slot, offset)
        }
        bytes16[] memory byteReserves = slot.readBytes16(numberOfReserves);
        emaReserves = new uint256[](numberOfReserves);
        for (uint256 i; i < numberOfReserves; ++i) {
            emaReserves[i] = byteReserves[i].pow_2ToUInt();
        }
    }

    function readInstantaneousReserves(
        address well,
        bytes memory data
    ) external view returns (uint256[] memory emaReserves) {
        (bytes16 alpha, uint256 capInterval, CapReservesParameters memory crp) =
            abi.decode(data, (bytes16, uint256, CapReservesParameters));
        bytes32 slot = _getSlotForAddress(well);
        uint256[] memory reserves = IWell(well).getReserves();
        (uint8 numberOfReserves, uint40 lastTimestamp, uint256[] memory lastReserves) = slot.readLastReserves();
        if (numberOfReserves == 0) {
            revert NotInitialized();
        }
        uint256 offset = _getSlotsOffset(numberOfReserves);
        assembly {
            slot := add(slot, offset)
        }
        bytes16[] memory lastEmaReserves = slot.readBytes16(numberOfReserves);
        emaReserves = new uint256[](numberOfReserves);
        uint256 deltaTimestamp = _getDeltaTimestamp(lastTimestamp);
        // If no time has passed, return last EMA reserves.
        if (deltaTimestamp == 0) {
            for (uint256 i; i < numberOfReserves; ++i) {
                emaReserves[i] = lastEmaReserves[i].pow_2ToUInt();
            }
            return emaReserves;
        }
        uint256 capExponent = calcCapExponent(deltaTimestamp, capInterval);
        lastReserves = _capReserves(well, lastReserves, reserves, capExponent, crp);
        bytes16 alphaN = alpha.powu(deltaTimestamp);
        for (uint256 i; i < numberOfReserves; ++i) {
            emaReserves[i] = lastReserves[i].fromUIntToLog2().mul((ABDKMathQuad.ONE.sub(alphaN))).add(
                lastEmaReserves[i].mul(alphaN)
            ).pow_2ToUInt();
        }
    }

    //////////////////// CUMULATIVE RESERVES ////////////////////

    /**
     * @notice Read the latest cumulative reserves of `well`.
     */
    function readLastCumulativeReserves(
        address well,
        bytes memory
    ) external view returns (bytes16[] memory cumulativeReserves) {
        bytes32 slot = _getSlotForAddress(well);
        uint8 numberOfReserves = slot.readNumberOfReserves();
        if (numberOfReserves == 0) {
            revert NotInitialized();
        }
        uint256 offset = _getSlotsOffset(numberOfReserves) << 1;
        assembly {
            slot := add(slot, offset)
        }
        cumulativeReserves = slot.readBytes16(numberOfReserves);
    }

    function readCumulativeReserves(
        address well,
        bytes memory data
    ) external view returns (bytes memory cumulativeReserves) {
        bytes16[] memory byteCumulativeReserves = _readCumulativeReserves(well, data);
        cumulativeReserves = abi.encode(byteCumulativeReserves);
    }

    function _readCumulativeReserves(
        address well,
        bytes memory data
    ) internal view returns (bytes16[] memory cumulativeReserves) {
        (, uint256 capInterval, CapReservesParameters memory crp) =
            abi.decode(data, (bytes16, uint256, CapReservesParameters));
        bytes32 slot = _getSlotForAddress(well);
        uint256[] memory reserves = IWell(well).getReserves();
        (uint8 numberOfReserves, uint40 lastTimestamp, uint256[] memory lastReserves) = slot.readLastReserves();
        if (numberOfReserves == 0) {
            revert NotInitialized();
        }
        uint256 offset = _getSlotsOffset(numberOfReserves) << 1;
        assembly {
            slot := add(slot, offset)
        }
        cumulativeReserves = slot.readBytes16(numberOfReserves);
        uint256 deltaTimestamp = _getDeltaTimestamp(lastTimestamp);
        // If no time has passed, return last cumulative reserves.
        if (deltaTimestamp == 0) {
            return cumulativeReserves;
        }
        bytes16 deltaTimestampBytes = deltaTimestamp.fromUInt();
        uint256 capExponent = calcCapExponent(deltaTimestamp, capInterval);
        lastReserves = _capReserves(well, lastReserves, reserves, capExponent, crp);
        // Currently, there is so support for overflow.
        for (uint256 i; i < cumulativeReserves.length; ++i) {
            cumulativeReserves[i] = cumulativeReserves[i].add(lastReserves[i].fromUIntToLog2().mul(deltaTimestampBytes));
        }
    }

    function readTwaReserves(
        address well,
        bytes calldata startCumulativeReserves,
        uint256 startTimestamp,
        bytes memory data
    ) public view returns (uint256[] memory twaReserves, bytes memory cumulativeReserves) {
        bytes16[] memory byteCumulativeReserves = _readCumulativeReserves(well, data);
        bytes16[] memory byteStartCumulativeReserves = abi.decode(startCumulativeReserves, (bytes16[]));
        twaReserves = new uint256[](byteCumulativeReserves.length);

        // Overflow is desired on `startTimestamp`, so SafeCast is not used.
        bytes16 deltaTimestamp = _getDeltaTimestamp(uint40(startTimestamp)).fromUInt();
        if (deltaTimestamp == bytes16(0)) {
            revert NoTimePassed();
        }
        for (uint256 i; i < byteCumulativeReserves.length; ++i) {
            // Currently, there is no support for overflow.
            twaReserves[i] =
                (byteCumulativeReserves[i].sub(byteStartCumulativeReserves[i])).div(deltaTimestamp).pow_2ToUInt();
        }
        cumulativeReserves = abi.encode(byteCumulativeReserves);
    }

    //////////////////// HELPERS ////////////////////

    /**
     * @dev Calculate the cap exponent for a given `deltaTimestamp` and `capInterval`.
     */
    function calcCapExponent(uint256 deltaTimestamp, uint256 capInterval) private pure returns (uint256 capExponent) {
        capExponent = ((deltaTimestamp - 1) / capInterval + 1);
    }

    /**
     * @dev Calculates the capped reserves given a rate limit and writes them into `reserves`.
     * Both reserves are coordinates of one point: the point on the Well Function's curve through `reserves`
     * (same LP token supply) at which the rate is `crv.rLimit`.
     *
     * The Well Function is asked to solve for each coordinate. If it cannot solve for both, the point is searched
     * for on the curve instead: see {_searchReservesAtRate}. One solve alone is not used. Stable2 starts each solve
     * from a lookup table indexed by the target price and stops within a fixed distance of that price. The price it
     * looks up for reserve `i`, the larger reserve, is the reciprocal of the one for reserve `j`, so the further the
     * rate is from 1 the larger that fixed distance is next to one step of the rate limit. Beyond its table Stable2
     * solves for reserve `i` only, up to 100 times further than one step of the limit and always to the same side,
     * and at a cost of millions of gas. A Pump built on that solve alone could be walked away from the Well by
     * updating it every second, and its update could be made to run out of gas while the Well went on.
     *
     * The reserve solved for first is the one whose price in the table is 1 or more (reserve `j` unless the limit
     * has crossed the peg since the last update): beyond the table it is this solve that fails, and it fails
     * cheaply. The other one is only made if the first succeeds, so its price is within the table too. Each solve
     * gets at most {MAX_SOLVE_GAS}.
     *
     * Returns false, leaving `reserves` unchanged, if the search fails too. A failure is not assumed to be an
     * overflow, and no placeholder value is ever written: a reserve that was never observed would enter the EMA and
     * cumulative reserves.
     */
    function calcReservesAtRatioSwap(
        IMultiFlowPumpWellFunction mfpWf,
        CapRatesVariables memory crv,
        uint256[] memory lastReserves,
        uint256[] memory reserves,
        uint256 i,
        uint256 j,
        bytes memory data
    ) private view returns (bool success) {
        uint256[] memory ratios = new uint256[](2);
        ratios[i] = crv.rLimit;
        (success, ratios[j]) = tryRatioPrecision(mfpWf, j, data);
        if (!success) return false;
        uint256[] memory capped = new uint256[](2);
        bool solved;
        {
            (uint256 first, uint256 second) = crv.rLimit >= ratios[j] ? (j, i) : (i, j);
            (solved, capped[first]) = tryCalcReserveAtRatioSwap(mfpWf, reserves, first, ratios, data);
            if (solved) (solved, capped[second]) = tryCalcReserveAtRatioSwap(mfpWf, reserves, second, ratios, data);
        }
        if (!solved) return _searchReservesAtRate(mfpWf, crv, lastReserves, reserves, i, j, data);
        // Use a minimum of 1 for reserve. Geometric means will be set to 0 if a reserve is 0.
        reserves[i] = Math.max(capped[i], 1);
        reserves[j] = Math.max(capped[j], 1);
        return true;
    }

    /**
     * @dev Calculates the capped reserves given a rate limit the Well Function cannot solve for, and writes them
     * into `reserves`. Returns `success = false`, and leaves `reserves` as they are, if it cannot.
     *
     * Stable2 only solves for rates inside its lookup table, but has an LP token supply, reserves and a rate far
     * outside it. Without this search every step that is limited would be refused there, so whoever moves the Well
     * out of the table, lets the Pump follow, and moves it back could keep the Pump out there by updating it.
     *
     * The search moves reserve `j` along the Well Function's curve through `reserves` (same LP token supply), between
     * `lastReserves` scaled to that supply, where the rate is the last rate, and `reserves`, where it is beyond the
     * limit. Each step tries the reserve at which the rate would be just inside the limit if, between the two points
     * calculated last, the logarithm of the rate changed in proportion to the logarithm of the reserve (as it does
     * everywhere on a constant product curve, and nearly so between any two points that are close). Every third
     * step, and whenever that reserve is not between the two ends, it tries their geometric mean instead, so the
     * interval keeps shrinking whatever the curve. After a point the Well Function could not calculate (Stable2 does
     * not converge on some exact reserves far from the peg) it tries one between that point and the last reserves,
     * chosen by the time, and moves neither end of the interval to the point that failed. It gives up after {MAX_FAILED_STEPS} such points,
     * because each costs {MAX_CALCULATION_GAS}. The next update tries other points.
     *
     * A point is only used if the Well Function calculated it and its rate, and if that rate is within the limit:
     * the Pump never moves further than the limit, and may stop short of it. The search ends once a point is within
     * an eighth of the step of the limit (so that updating the Pump more often does not slow it by more than that),
     * and within a thousandth of the rate unless a point could not be calculated.
     */
    function _searchReservesAtRate(
        IMultiFlowPumpWellFunction mfpWf,
        CapRatesVariables memory crv,
        uint256[] memory lastReserves,
        uint256[] memory reserves,
        uint256 i,
        uint256 j,
        bytes memory data
    ) private view returns (bool success) {
        SearchVariables memory sv;
        (success, sv.lpTokenSupply) = tryCalcLpTokenSupply(mfpWf, reserves, data);
        if (!success) return false;
        uint256 lastLpTokenSupply;
        (success, lastLpTokenSupply) = tryCalcLpTokenSupply(mfpWf, lastReserves, data);
        if (!success || lastLpTokenSupply == 0) return false;

        sv.increased = crv.r > crv.rLimit;
        // An eighth of the step for a small step, a thousandth of the rate for a large one.
        sv.eighth = _diff(crv.rLimit, crv.rLast) / 8;
        sv.tolerance = Math.min(sv.eighth, crv.rLimit / 1000);
        // The starting points are not used themselves: the first one need not be exact, the second one is not capped.
        sv.within = lastReserves[j].mulDivOrMax(sv.lpTokenSupply, lastLpTokenSupply);
        sv.beyond = reserves[j];
        // The geometric mean below must not overflow.
        if (sv.within > type(uint128).max || sv.beyond > type(uint128).max) return false;
        if (sv.within > 0 && sv.beyond > 0 && crv.rLast > 0 && crv.r > 0 && crv.rLimit > 0) {
            sv.interpolate = true;
            // Inside the limit by one to five eighths of the tolerance. By how much depends on the time, so that
            // the first point tried is not the same at every update: if Stable2 cannot calculate it, it could
            // not at the next update either.
            uint256 inside = sv.tolerance * (1 + uint256(keccak256(abi.encode(block.timestamp))) % 5) / 8;
            sv.target = (sv.increased ? crv.rLimit - inside : crv.rLimit + inside).fromUIntToLog2();
            (sv.x0, sv.r0) = (sv.within.fromUIntToLog2(), crv.rLast.fromUIntToLog2());
            (sv.x1, sv.r1) = (sv.beyond.fromUIntToLog2(), crv.r.fromUIntToLog2());
        }
        success = false;
        for (uint256 n; n < MAX_SEARCH_STEPS; ++n) {
            uint256 next;
            if (sv.retry != 0) {
                // Between the point that could not be calculated and the last reserves, a quarter to three
                // quarters of the way back. That far, because where Stable2 fails on every other point the search
                // needs a point within the limit before it meets the next one, and a first step that aimed too
                // far must not be followed by another that does. How far depends on the time, so that a Pump
                // updated at a constant interval with constant reserves is not refused the same points every time.
                next = _diff(sv.retry, sv.within) * (128 + uint256(keccak256(abi.encode(block.timestamp, n))) % 256)
                    / 512 + 1;
                next = sv.retry > sv.within ? sv.retry - next : sv.retry + next;
                sv.retry = 0;
            } else if (n % 3 != 2) {
                next = _interpolate(sv);
            }
            if (next <= Math.min(sv.within, sv.beyond) || next >= Math.max(sv.within, sv.beyond)) {
                next = Math.sqrt(sv.within * sv.beyond);
                if (next == 0 || next == sv.within || next == sv.beyond) break;
            }
            uint256 rate;
            (bool calculated, uint256 reserveI) =
                tryCalcReserve(mfpWf, _pair(i, reserves[i], next), i, sv.lpTokenSupply, data);
            if (calculated) (calculated, rate) = tryCalcRate(mfpWf, _pair(i, reserveI, next), i, j, data);
            if (calculated && rate > 0 && sv.interpolate) {
                (sv.x0, sv.r0) = (sv.x1, sv.r1);
                (sv.x1, sv.r1) = (next.fromUIntToLog2(), rate.fromUIntToLog2());
            }
            if (calculated && (sv.increased ? rate <= crv.rLimit : rate >= crv.rLimit)) {
                success = true;
                (sv.within, sv.reserveI) = (next, reserveI);
                // Close enough to the limit.
                if (_diff(crv.rLimit, rate) <= sv.tolerance) break;
            } else if (calculated) {
                sv.beyond = next;
            } else {
                // Each of these costs {MAX_CALCULATION_GAS}.
                if (++sv.failed == MAX_FAILED_STEPS) break;
                // Nothing is known about the rate at this point, so neither end moves to it.
                sv.retry = next;
                // The point beside it is good enough if it is within an eighth of the step.
                sv.tolerance = sv.eighth;
            }
        }
        if (success) {
            reserves[i] = Math.max(sv.reserveI, 1);
            reserves[j] = Math.max(sv.within, 1);
        }
    }

    /**
     * @dev The reserve `j` at which the rate would be `sv.target` if, between the two points calculated last, the
     * logarithm of the rate changed in proportion to the logarithm of the reserve. Returns 0 if there is none.
     * Never reverts.
     */
    function _interpolate(
        SearchVariables memory sv
    ) internal pure returns (uint256) {
        if (!sv.interpolate || sv.r0 == sv.r1) return 0;
        bytes16 x = sv.x1.add(sv.target.sub(sv.r1).mul(sv.x0.sub(sv.x1)).div(sv.r0.sub(sv.r1)));
        // Only the logarithm of a number from 1 to 2^128 is converted back.
        if (x.isNaN() || x.isInfinity() || x.sign() < 0 || x.cmp(LOG2_MAX) >= 0) return 0;
        return x.pow_2ToUInt();
    }

    /**
     * @dev Calculates the LP token supply of `reserves`. If that fails, tries again with the larger reserve lower by less
     * than a millionth, and leaves `reserves` at those values. If no try succeeds, `reserves` must not be used.
     *
     * Stable2 does not converge on some exact reserves (none near the peg, up to almost half of them where one reserve is
     * thousands of times the other), while it does on at least half of those around them. Without another try, a Pump
     * updated at a constant interval with constant reserves would calculate the same reserves, and hold, every time. The
     * offset therefore depends on the time, so that no reserves, however chosen, are refused at every update. It is
     * scattered because the reserves Stable2 does not converge on come in runs of up to a few dozen units.
     */
    function _tryCalcLpTokenSupplyNear(
        IMultiFlowPumpWellFunction mfpWf,
        uint256[] memory reserves,
        bytes memory data
    ) internal view returns (bool success, uint256 lpTokenSupply) {
        (success, lpTokenSupply) = tryCalcLpTokenSupply(mfpWf, reserves, data);
        if (success) return (success, lpTokenSupply);
        uint256 k = reserves[0] > reserves[1] ? 0 : 1;
        uint256 reserve = reserves[k];
        uint256 range = reserve / NUDGE_PRECISION;
        // Too small to be changed by so little.
        if (range == 0) return (false, 0);
        for (uint256 n; n < MAX_NUDGES && !success; ++n) {
            reserves[k] = reserve - 1 - uint256(keccak256(abi.encode(block.timestamp, n))) % range;
            (success, lpTokenSupply) = tryCalcLpTokenSupply(mfpWf, reserves, data);
        }
    }

    function _diff(uint256 a, uint256 b) private pure returns (uint256) {
        return a > b ? a - b : b - a;
    }

    /**
     * @dev Returns the reserves with `reserveI` at index `i` and `reserveJ` at the other index.
     */
    function _pair(uint256 i, uint256 reserveI, uint256 reserveJ) private pure returns (uint256[] memory reserves) {
        reserves = new uint256[](2);
        reserves[i] = reserveI;
        reserves[i == 0 ? 1 : 0] = reserveJ;
    }

    /**
     * @dev Returns `success = false` if `calcReserve` fails, for any reason, or needs more than {MAX_CALCULATION_GAS}.
     * The caller must not use `reserve` when `success` is false.
     */
    function tryCalcReserve(
        IMultiFlowPumpWellFunction wf,
        uint256[] memory reserves,
        uint256 k,
        uint256 lpTokenSupply,
        bytes memory data
    ) internal view returns (bool success, uint256 reserve) {
        try wf.calcReserve{gas: MAX_CALCULATION_GAS}(reserves, k, lpTokenSupply, data) returns (uint256 _reserve) {
            success = true;
            reserve = _reserve;
        } catch {}
    }

    /**
     * @dev Returns a copy of `reserves`, so that the returned capped reserves never alias the caller's array.
     */
    function _copyReserves(
        uint256[] memory reserves
    ) private pure returns (uint256[] memory copy) {
        copy = new uint256[](reserves.length);
        for (uint256 k; k < reserves.length; ++k) {
            copy[k] = reserves[k];
        }
    }

    /**
     * @dev Convert an `address` into a `bytes32` by zero padding the right 12 bytes.
     */
    function _getSlotForAddress(
        address addressValue
    ) internal pure returns (bytes32 _slot) {
        _slot = bytes32(bytes20(addressValue)); // Because right padded, no collision on adjacent
    }

    /**
     * @dev Get the slot number that contains the `n`th element of an array.
     * slots are seperated by 32 bytes to allow for future expansion of the Pump (i.e supporting Well with more than 3 tokens).
     */
    function _getSlotsOffset(
        uint256 numberOfReserves
    ) internal pure returns (uint256 _slotsOffset) {
        _slotsOffset = ((numberOfReserves - 1) / 2 + 1) << 5;
    }

    /**
     * @dev Get the delta between the current and provided timestamp as a `uint256`.
     */
    function _getDeltaTimestamp(
        uint40 lastTimestamp
    ) internal view returns (uint256 _deltaTimestamp) {
        return uint256(uint40(block.timestamp) - lastTimestamp);
    }

    /**
     * @dev Returns `success = false` if `calcReserveAtRatioSwap` fails, for any reason, or needs more than
     * {MAX_SOLVE_GAS}.
     * The caller must not use `reserve` when `success` is false.
     */
    function tryCalcReserveAtRatioSwap(
        IMultiFlowPumpWellFunction wf,
        uint256[] memory reserves,
        uint256 i,
        uint256[] memory ratios,
        bytes memory data
    ) internal view returns (bool success, uint256 reserve) {
        try wf.calcReserveAtRatioSwap{gas: MAX_SOLVE_GAS}(reserves, i, ratios, data) returns (uint256 _reserve) {
            success = true;
            reserve = _reserve;
        } catch {}
    }

    /**
     * @dev Returns `success = false` if `ratioPrecision` fails, for any reason.
     * The caller must not use `precision` when `success` is false.
     */
    function tryRatioPrecision(
        IMultiFlowPumpWellFunction wf,
        uint256 j,
        bytes memory data
    ) internal view returns (bool success, uint256 precision) {
        try wf.ratioPrecision(j, data) returns (uint256 _precision) {
            success = true;
            precision = _precision;
        } catch {}
    }

    /**
     * @dev Returns `success = false` if `calcLpTokenSupply` fails, for any reason, or needs more than
     * {MAX_CALCULATION_GAS}.
     * The caller must not use `lpTokenSupply` when `success` is false.
     */
    function tryCalcLpTokenSupply(
        IMultiFlowPumpWellFunction wf,
        uint256[] memory reserves,
        bytes memory data
    ) internal view returns (bool success, uint256 lpTokenSupply) {
        try wf.calcLpTokenSupply{gas: MAX_CALCULATION_GAS}(reserves, data) returns (uint256 _lpTokenSupply) {
            success = true;
            lpTokenSupply = _lpTokenSupply;
        } catch {}
    }

    /**
     * @dev Returns `success = false` if `calcRate` fails, for any reason, or needs more than {MAX_CALCULATION_GAS}.
     * The caller must not use `rate` when `success` is false.
     */
    function tryCalcRate(
        IMultiFlowPumpWellFunction wf,
        uint256[] memory reserves,
        uint256 i,
        uint256 j,
        bytes memory data
    ) internal view returns (bool success, uint256 rate) {
        try wf.calcRate{gas: MAX_CALCULATION_GAS}(reserves, i, j, data) returns (uint256 _rate) {
            success = true;
            rate = _rate;
        } catch {}
    }

    /**
     * @dev Returns `success = false` if `calcLPTokenUnderlying` fails, for any reason, or if it does not return one
     * amount for each reserve. The caller must not use `underlyingAmounts` when `success` is false.
     */
    function tryCalcLPTokenUnderlying(
        IMultiFlowPumpWellFunction wf,
        uint256 lpTokenAmount,
        uint256[] memory reserves,
        uint256 lpTokenSupply,
        bytes memory data
    ) internal view returns (bool success, uint256[] memory underlyingAmounts) {
        try wf.calcLPTokenUnderlying(lpTokenAmount, reserves, lpTokenSupply, data) returns (
            uint256[] memory _underlyingAmounts
        ) {
            success = _underlyingAmounts.length == reserves.length;
            underlyingAmounts = _underlyingAmounts;
        } catch {}
    }
}
