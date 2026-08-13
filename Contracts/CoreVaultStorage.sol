// SPDX-License-Identifier: MIT
pragma solidity 0.8.24;

import {Math} from "@openzeppelin/contracts/utils/math/Math.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {SafeERC20} from "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";
import {IAToken} from "../src/interfaces/IAToken.sol";
import {IBToken} from "../src/interfaces/IBToken.sol";
import {YieldMath} from "../src/lib/YieldMath.sol";
import {IPancakePair} from "../src/interfaces/IPancake.sol";
import {Treasury} from "../src/core/Treasury.sol";
import {OracleLib} from "../src/core/OracleLib.sol";
import {GlobalConfig} from "../src/core/GlobalConfig.sol";
import {Auth} from "../src/access/Auth.sol";
import {TransientReentrancyGuard} from "../src/access/TransientReentrancyGuard.sol";

/// @title  CoreVaultStorage — 存储基类
/// @notice 所有状态变量、结构体、事件、自定义错误在此定义。private→internal 迁移仅影响编译期可见性，不改变存储槽分配。
/// @dev 继承 Auth+TransientReentrancyGuard 使 onlyOwner/_guardEnter/_guardExit 在整个重构链中可用。
///      存储布局与原始 CoreVault 一致（Auth/Ownable2Step 在基类，TransientReentrancyGuard 无持久存储）。
abstract contract CoreVaultStorage is Auth, TransientReentrancyGuard {
  using SafeERC20 for IERC20;

  enum TokenType { A, B }

  IAToken   public immutable aToken;
  IBToken   public immutable bToken;
  Treasury  public immutable treasury;

  OracleLib.OracleState internal _oracle;

  struct RefInfo {
    address referrer;
    uint8   teamLevel;
    uint8   validDirectCount;
    uint8   flags;
  }
  mapping(address => RefInfo) internal _refs;
  mapping(address => address[]) internal _directReferrals;

  struct Order {
    uint256 principal;
    uint256 startTime;
    uint256 endTime;
    uint8   flags;
  }
  struct StakeState {
    Order   active;
    Order   ready;
    uint256 totalEarned;
  }
  mapping(address => StakeState) internal _aStakes;
  mapping(address => StakeState) internal _bStakes;

  uint256 internal _totalPoolA;
  uint256 internal _totalPoolB;

  struct ModValues {
    uint256 teamUsd;
    uint256 directUsd;
    uint256 maxUsd;
  }
  mapping(address => ModValues) internal _modA;
  mapping(address => ModValues) internal _modB;

  mapping(address => uint256) internal _modEarnedDirect;
  mapping(address => uint256) internal _modEarnedTeam;

  bool internal _hasUsers;

  struct Position {
    uint256 principalUsd;
    uint256 principalA;
    uint256 earnedYield;
    uint256 earnedUsd;
    uint256 lastRewardTime;
    uint256 depositTime;
    uint8   flags;
    uint256 redeemableUsd;
    uint256 snapshotDirect;
    uint256 snapshotTeam;
  }
  struct FvUser {
    Position[] positions;
    uint256 totalInvestedUsd;
    uint256 totalEarned;
    uint256 totalTeamUsd;
    uint256 totalDirectUsd;
    uint256 earnedDirect;
    uint256 earnedTeam;
    uint256 pendingDirect;
    uint256 pendingTeam;
    uint8   flags;
    uint256 maxUsd;
  }
  mapping(address => FvUser) internal _fvUsers;

  uint256[] internal _tierUppers;
  uint256[] internal _teamThresholds;

  address public feewallet1;
  address public bPool;
  address public aPool;

  uint256 public totalAPoolRewards;
  uint256 public totalBPoolRewards;

  address public swapEngine;

  event Staked(address indexed user, uint256 amount, uint256 endTime, TokenType t);
  event Unlocked(address indexed user, uint256 principal, uint256 reward, TokenType t);
  event DirectRewardAccrued(address indexed referrer, address indexed user, uint256 amount, uint8 gen);
  event TeamRewardAccrued(address indexed upline, address indexed user, uint256 amount, uint8 level);
  event TeamLevelUp(address indexed user, uint8 newLevel);
  event BnbDeposited(address indexed user, uint256 bnbAmount, uint256 usdAmount, uint256 positionId);
  event YieldClaimed(address indexed user, uint256 positionId, uint256 amount);
  event PositionClosed(address indexed user, uint256 positionId, uint256 reason);
  event PrincipalRedeemed(address indexed user, uint256 positionId, uint256 amount);
  event ReferralRegistered(address indexed user, address indexed referrer);

  error CoreVault_ZeroAddress();
  error CoreVault_ZeroPrice();
  error CoreVault_InvalidAmount();
  error CoreVault_PriceUnavailable();
  error CoreVault_Shortfall(uint256 n, uint256 a);
  error CoreVault_UnknownOp(uint8 op);
  error CoreVault_NoReferrer();
  error CoreVault_SelfReferral();
  error CoreVault_ActivePositionExists(uint256 activePosId);
  error CoreVault_NoActivePosition();

  // ── 纯数据辅助函数 ──

  function isRegistered(address u) internal view returns (bool) { return _refs[u].flags & 1 != 0; }

  function _register(address user, address referrer) internal {
    RefInfo storage r = _refs[user];
    if (r.flags & 1 != 0) return;
    if (user != address(0) && user == referrer) revert CoreVault_SelfReferral();
    address _ref = (referrer == address(0) || _refs[referrer].flags & 1 == 0) ? address(0) : referrer;
    r.referrer = _ref;
    r.flags = 1;
    if (!_hasUsers) _hasUsers = true;
    if (_ref != address(0)) _directReferrals[_ref].push(user);
    emit ReferralRegistered(user, _ref);
  }

  function _requireValidReferrer(address referrer) internal view {
    if (referrer == msg.sender) revert CoreVault_SelfReferral();
    if (referrer == address(0)) {
      if (!isRegistered(msg.sender) && _hasUsers)
        revert CoreVault_NoReferrer();
    } else {
      if (_hasUsers && !isRegistered(msg.sender) && !isRegistered(referrer))
        revert CoreVault_NoReferrer();
    }
  }

  function _markFirstInvest(address user) internal returns (bool) {
    RefInfo storage r = _refs[user];
    if (r.flags & 2 != 0) return false;
    r.flags |= 2;
    return true;
  }

  function _incValidDirects(address user) internal {
    RefInfo storage r = _refs[user];
    if (r.validDirectCount < 9) r.validDirectCount++;
  }

  function _syncLevel(address user, uint8 nl) internal {
    RefInfo storage r = _refs[user];
    if (nl > 9) nl = 9;
    if (nl > r.teamLevel) { r.teamLevel = nl; emit TeamLevelUp(user, nl); }
  }

  function _effectiveLevel(address user) internal view returns (uint8) {
    uint256 stakingTtu = _modA[user].teamUsd + _modB[user].teamUsd;
    uint256 farmingTtu = _fvUsers[user].totalTeamUsd;
    uint256 ttu = stakingTtu > farmingTtu ? stakingTtu : farmingTtu;
    uint8 nl = 0;
    uint256[] storage thresholds = _teamThresholds;
    unchecked {
      for (uint8 l = 0; l < 10 && l < thresholds.length;) {
        if (ttu >= thresholds[l]) { nl = l; l++; }
        else break;
      }
    }
    return nl;
  }
}
