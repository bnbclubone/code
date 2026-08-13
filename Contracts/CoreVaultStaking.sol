// SPDX-License-Identifier: MIT
pragma solidity 0.8.24;

import {Math} from "@openzeppelin/contracts/utils/math/Math.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {SafeERC20} from "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";
import {OracleLib} from "../src/core/OracleLib.sol";
import {GlobalConfig} from "../src/core/GlobalConfig.sol";
import {CoreVaultReferral} from "./CoreVaultReferral.sol";

/// @title  CoreVaultStaking — 质押核心逻辑
/// @notice stakeA/stakeB 入口、质押周期管理、收益计算、解锁、质押相关视图函数
abstract contract CoreVaultStaking is CoreVaultReferral {
  using SafeERC20 for IERC20;

  // ════════════════════════════════════════════════════════════
  //  质押核心
  // ════════════════════════════════════════════════════════════

  function _stakeCore(address user, uint256 amount, address referrer, TokenType t) internal {
    StakeState storage s = (t == TokenType.A) ? _aStakes[user] : _bStakes[user];
    if (t == TokenType.A) {
      if (amount < GlobalConfig.MIN_STAKE_A || amount > GlobalConfig.MAX_STAKE_A) revert CoreVault_InvalidAmount();
    } else {
      if (amount < GlobalConfig.MIN_STAKE_B || amount > GlobalConfig.MAX_STAKE_B) revert CoreVault_InvalidAmount();
    }
    bool hasActive = (s.active.flags & 1) != 0;
    if (hasActive) {
      if (block.timestamp < s.active.endTime) revert CoreVault_InvalidAmount();
      if (amount < s.active.principal) revert CoreVault_InvalidAmount();
    }
    (uint256 spotARate, uint256 spotBRate,) = OracleLib.getAllPrices(_oracle);
    (uint256 avgARate, uint256 avgBRate,) = OracleLib.getAccountingPrices(_oracle);
    if (spotARate == 0 || spotBRate == 0) revert CoreVault_PriceUnavailable();
    _register(user, referrer);
    uint256 perfRate = (t == TokenType.A) ? avgARate : avgBRate;
    if (perfRate == 0) revert CoreVault_PriceUnavailable();
    unchecked {
      uint256 usdVal = Math.mulDiv(amount, 1e18, perfRate, Math.Rounding.Floor);
      if (t == TokenType.A) _totalPoolA += usdVal; else _totalPoolB += usdVal;
      _updateTeamPerf(user, usdVal, t);
    }
    bool hasReady = false;
    if (hasActive) {
      if ((s.ready.flags & 1) != 0) _unlockReady(user, s, t);
      s.ready = s.active; s.active.flags = 0; hasReady = true;
    }
    s.active = Order({principal: amount, startTime: block.timestamp, endTime: block.timestamp + GlobalConfig.CYCLE, flags: 1});
    emit Staked(user, amount, block.timestamp + GlobalConfig.CYCLE, t);
    if (hasReady) _unlockReady(user, s, t);
  }

  function _calcReward(uint256 principal, uint256 end) private view returns (uint256) {
    if (block.timestamp < end) return 0;
    return Math.mulDiv(principal, GlobalConfig.FIXED_RATE_BP, 100000, Math.Rounding.Floor);
  }

  function _unlockReady(address user, StakeState storage s, TokenType t) internal {
    Order memory r = s.ready;
    if (block.timestamp < r.endTime) revert CoreVault_InvalidAmount();
    uint256 reward = _calcReward(r.principal, r.endTime);
    uint256 total = r.principal + reward;
    s.totalEarned += reward;
    (uint256 avgARate, uint256 avgBRate,) = OracleLib.getAccountingPrices(_oracle);
    unchecked {
      uint256 poolUsd = Math.mulDiv(r.principal, 1e18,
        t == TokenType.A ? avgARate : avgBRate, Math.Rounding.Floor);
      if (t == TokenType.A) {
        if (poolUsd < _totalPoolA) _totalPoolA -= poolUsd; else _totalPoolA = 0;
      } else {
        if (poolUsd < _totalPoolB) _totalPoolB -= poolUsd; else _totalPoolB = 0;
      }
    }
    delete s.ready;
    emit Unlocked(user, r.principal, reward, t);
    _payoutStaking(user, total, t);
    if (reward > 0) _distributeStakingRewards(user, reward, t);
  }

  // ════════════════════════════════════════════════════════════
  //  质押外部入口
  // ════════════════════════════════════════════════════════════

  function stakeA(uint256 amount) external {
    _guardEnter();
    if (amount < GlobalConfig.MIN_STAKE_A || amount > GlobalConfig.MAX_STAKE_A) revert CoreVault_InvalidAmount();
    (uint256 aPrice, uint256 bPrice) = _getSpotStakePrices();
    uint256 fee = Math.mulDiv(amount, GlobalConfig.STAKE_B_FEE_BP, GlobalConfig.RATE_PRECISION, Math.Rounding.Floor);
    fee = Math.mulDiv(fee, bPrice, aPrice, Math.Rounding.Floor);
    IERC20(address(aToken)).safeTransferFrom(msg.sender, address(this), amount);
    IERC20(address(bToken)).safeTransferFrom(msg.sender, address(this), fee);
    _stakeCore(msg.sender, amount, _refs[msg.sender].referrer, TokenType.A);
    _guardExit();
  }

  function stakeB(uint256 amount) external {
    _guardEnter();
    if (amount < GlobalConfig.MIN_STAKE_B || amount > GlobalConfig.MAX_STAKE_B) revert CoreVault_InvalidAmount();
    (uint256 aPrice, uint256 bPrice) = _getSpotStakePrices();
    uint256 fee = Math.mulDiv(amount, GlobalConfig.STAKE_B_FEE_BP, GlobalConfig.RATE_PRECISION, Math.Rounding.Floor);
    fee = Math.mulDiv(fee, aPrice, bPrice, Math.Rounding.Floor);
    IERC20(address(bToken)).safeTransferFrom(msg.sender, address(this), amount);
    IERC20(address(aToken)).safeTransferFrom(msg.sender, address(this), fee);
    _stakeCore(msg.sender, amount, _refs[msg.sender].referrer, TokenType.B);
    _guardExit();
  }

  // ════════════════════════════════════════════════════════════
  //  质押视图函数
  // ════════════════════════════════════════════════════════════

  function activeOrder(address user, uint8 t) external view returns (
    uint256 principal, uint256 endTime, uint8 flags
  ) {
    StakeState storage s = t == 0 ? _aStakes[user] : _bStakes[user];
    return (s.active.principal, s.active.endTime, s.active.flags);
  }

  function getModValues(address user) external view returns (
    uint256 teamA, uint256 teamB, uint256 directA, uint256 directB,
    uint256 maxA, uint256 maxB, uint256 earnedDirect, uint256 earnedTeam
  ) {
    teamA = _modA[user].teamUsd;
    directA = _modA[user].directUsd;
    maxA = _modA[user].maxUsd;
    teamB = _modB[user].teamUsd;
    directB = _modB[user].directUsd;
    maxB = _modB[user].maxUsd;
    earnedDirect = _modEarnedDirect[user];
    earnedTeam = _modEarnedTeam[user];
  }

  function totalEarnedAllStaking(address u) external view returns (uint256) {
    return _aStakes[u].totalEarned + _bStakes[u].totalEarned;
  }

  function getTotalPoolA() external view returns (uint256) {
    return _totalPoolA;
  }

  function getTotalPoolB() external view returns (uint256) {
    return _totalPoolB;
  }
}
