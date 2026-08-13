// SPDX-License-Identifier: MIT
pragma solidity 0.8.24;

import {Math} from "@openzeppelin/contracts/utils/math/Math.sol";
import {GlobalConfig} from "../src/core/GlobalConfig.sol";
import {YieldMath} from "../src/lib/YieldMath.sol";
import {CoreVaultFarming} from "./CoreVaultFarming.sol";

/// @title  CoreVaultFarmingReferral — 理财推荐分发 & 视图
/// @notice 覆盖 CoreVaultFarming 的 virtual _onClaimYield，实现理财推荐/团队奖励分发，并提供所有视图函数。
abstract contract CoreVaultFarmingReferral is CoreVaultFarming {

  // ── 理财推荐分发覆盖 ──

  function _onClaimYield(address user, uint256 yieldUsd, uint256 avgARate)
    internal override returns (uint256, uint256)
  {
    if (!isRegistered(user) || yieldUsd == 0) return (0, 0);
    uint256 totalRewards;
    uint256 overflowPoolUsd;
    address current = _refs[user].referrer;
    address aStaking_ = address(treasury.aStaking());
    uint8 maxDL;
    unchecked {
      for (uint16 d = 0; d < GlobalConfig.MAX_TEAM_DEPTH && current != address(0); d++) {
        if (d < GlobalConfig.MAX_REFERRAL_GEN && _refs[current].validDirectCount >= d + 1) {
          uint256 rate = YieldMath.directReferralRate(uint8(d));
          if (rate > 0) {
            uint256 rUsd = Math.mulDiv(yieldUsd, rate, GlobalConfig.RATE_PRECISION, Math.Rounding.Floor);
            totalRewards += rUsd;
            uint256 payout = _payoutReferral(current, rUsd, avgARate, aStaking_);
            overflowPoolUsd += rUsd - payout;
            _fvUsers[current].earnedDirect += payout;
            emit DirectRewardAccrued(current, user, rUsd, uint8(d + 1));
          }
        }
        _checkLevelUpStaking(current);
        uint8 myLv = _refs[current].teamLevel;
        if (myLv > maxDL) {
          uint256 diff = YieldMath.teamRate(myLv) - YieldMath.teamRate(maxDL);
          uint256 tUsd = Math.mulDiv(yieldUsd, diff, GlobalConfig.RATE_PRECISION, Math.Rounding.Floor);
          if (tUsd > 0) {
            totalRewards += tUsd;
            uint256 payout = _payoutReferral(current, tUsd, avgARate, aStaking_);
            overflowPoolUsd += tUsd - payout;
            _fvUsers[current].earnedTeam += payout;
            emit TeamRewardAccrued(current, user, tUsd, myLv);
          }
          maxDL = myLv;
        }
        current = _refs[current].referrer;
      }
    }
    return (totalRewards, overflowPoolUsd);
  }

  function _payoutReferral(address user, uint256 rewardUsd, uint256 avgARate, address aStaking_)
    internal returns (uint256 payoutUsd)
  {
    uint256 remaining = _remaining3xCap(user);
    if (remaining == 0) { _markExited(user); return 0; }
    payoutUsd = rewardUsd <= remaining ? rewardUsd : remaining;
    if (rewardUsd >= remaining) _markExited(user);
    if (payoutUsd > 0) {
      unchecked {
        uint256 payoutA = Math.mulDiv(payoutUsd, avgARate, 1e18, Math.Rounding.Floor);
        uint256 taxA = Math.mulDiv(payoutA, GlobalConfig.REFERRAL_TAX_BP, GlobalConfig.RATE_PRECISION, Math.Rounding.Floor);
        uint256 netA = payoutA - taxA;
        if (netA > 0) treasury.payoutReward(user, netA);
        if (taxA > 0 && aStaking_ != address(0)) {
          treasury.payoutReward(aStaking_, taxA);
          totalAPoolRewards += taxA;
        }
      }
    }
  }



  function _remaining3xCap(address user) private view returns (uint256) {
    FvUser storage fv = _fvUsers[user];
    uint256 len = fv.positions.length;
    if (len == 0) return 0;
    Position storage p = fv.positions[len - 1];
    if (p.flags & 1 != 0) return 0;
    unchecked {
      uint256 cap = p.principalUsd * GlobalConfig.MAX_MULTIPLIER;
      uint256 consumed = p.earnedUsd
        + (fv.earnedDirect - p.snapshotDirect)
        + (fv.earnedTeam - p.snapshotTeam);
      return cap > consumed ? cap - consumed : 0;
    }
  }

  // ── 理财视图函数 ──

  function getRefInfo(address user) external view returns (address referrer, uint8 teamLevel, uint8 validDirectCount, uint8 flags) {
    RefInfo storage r = _refs[user];
    return (r.referrer, r.teamLevel, r.validDirectCount, r.flags);
  }

  function positionCount(address user) external view returns (uint256) {
    return _fvUsers[user].positions.length;
  }

  function getDirectReferralAt(address u, uint256 i) external view returns (address) {
    return _directReferrals[u][i];
  }

  function getDirectReferralsCount(address u) external view returns (uint256) {
    return _directReferrals[u].length;
  }

  function getFarmingRaw(address u) external view returns (
    uint256 invested, uint256 team, uint256 direct, uint256 earnedD, uint256 earnedT
  ) {
    bytes32 s = keccak256(abi.encode(u, uint256(45)));
    assembly {
      invested := sload(add(s, 1))
      team     := sload(add(s, 3))
      direct   := sload(add(s, 4))
      earnedD  := sload(add(s, 5))
      earnedT  := sload(add(s, 6))
    }
  }

  function getPositionRaw(address u, uint256 pid) external view returns (
    uint256, uint256, uint256, uint256
  ) {
    if (pid >= _fvUsers[u].positions.length) return (0, 0, 0, 0);
    Position storage p = _fvUsers[u].positions[pid];
    return (p.principalUsd, p.earnedUsd, p.snapshotDirect, p.snapshotTeam);
  }

  function getPositionFlags(address u, uint256 pid) external view returns (uint8) {
    if (pid >= _fvUsers[u].positions.length) return 0;
    return _fvUsers[u].positions[pid].flags;
  }

  function totalFarmingEarned(address u) external view returns (uint256) {
    return _fvUsers[u].totalEarned;
  }

  // ── 有效等级 ──
  function getEffectiveLevel(address user) external view returns (uint8) {
    return _effectiveLevel(user);
  }

  // ── 理财用户扩展信息 ──
  function getFvUserMaxAndFlags(address u) external view returns (uint256 maxUsd, uint8 fvFlags) {
    FvUser storage fv = _fvUsers[u];
    return (fv.maxUsd, fv.flags);
  }

  // ── 直推汇总（分页） ──
  function getDirectReferralSummary(address user, uint256 offset, uint256 limit) external view returns (
    address[] memory refs,
    uint256[] memory farmingInvested,
    uint256[] memory farmingTeam,
    uint256[] memory stakingTeamA,
    uint256[] memory stakingTeamB
  ) {
    uint256 total = _directReferrals[user].length;
    if (offset >= total) {
      refs = new address[](0);
      farmingInvested = new uint256[](0);
      farmingTeam = new uint256[](0);
      stakingTeamA = new uint256[](0);
      stakingTeamB = new uint256[](0);
      return (refs, farmingInvested, farmingTeam, stakingTeamA, stakingTeamB);
    }
    uint256 end = offset + limit;
    if (end > total) end = total;
    uint256 n = end - offset;
    refs = new address[](n);
    farmingInvested = new uint256[](n);
    farmingTeam = new uint256[](n);
    stakingTeamA = new uint256[](n);
    stakingTeamB = new uint256[](n);
    for (uint256 i = 0; i < n; i++) {
      address r = _directReferrals[user][offset + i];
      refs[i] = r;
      farmingInvested[i] = _fvUsers[r].totalInvestedUsd;
      farmingTeam[i] = _fvUsers[r].totalTeamUsd;
      stakingTeamA[i] = _modA[r].teamUsd;
      stakingTeamB[i] = _modB[r].teamUsd;
    }
  }
}
