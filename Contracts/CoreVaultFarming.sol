// SPDX-License-Identifier: MIT
pragma solidity 0.8.24;

import {Math} from "@openzeppelin/contracts/utils/math/Math.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {SafeERC20} from "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";
import {OracleLib} from "../src/core/OracleLib.sol";
import {GlobalConfig} from "../src/core/GlobalConfig.sol";
import {YieldMath} from "../src/lib/YieldMath.sol";
import {ISwapEngine} from "../src/interfaces/IPancake.sol";
import {CoreVaultStaking} from "./CoreVaultStaking.sol";

/// @title  CoreVaultFarming — 理财核心（入金 / 领息 / 赎回）
/// @notice BNB 入金、领息、赎回主流程，推荐分发通过 virtual _onClaimYield 由子合约实现。
abstract contract CoreVaultFarming is CoreVaultStaking {

  /// @dev 空实现 virtual — 填充由 CoreVaultFarmingReferral 覆盖
  function _onClaimYield(address, uint256, uint256) internal virtual returns (uint256, uint256) { return (0, 0); }

  // ── 内部辅助 ──

  function _markExited(address user) internal {
    _fvUsers[user].flags |= 1;
    uint256 len = _fvUsers[user].positions.length;
    if (len > 0) {
      Position storage p = _fvUsers[user].positions[len - 1];
      if (p.flags & 1 == 0) p.flags |= 1;
    }
  }

  function _calcPendingYield(Position storage p, uint256 mcapUsd) private view returns (uint256) {
    if ((p.flags & 1) != 0 || block.timestamp <= p.lastRewardTime) return 0;
    unchecked {
      uint256 elapsed = block.timestamp - p.lastRewardTime;
      uint256 ratePerSec = YieldMath.apyPerSecond(mcapUsd, _tierUppers);
      uint256 interestUsd = YieldMath.calcInterest(p.principalUsd, ratePerSec, elapsed);
      uint256 maxEarnUsd = p.principalUsd * GlobalConfig.MAX_MULTIPLIER;
      if (p.earnedUsd >= maxEarnUsd) return 0;
      if (p.earnedUsd + interestUsd > maxEarnUsd) return maxEarnUsd - p.earnedUsd;
      return interestUsd;
    }
  }

  function _getMcapUsd() private view returns (uint256) {
    if (address(_oracle.aWbnbPair) == address(0)) return 0;
    uint256 w = OracleLib._selectWbnbPerUsd(_oracle);
    if (w == 0) return 0;
    (uint112 r0, uint112 r1,) = _oracle.aWbnbPair.getReserves();
    uint256 wr = _oracle.aWbnbPair.token0() == address(aToken) ? uint256(r1) : uint256(r0);
    return Math.mulDiv(wr, 1e18, w, Math.Rounding.Floor);
  }

  function _pendingYield(Position storage p) private returns (uint256) {
    OracleLib.updateWbnbTwap(_oracle);
    return _calcPendingYield(p, _getMcapUsd());
  }

  // ── 入金 ──

  function depositBNB(address referrer) external payable {
    _guardEnter();
    _requireValidReferrer(referrer);
    _depositBNBCore(msg.sender, msg.value, referrer);
    _guardExit();
  }

  function _depositBNBCore(address user, uint256 bnbAmount, address referrer) internal {
    if (bnbAmount < GlobalConfig.MIN_DEPOSIT_BNB || bnbAmount > GlobalConfig.MAX_DEPOSIT_BNB) revert CoreVault_InvalidAmount();
    (uint256 spotARate,,) = OracleLib.getAllPrices(_oracle);
    (, , uint256 avgWbnbPerUsd) = OracleLib.getAccountingPrices(_oracle);
    if (avgWbnbPerUsd == 0 || spotARate == 0) revert CoreVault_PriceUnavailable();
    uint256 usdAmount = Math.mulDiv(bnbAmount, 1e18, avgWbnbPerUsd, Math.Rounding.Floor);
    _register(user, referrer);
    FvUser storage fv = _fvUsers[user];
    bool wasExited = (fv.flags & 1) != 0;
    if (wasExited) fv.flags &= ~uint8(1);
    if (fv.positions.length > 0) {
      Position storage _last = fv.positions[fv.positions.length - 1];
      if (_last.flags & 1 == 0) revert CoreVault_ActivePositionExists(fv.positions.length - 1);
    }
    uint256 pid = fv.positions.length;
    fv.positions.push(Position({
      principalUsd: usdAmount,
      principalA: Math.mulDiv(usdAmount, spotARate, 1e18, Math.Rounding.Floor),
      earnedYield: 0, earnedUsd: 0,
      lastRewardTime: block.timestamp,
      depositTime: block.timestamp,
      flags: wasExited ? 2 : 0,
      redeemableUsd: 0,
      snapshotDirect: fv.earnedDirect,
      snapshotTeam: fv.earnedTeam
    }));
    unchecked { fv.totalInvestedUsd += usdAmount; }
    _onInvest(user, usdAmount);
    treasury.allocateDeposit{value: bnbAmount}(user, bnbAmount, 1500);
    emit BnbDeposited(user, bnbAmount, usdAmount, pid);
  }

  function _onInvest(address user, uint256 usdAmount) internal {
    if (!isRegistered(user) || usdAmount == 0) return;
    FvUser storage u = _fvUsers[user];
    uint256 prevMax = u.maxUsd;
    if (usdAmount <= prevMax) return;
    unchecked {
      uint256 delta = usdAmount - prevMax;
      u.maxUsd = usdAmount;
      bool isFirst = prevMax == 0;
      address _ref = _refs[user].referrer;
      if (_ref != address(0) && isFirst && usdAmount >= GlobalConfig.VALID_USER_MIN_USDT) {
        if (_markFirstInvest(user)) {
          if (_refs[_ref].validDirectCount < GlobalConfig.MAX_REFERRAL_GEN) _incValidDirects(_ref);
        }
      }
      address curr = _ref;
      for (uint16 d = 0; d < GlobalConfig.MAX_TEAM_DEPTH && curr != address(0); d++) {
        _fvUsers[curr].totalTeamUsd += delta;
        if (d == 0) _fvUsers[curr].totalDirectUsd += delta;
        _checkLevelUpStaking(curr);
        curr = _refs[curr].referrer;
      }
    }
  }

  // ── 领息 ──

  function claimYield(uint256 positionId) external {
    _guardEnter();
    _claimYieldCore(msg.sender, positionId);
    _guardExit();
  }

  function claimYieldActive() external {
    _guardEnter();
    _claimYieldCore(msg.sender, _findActivePosition(msg.sender));
    _guardExit();
  }

  function _findActivePosition(address user) internal view returns (uint256) {
    FvUser storage fv = _fvUsers[user];
    uint256 len = fv.positions.length;
    if (len == 0) revert CoreVault_NoActivePosition();
    uint256 lastIdx = len - 1;
    if (fv.positions[lastIdx].flags & 1 != 0) revert CoreVault_NoActivePosition();
    return lastIdx;
  }

  function _claimYieldCore(address user, uint256 positionId) internal {
    FvUser storage fv = _fvUsers[user];
    if (positionId >= fv.positions.length) revert CoreVault_InvalidAmount();
    Position storage p = fv.positions[positionId];
    if (p.flags & 1 != 0) revert CoreVault_InvalidAmount();
    if (block.timestamp - p.lastRewardTime < GlobalConfig.CLAIM_COOLDOWN) revert CoreVault_InvalidAmount();
    uint256 pendingUsd = _pendingYield(p);
    if (pendingUsd == 0) return;
    _processYieldPayout(user, positionId, fv, p, pendingUsd);
  }

  function _processYieldPayout(
    address user, uint256 positionId, FvUser storage fv, Position storage p, uint256 pendingUsd
  ) internal {
    uint256 totalEarnedUsd = p.earnedUsd + pendingUsd
      + (fv.earnedDirect - p.snapshotDirect)
      + (fv.earnedTeam - p.snapshotTeam);
    uint256 overflowUsd;
    if (totalEarnedUsd >= p.principalUsd * GlobalConfig.MAX_MULTIPLIER) {
      uint256 maxPayoutUsd = p.principalUsd * GlobalConfig.MAX_MULTIPLIER;
      uint256 referralDelta = (fv.earnedDirect - p.snapshotDirect) + (fv.earnedTeam - p.snapshotTeam);
      uint256 consumed = p.earnedUsd + referralDelta;
      uint256 cappedPending = consumed < maxPayoutUsd ? maxPayoutUsd - consumed : 0;
      overflowUsd = pendingUsd > cappedPending ? pendingUsd - cappedPending : 0;
      pendingUsd = cappedPending;
      p.flags |= 1;
      _markExited(user);
      emit PositionClosed(user, positionId, 1);
    }
    p.earnedUsd += pendingUsd;
    p.lastRewardTime = block.timestamp;
    (uint256 avgARate,,) = OracleLib.getAccountingPrices(_oracle);
    if (avgARate == 0) revert CoreVault_PriceUnavailable();
    uint256 payoutA = Math.mulDiv(pendingUsd, avgARate, 1e18, Math.Rounding.Floor);
    unchecked { p.earnedYield += payoutA; fv.totalEarned += payoutA; }
    (, uint256 overflowFromClaim) = _onClaimYield(user, pendingUsd, avgARate);
    overflowUsd += overflowFromClaim;
    uint256 fee = Math.mulDiv(payoutA, GlobalConfig.FEE_BP_TOTAL, GlobalConfig.RATE_PRECISION, Math.Rounding.Floor);
    uint256 toStakingPool = fee / 2;
    uint256 toFeewallet1 = fee - toStakingPool;
    uint256 net = payoutA - fee;
    if (net > 0) treasury.payoutReward(user, net);
    if (toStakingPool > 0 && swapEngine != address(0)) {
      treasury.payoutReward(swapEngine, toStakingPool);
      try ISwapEngine(swapEngine).swapAtoB() {} catch {}
    }
    if (toFeewallet1 > 0 && feewallet1 != address(0)) treasury.payoutReward(feewallet1, toFeewallet1);
    if (overflowUsd > 0 && address(treasury.aStaking()) != address(0)) {
      uint256 overflowA = Math.mulDiv(overflowUsd, avgARate, 1e18, Math.Rounding.Floor);
      treasury.payoutReward(treasury.aStaking(), overflowA);
      totalAPoolRewards += overflowA;
    }
    emit YieldClaimed(user, positionId, net);
  }

  // ── 赎回 ──

  function redeemPrincipal(uint256 positionId) external {
    _guardEnter();
    _redeemPrincipalCore(msg.sender, positionId);
    _guardExit();
  }

  function redeemPrincipalActive() external {
    _guardEnter();
    _redeemPrincipalCore(msg.sender, _findActivePosition(msg.sender));
    _guardExit();
  }

  function _redeemPrincipalCore(address user, uint256 positionId) internal {
    FvUser storage fv = _fvUsers[user];
    if (positionId >= fv.positions.length) revert CoreVault_InvalidAmount();
    Position storage p = fv.positions[positionId];
    if (p.flags & 1 != 0) revert CoreVault_InvalidAmount();
    if (p.flags & 2 != 0) revert CoreVault_InvalidAmount();
    if (block.timestamp < p.depositTime + GlobalConfig.LOCKUP_MIN) revert CoreVault_InvalidAmount();
    uint256 pendingUsd = _pendingYield(p);
    if (pendingUsd > 0) {
      _processYieldPayout(user, positionId, fv, p, pendingUsd);
      if (p.flags & 1 != 0) return;
    }
    p.lastRewardTime = block.timestamp;
    uint256 totalEarnedUsd;
    unchecked {
      totalEarnedUsd = p.earnedUsd
        + (fv.earnedDirect - p.snapshotDirect) + (fv.earnedTeam - p.snapshotTeam);
      if (totalEarnedUsd >= p.principalUsd * GlobalConfig.MAX_MULTIPLIER || p.earnedUsd >= p.principalUsd) {
        p.flags |= 1; _markExited(user);
        emit PositionClosed(user, positionId, 2);
        return;
      }
    }
    uint256 redeemableUsd = YieldMath.redeemablePrincipal(p.principalUsd, totalEarnedUsd);
    if (redeemableUsd == 0) { p.flags |= 2; return; }
    p.flags |= 1;
    p.redeemableUsd = redeemableUsd;
    (,, uint256 wbnbPerUsd) = OracleLib.getAccountingPrices(_oracle);
    if (wbnbPerUsd == 0) revert CoreVault_PriceUnavailable();
    uint256 bnbAmount = Math.mulDiv(redeemableUsd, wbnbPerUsd, 1e18, Math.Rounding.Floor);
    treasury.payoutBnb(user, bnbAmount);
    emit PrincipalRedeemed(user, positionId, redeemableUsd);
  }
}
