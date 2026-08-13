// SPDX-License-Identifier: MIT
pragma solidity 0.8.24;
import {Math} from "@openzeppelin/contracts/utils/math/Math.sol";

library YieldMath {
  uint256 internal constant SPD = 86400;
  uint256 internal constant RP = 1e4;
  uint8 internal constant TC = 12;

  function tR(uint8 i) internal pure returns (uint256 r) {
    assembly {
      switch i
      case 0  { r := 50 }    // 0.5%/d    lp<51万
      case 1  { r := 70 }    // 0.7%/d    51万≤lp<101万
      case 2  { r := 90 }    // 0.9%/d    101万≤lp<501万
      case 3  { r := 110 }   // 1.1%/d    501万≤lp<1001万
      case 4  { r := 120 }   // 1.2%/d    1001万≤lp<1501万
      case 5  { r := 130 }   // 1.3%/d    1501万≤lp<2001万
      case 6  { r := 140 }   // 1.4%/d    2001万≤lp<2501万
      case 7  { r := 150 }   // 1.5%/d    2501万≤lp<3000万
      case 8  { r := 170 }   // 1.7%/d    3000万≤lp<3501万
      case 9  { r := 190 }   // 1.9%/d    3501万≤lp<4001万
      case 10 { r := 210 }   // 2.1%/d    4001万≤lp<4501万
      case 11 { r := 230 }   // 2.3%/d    4501万≤lp<5001万
      default { r := 250 }   // 2.5%/d    lp≥5001万
    }
  }
  function tierRate(uint8 i) internal pure returns (uint256) { return tR(i); }

  function apySec(uint256 mcap) internal pure returns (uint256) {
    uint8 idx;
    if (mcap < 510_000 ether) { idx = 0; }          // < 51万
    else if (mcap < 1_010_000 ether) { idx = 1; }     // 51万~101万
    else if (mcap < 5_010_000 ether) { idx = 2; }   // 101万~501万
    else if (mcap < 10_010_000 ether) { idx = 3; }  // 501万~1001万
    else if (mcap < 15_010_000 ether) { idx = 4; }  // 1001万~1501万
    else if (mcap < 20_010_000 ether) { idx = 5; }  // 1501万~2001万
    else if (mcap < 25_010_000 ether) { idx = 6; }  // 2001万~2501万
    else if (mcap < 30_000_000 ether) { idx = 7; }  // 2501万~3000万
    else if (mcap < 35_010_000 ether) { idx = 8; }  // 3000万~3501万
    else if (mcap < 40_010_000 ether) { idx = 9; }  // 3501万~4001万
    else if (mcap < 45_010_000 ether) { idx = 10; } // 4001万~4501万
    else if (mcap < 50_010_000 ether) { idx = 11; } // 4501万~5001万
    else { idx = 12; }                               // >= 5001万
    return Math.mulDiv(tR(idx), 1e14, SPD, Math.Rounding.Floor);
  }
  function apyPerSecond(uint256 lpMarketCap) internal pure returns (uint256) { return apySec(lpMarketCap); }

  function apySec(uint256 mcap, uint256[] memory tierUppers) internal pure returns (uint256) {
    uint8 len = uint8(tierUppers.length);
    uint8 lo = 0;
    uint8 hi = len - 1;
    while (lo < hi) {
      uint8 mid = uint8((uint16(lo) + uint16(hi)) >> 1);
      if (mcap < tierUppers[mid]) {
        hi = mid;
      } else {
        lo = mid + 1;
      }
    }
    return Math.mulDiv(tR(lo), 1e14, SPD, Math.Rounding.Floor);
  }
  function apyPerSecond(uint256 lpMarketCap, uint256[] memory tierUppers) internal pure returns (uint256) {
    return apySec(lpMarketCap, tierUppers);
  }

  function calcInt(uint256 p, uint256 r1e18, uint256 dt) internal pure returns (uint256) {
    return Math.mulDiv(p, Math.mulDiv(r1e18, dt, 1, Math.Rounding.Floor), 1e18, Math.Rounding.Floor);
  }
  function calcInterest(uint256 principal, uint256 ratePerSec1e18, uint256 elapsed)
    internal pure returns (uint256) { return calcInt(principal, ratePerSec1e18, elapsed); }

  function dRefR(uint8 gen) internal pure returns (uint256 r) {
    if (gen >= 9) return 0;
    assembly { switch gen case 0 { r := 1000 } case 1 { r := 600 } default { r := 200 } }
  }
  function directReferralRate(uint8 generation) internal pure returns (uint256) { return dRefR(generation); }

  function tmR(uint8 lv) internal pure returns (uint256 r) {
    assembly {
      switch lv
      case 0 { r := 0 } case 1 { r := 1000 } case 2 { r := 2000 }
      case 3 { r := 3000 } case 4 { r := 4000 } case 5 { r := 4500 }
      case 6 { r := 5000 } case 7 { r := 5500 } case 8 { r := 6000 } case 9 { r := 7000 }
      default { r := 0 }
    }
  }
  function teamRate(uint8 level) internal pure returns (uint256) { return tmR(level); }

  function redeemP(uint256 inv, uint256 ear) internal pure returns (uint256) {
    if ((ear >> 128) != 0) return 0;
    uint256 d2 = ear << 1;
    return d2 >= inv ? 0 : inv - d2;
  }
  function redeemablePrincipal(uint256 invested, uint256 earned)
    internal pure returns (uint256) { return redeemP(invested, earned); }

  function is3x(uint256 inv, uint256 tot) internal pure returns (bool) {
    return tot >= Math.mulDiv(inv, 3, 1, Math.Rounding.Floor);
  }
  function isMaxOut(uint256 invested, uint256 totalEarned) internal pure returns (bool) {
    return is3x(invested, totalEarned);
  }
}
