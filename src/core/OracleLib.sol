// SPDX-License-Identifier: MIT
pragma solidity 0.8.24;
import {Math} from "@openzeppelin/contracts/utils/math/Math.sol";
import {IPancakePair} from "../interfaces/IPancake.sol";
import {GlobalConfig} from "./GlobalConfig.sol";

library OracleLib {
  struct BlockWindow {
    uint64 lastBlock;
    uint8  filled;
    uint256 sample0;
    uint256 sample1;
    uint256 sample2;
  }

  struct TimeWindow {
    uint32 lastTs;
    uint8  filled;
    uint256 sample0;
    uint256 sample1;
    uint256 sample2;
  }

  struct OracleState {
    uint256 price0CumulativeLast;
    uint256 price1CumulativeLast;
    uint32  twapLastUpdate;
    uint256 aTwapPerWbnb;
    uint256 bPrice0CumulativeLast;
    uint256 bPrice1CumulativeLast;
    uint32  bTwapLastUpdate;
    uint256 bTwapPerWbnb;
    uint256 wbnbPrice0CumulativeLast;
    uint256 wbnbPrice1CumulativeLast;
    uint32  wbnbTwapLastUpdate;
    uint256 wbnbTwapPerUsd;
    BlockWindow aAvgWindow;
    BlockWindow bAvgWindow;
    TimeWindow  wbnbAvgWindow;
    uint256 aPerUsd;
    uint256 wbnbPerUsd;
    uint256 bPerUsd;
    IPancakePair aWbnbPair;
    IPancakePair wbnbUsdtPair;
    IPancakePair bWbnbPair;
    address aToken;
    address bToken;
    address wbnb;
  }

  uint256 internal constant MAX_DEVIATION_BP = 1000;
  uint256 internal constant AVG_WINDOW_SIZE = 3;
  uint32 internal constant WBNB_SNAPSHOT_INTERVAL = 3 minutes;

  function getAPerUsd(OracleState storage s) internal returns (uint256) {
    if (s.aPerUsd > 0) return s.aPerUsd;
    updateATwap(s);
    updateWbnbTwap(s);
    return _calcAPerUsd(s);
  }

  function getAPerUsdView(OracleState storage s) internal view returns (uint256) {
    if (s.aPerUsd > 0) return s.aPerUsd;
    return _calcAPerUsd(s);
  }

  function getBPerUsd(OracleState storage s) internal returns (uint256) {
    if (s.bPerUsd > 0) return s.bPerUsd;
    updateBTwap(s);
    updateWbnbTwap(s);
    return _calcBPerUsd(s);
  }

  function getBPerUsdView(OracleState storage s) internal view returns (uint256) {
    if (s.bPerUsd > 0) return s.bPerUsd;
    return _calcBPerUsd(s);
  }

  function getWbnbPerUsd(OracleState storage s) internal returns (uint256) {
    if (s.wbnbPerUsd > 0) return s.wbnbPerUsd;
    updateWbnbTwap(s);
    return _selectWbnbPerUsd(s);
  }

  function getWbnbPerUsdView(OracleState storage s) internal view returns (uint256) {
    if (s.wbnbPerUsd > 0) return s.wbnbPerUsd;
    return _selectWbnbPerUsd(s);
  }

  function getAccountingPrices(OracleState storage s) internal returns (uint256 aPerUsd, uint256 bPerUsd, uint256 wbnbPerUsd) {
    if (s.aPerUsd > 0) aPerUsd = s.aPerUsd;
    if (s.bPerUsd > 0) bPerUsd = s.bPerUsd;
    if (s.wbnbPerUsd > 0) wbnbPerUsd = s.wbnbPerUsd;

    _updateAccountingSnapshots(s);

    uint256 avgW = wbnbPerUsd > 0 ? wbnbPerUsd : _avgWbnbPerUsdView(s);
    wbnbPerUsd = avgW;
    if (aPerUsd == 0) {
      uint256 avgA = _avgAPerWbnbView(s);
      aPerUsd = (avgA == 0 || avgW == 0) ? 0 : Math.mulDiv(avgA, avgW, 1e18, Math.Rounding.Floor);
    }
    if (bPerUsd == 0) {
      uint256 avgB = _avgBPerWbnbView(s);
      bPerUsd = (avgB == 0 || avgW == 0) ? 0 : Math.mulDiv(avgB, avgW, 1e18, Math.Rounding.Floor);
    }
  }

  function getAccountingPricesView(OracleState storage s) internal view returns (uint256 aPerUsd, uint256 bPerUsd, uint256 wbnbPerUsd) {
    if (s.aPerUsd > 0) aPerUsd = s.aPerUsd;
    if (s.bPerUsd > 0) bPerUsd = s.bPerUsd;
    if (s.wbnbPerUsd > 0) wbnbPerUsd = s.wbnbPerUsd;

    uint256 avgW = wbnbPerUsd > 0 ? wbnbPerUsd : _avgWbnbPerUsdView(s);
    wbnbPerUsd = avgW;
    if (aPerUsd == 0) {
      uint256 avgA = _avgAPerWbnbView(s);
      aPerUsd = (avgA == 0 || avgW == 0) ? 0 : Math.mulDiv(avgA, avgW, 1e18, Math.Rounding.Floor);
    }
    if (bPerUsd == 0) {
      uint256 avgB = _avgBPerWbnbView(s);
      bPerUsd = (avgB == 0 || avgW == 0) ? 0 : Math.mulDiv(avgB, avgW, 1e18, Math.Rounding.Floor);
    }
  }

  function getSwapPricesView(OracleState storage s) internal view returns (uint256 aPerUsd, uint256 bPerUsd, uint256 wbnbPerUsd) {
    if (s.aPerUsd > 0) aPerUsd = s.aPerUsd;
    if (s.bPerUsd > 0) bPerUsd = s.bPerUsd;
    if (s.wbnbPerUsd > 0) wbnbPerUsd = s.wbnbPerUsd;

    uint256 w = wbnbPerUsd > 0 ? wbnbPerUsd : _selectWbnbPerUsd(s);
    wbnbPerUsd = w;
    if (aPerUsd == 0) {
      uint256 aPerWbnb = _pickAPerWbnb(s);
      aPerUsd = (aPerWbnb == 0 || w == 0) ? 0 : Math.mulDiv(aPerWbnb, w, 1e18, Math.Rounding.Floor);
    }
    if (bPerUsd == 0) {
      uint256 bPerWbnb = _pickBPerWbnb(s);
      bPerUsd = (bPerWbnb == 0 || w == 0) ? 0 : Math.mulDiv(bPerWbnb, w, 1e18, Math.Rounding.Floor);
    }
  }

  function updateATwap(OracleState storage s) internal {
    if (address(s.aWbnbPair) == address(0)) return;
    uint32 blockTs = uint32(block.timestamp % 2**32);
    uint256 p0 = s.aWbnbPair.price0CumulativeLast();
    uint256 p1 = s.aWbnbPair.price1CumulativeLast();
    if (s.twapLastUpdate == 0) {
      s.price0CumulativeLast = p0;
      s.price1CumulativeLast = p1;
      s.twapLastUpdate = blockTs;
      return;
    }
    uint32 elapsed = blockTs - s.twapLastUpdate;
    if (elapsed < GlobalConfig.TWAP_PERIOD) return;
    address t0 = s.aWbnbPair.token0();
    uint256 delta;
    unchecked { delta = t0 == s.aToken ? (p1 - s.price1CumulativeLast) / elapsed : (p0 - s.price0CumulativeLast) / elapsed; }
    s.aTwapPerWbnb = Math.mulDiv(delta, 1e18, GlobalConfig.UQ112, Math.Rounding.Floor);
    s.price0CumulativeLast = p0;
    s.price1CumulativeLast = p1;
    s.twapLastUpdate = blockTs;
  }

  function updateBTwap(OracleState storage s) internal {
    if (address(s.bWbnbPair) == address(0)) return;
    uint32 blockTs = uint32(block.timestamp % 2**32);
    uint256 p0 = s.bWbnbPair.price0CumulativeLast();
    uint256 p1 = s.bWbnbPair.price1CumulativeLast();
    if (s.bTwapLastUpdate == 0) {
      s.bPrice0CumulativeLast = p0;
      s.bPrice1CumulativeLast = p1;
      s.bTwapLastUpdate = blockTs;
      return;
    }
    uint32 elapsed = blockTs - s.bTwapLastUpdate;
    if (elapsed < GlobalConfig.TWAP_PERIOD) return;
    address t0 = s.bWbnbPair.token0();
    uint256 delta;
    unchecked { delta = t0 == s.bToken ? (p1 - s.bPrice1CumulativeLast) / elapsed : (p0 - s.bPrice0CumulativeLast) / elapsed; }
    s.bTwapPerWbnb = Math.mulDiv(delta, 1e18, GlobalConfig.UQ112, Math.Rounding.Floor);
    s.bPrice0CumulativeLast = p0;
    s.bPrice1CumulativeLast = p1;
    s.bTwapLastUpdate = blockTs;
  }

  function updateWbnbTwap(OracleState storage s) internal {
    if (address(s.wbnbUsdtPair) == address(0)) return;
    uint32 blockTs = uint32(block.timestamp % 2**32);
    uint256 p0 = s.wbnbUsdtPair.price0CumulativeLast();
    uint256 p1 = s.wbnbUsdtPair.price1CumulativeLast();
    if (s.wbnbTwapLastUpdate == 0) {
      s.wbnbPrice0CumulativeLast = p0;
      s.wbnbPrice1CumulativeLast = p1;
      s.wbnbTwapLastUpdate = blockTs;
      return;
    }
    uint32 elapsed = blockTs - s.wbnbTwapLastUpdate;
    if (elapsed < GlobalConfig.TWAP_PERIOD) return;
    address wbnb_ = s.wbnb;
    if (wbnb_ == address(0)) return;
    address t0 = s.wbnbUsdtPair.token0();
    uint256 delta;
    unchecked { delta = t0 == wbnb_ ? (p1 - s.wbnbPrice1CumulativeLast) / elapsed : (p0 - s.wbnbPrice0CumulativeLast) / elapsed; }
    s.wbnbTwapPerUsd = Math.mulDiv(delta, 1e18, GlobalConfig.UQ112, Math.Rounding.Floor);
    s.wbnbPrice0CumulativeLast = p0;
    s.wbnbPrice1CumulativeLast = p1;
    s.wbnbTwapLastUpdate = blockTs;
  }

  function spotAPerWbnb(OracleState storage s) internal view returns (uint256) {
    if (address(s.aWbnbPair) == address(0)) return 0;
    (uint112 r0, uint112 r1,) = s.aWbnbPair.getReserves();
    if (r0 == 0 || r1 == 0) return 0;
    return s.aWbnbPair.token0() == s.aToken
      ? Math.mulDiv(uint256(r0), 1e18, uint256(r1), Math.Rounding.Floor)
      : Math.mulDiv(uint256(r1), 1e18, uint256(r0), Math.Rounding.Floor);
  }

  function spotBPerWbnb(OracleState storage s) internal view returns (uint256) {
    if (address(s.bWbnbPair) == address(0)) return 0;
    (uint112 r0, uint112 r1,) = s.bWbnbPair.getReserves();
    if (r0 == 0 || r1 == 0) return 0;
    return s.bWbnbPair.token0() == s.bToken
      ? Math.mulDiv(uint256(r0), 1e18, uint256(r1), Math.Rounding.Floor)
      : Math.mulDiv(uint256(r1), 1e18, uint256(r0), Math.Rounding.Floor);
  }

  function spotWbnbPerUsd(OracleState storage s) internal view returns (uint256) {
    if (address(s.wbnbUsdtPair) == address(0)) return 0;
    (uint112 r0, uint112 r1,) = s.wbnbUsdtPair.getReserves();
    if (r0 == 0 || r1 == 0) return 0;
    address wbnb_ = s.wbnb;
    if (wbnb_ == address(0)) return 0;
    return s.wbnbUsdtPair.token0() == wbnb_
      ? Math.mulDiv(uint256(r0), 1e18, uint256(r1), Math.Rounding.Floor)
      : Math.mulDiv(uint256(r1), 1e18, uint256(r0), Math.Rounding.Floor);
  }

  function getTwapAPerWbnb(OracleState storage s) internal view returns (uint256) { return s.aTwapPerWbnb; }
  function getTwapBPerWbnb(OracleState storage s) internal view returns (uint256) { return s.bTwapPerWbnb; }
  function getTwapWbnbPerUsd(OracleState storage s) internal view returns (uint256) { return s.wbnbTwapPerUsd; }

  function _selectPrice(uint256 spot, uint256 twap) private pure returns (uint256) {
    if (twap == 0) return spot;
    uint256 diff = spot > twap ? spot - twap : twap - spot;
    return diff * 10000 > twap * MAX_DEVIATION_BP ? twap : spot;
  }

  function _pushBlockSample(BlockWindow storage w, uint256 sample) private {
    if (sample == 0 || block.number == w.lastBlock) return;
    w.lastBlock = uint64(block.number);
    w.sample0 = w.sample1;
    w.sample1 = w.sample2;
    w.sample2 = sample;
    if (w.filled < AVG_WINDOW_SIZE) w.filled++;
  }

  function _pushTimeSample(TimeWindow storage w, uint256 sample) private {
    if (sample == 0) return;
    uint32 blockTs = uint32(block.timestamp % 2**32);
    if (w.lastTs != 0 && blockTs - w.lastTs < WBNB_SNAPSHOT_INTERVAL) return;
    w.lastTs = blockTs;
    w.sample0 = w.sample1;
    w.sample1 = w.sample2;
    w.sample2 = sample;
    if (w.filled < AVG_WINDOW_SIZE) w.filled++;
  }

  function _avgBlockWindow(BlockWindow storage w, uint256 fallbackSpot) private view returns (uint256) {
    if (w.filled == 0) return fallbackSpot;
    return (w.sample0 + w.sample1 + w.sample2) / w.filled;
  }

  function _avgTimeWindow(TimeWindow storage w, uint256 fallbackSpot) private view returns (uint256) {
    if (w.filled == 0) return fallbackSpot;
    return (w.sample0 + w.sample1 + w.sample2) / w.filled;
  }

  function _updateAccountingSnapshots(OracleState storage s) private {
    _pushBlockSample(s.aAvgWindow, spotAPerWbnb(s));
    _pushBlockSample(s.bAvgWindow, spotBPerWbnb(s));
    _pushTimeSample(s.wbnbAvgWindow, spotWbnbPerUsd(s));
  }

  function _avgAPerWbnbView(OracleState storage s) private view returns (uint256) {
    return _avgBlockWindow(s.aAvgWindow, spotAPerWbnb(s));
  }

  function _avgBPerWbnbView(OracleState storage s) private view returns (uint256) {
    return _avgBlockWindow(s.bAvgWindow, spotBPerWbnb(s));
  }

  function _avgWbnbPerUsdView(OracleState storage s) private view returns (uint256) {
    return _avgTimeWindow(s.wbnbAvgWindow, spotWbnbPerUsd(s));
  }

  function _pickAPerWbnb(OracleState storage s) private view returns (uint256) {
    uint256 spot = spotAPerWbnb(s);
    if (spot == 0) return 0;
    uint256 twap = getTwapAPerWbnb(s);
    return _selectPrice(spot, twap);
  }

  function _pickBPerWbnb(OracleState storage s) private view returns (uint256) {
    uint256 spot = spotBPerWbnb(s);
    if (spot == 0) return 0;
    uint256 twap = getTwapBPerWbnb(s);
    return _selectPrice(spot, twap);
  }

  function _selectWbnbPerUsd(OracleState storage s) internal view returns (uint256) {
    uint256 spot = spotWbnbPerUsd(s);
    if (spot == 0) return 0;
    uint256 twap = getTwapWbnbPerUsd(s);
    return _selectPrice(spot, twap);
  }

  function _calcAPerUsd(OracleState storage s) private view returns (uint256) {
    uint256 w = _selectWbnbPerUsd(s);
    if (w == 0) return 0;
    uint256 aPerWbnb = _pickAPerWbnb(s);
    return aPerWbnb == 0 ? 0 : Math.mulDiv(aPerWbnb, w, 1e18, Math.Rounding.Floor);
  }

  function _calcBPerUsd(OracleState storage s) private view returns (uint256) {
    uint256 w = _selectWbnbPerUsd(s);
    if (w == 0) return 0;
    uint256 bPerWbnb = _pickBPerWbnb(s);
    return bPerWbnb == 0 ? 0 : Math.mulDiv(bPerWbnb, w, 1e18, Math.Rounding.Floor);
  }

  function getAllPrices(OracleState storage s) internal returns (uint256 aPerUsd, uint256 bPerUsd, uint256 wbnbPerUsd) {
    bool needA;
    bool needB;
    bool needW;

    if (s.aPerUsd == 0) needA = true;
    else aPerUsd = s.aPerUsd;

    if (s.bPerUsd == 0) needB = true;
    else bPerUsd = s.bPerUsd;

    if (s.wbnbPerUsd == 0) needW = true;
    else wbnbPerUsd = s.wbnbPerUsd;

    if (needA || needB || needW) {
      if (needA) updateATwap(s);
      if (needB) updateBTwap(s);
      if (needW) updateWbnbTwap(s);

      uint256 w = wbnbPerUsd;
      if (needW) { w = _selectWbnbPerUsd(s); wbnbPerUsd = w; }
      else if (w == 0) w = _selectWbnbPerUsd(s);

      if (needA) {
        uint256 aPerWbnb = _pickAPerWbnb(s);
        aPerUsd = (aPerWbnb == 0 || w == 0) ? 0 : Math.mulDiv(aPerWbnb, w, 1e18, Math.Rounding.Floor);
      }
      if (needB) {
        uint256 bPerWbnb = _pickBPerWbnb(s);
        bPerUsd = (bPerWbnb == 0 || w == 0) ? 0 : Math.mulDiv(bPerWbnb, w, 1e18, Math.Rounding.Floor);
      }
    }
  }
}
