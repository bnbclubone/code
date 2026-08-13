// SPDX-License-Identifier: MIT
pragma solidity 0.8.24;

import {Math} from "@openzeppelin/contracts/utils/math/Math.sol";
import {GlobalConfig} from "../src/core/GlobalConfig.sol";
import {YieldMath} from "../src/lib/YieldMath.sol";
import {CoreVaultAdmin} from "./CoreVaultAdmin.sol";

/// @title  CoreVaultReferral — 推荐 & 团队系统
/// @notice 包含推荐注册验证、团队业绩追踪、等级晋升、质押推荐奖励分发。
abstract contract CoreVaultReferral is CoreVaultAdmin {

  // ════════════════════════════════════════════════════════════
  //  质押业绩追踪（写入 _modA / _modB）
  // ════════════════════════════════════════════════════════════

  function _updateTeamPerf(address user, uint256 usdAmount, TokenType t) internal {
    if (!isRegistered(user) || usdAmount == 0) return;
    mapping(address => ModValues) storage mods = (t == TokenType.A) ? _modA : _modB;
    ModValues storage m = mods[user];
    if (usdAmount <= m.maxUsd) return;
    unchecked {
      uint256 delta = usdAmount - m.maxUsd;
      m.maxUsd = usdAmount;
      bool isFirst = m.maxUsd == usdAmount && usdAmount == delta;
      address _ref = _refs[user].referrer;
      if (_ref != address(0) && isFirst && usdAmount >= GlobalConfig.VALID_USER_MIN_USDT) {
        if (_markFirstInvest(user)) {
          if (_refs[_ref].validDirectCount < GlobalConfig.MAX_REFERRAL_GEN) _incValidDirects(_ref);
        }
      }
      address curr = _ref;
      for (uint16 d = 0; d < GlobalConfig.MAX_TEAM_DEPTH && curr != address(0); d++) {
        ModValues storage cm = mods[curr];
        cm.teamUsd += delta;
        if (d == 0) cm.directUsd += delta;
        _checkLevelUpStaking(curr);
        curr = _refs[curr].referrer;
      }
    }
  }

  function _checkLevelUpStaking(address user) internal {
    uint8 curLv = _refs[user].teamLevel;
    if (curLv >= 9) return;
    uint8 nl = _effectiveLevel(user);
    if (nl > curLv) _syncLevel(user, nl);
  }

  // ════════════════════════════════════════════════════════════
  //  质押奖励分发（推荐 / 团队级差）
  // ════════════════════════════════════════════════════════════

  function _distributeStakingRewards(address user, uint256 reward, TokenType t) internal {
    if (!isRegistered(user)) return;
    uint256 taxTotal = _distributeStakingLoop(user, reward, t);
    if (taxTotal > 0) {
      if (t == TokenType.A) totalAPoolRewards += taxTotal;
      else totalBPoolRewards += taxTotal;
    }
  }

  function _distributeStakingLoop(address user, uint256 reward, TokenType t)
    internal returns (uint256 taxTotal)
  {
    uint256 dirRem = Math.mulDiv(reward, 3000, GlobalConfig.RATE_PRECISION, Math.Rounding.Floor);
    uint256 teamPool = Math.mulDiv(reward, 7000, GlobalConfig.RATE_PRECISION, Math.Rounding.Floor);
    uint256 teamRem = teamPool;
    address current = _refs[user].referrer;
    uint8 maxDL;
    unchecked {
      for (uint16 d = 0; d < GlobalConfig.MAX_TEAM_DEPTH && current != address(0) && (dirRem > 0 || teamRem > 0); d++) {
        address upline = current;
        {
          if (d < GlobalConfig.MAX_REFERRAL_GEN && dirRem > 0 && _refs[upline].validDirectCount >= d + 1) {
            uint256 rate = YieldMath.directReferralRate(uint8(d));
            if (rate > 0) {
              uint256 rA = Math.mulDiv(reward, rate, GlobalConfig.RATE_PRECISION, Math.Rounding.Floor);
              if (rA > dirRem) rA = dirRem;
              uint256 net = Math.mulDiv(rA, GlobalConfig.REFERRAL_NET_BP, GlobalConfig.RATE_PRECISION, Math.Rounding.Floor);
              _payoutStaking(upline, net, t);
              _modEarnedDirect[upline] += net;
              taxTotal += rA - net;
              emit DirectRewardAccrued(upline, user, rA, uint8(d + 1));
              dirRem -= rA;
            }
          }
        }
        {
          uint8 myLv = _refs[upline].teamLevel;
          if (myLv > maxDL) {
            uint256 diff = YieldMath.teamRate(myLv) - YieldMath.teamRate(maxDL);
            uint256 tA = Math.mulDiv(teamPool, diff, 7000, Math.Rounding.Floor);
            if (tA > teamRem) tA = teamRem;
            if (tA > 0) {
              uint256 net = Math.mulDiv(tA, GlobalConfig.REFERRAL_NET_BP, GlobalConfig.RATE_PRECISION, Math.Rounding.Floor);
              _payoutStaking(upline, net, t);
              _modEarnedTeam[upline] += net;
              emit TeamRewardAccrued(upline, user, tA, myLv);
              teamRem -= tA;
              taxTotal += tA - net;
            }
            maxDL = myLv;
          }
        }
        current = _refs[upline].referrer;
      }
    }
  }
}
