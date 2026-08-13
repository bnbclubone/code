// SPDX-License-Identifier: MIT
pragma solidity 0.8.24;
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";

// N7-fix: 接口与 AToken V3 实现严格对齐 — 移除 tradingEnabled/setTradingEnabled(AToken V3已删除), 保留 setMcapThreshold
interface IAToken is IERC20 {
  function setWhitelist(address addr, bool enabled) external;
  function setMcapThreshold(uint256 v) external;
  function setPair(address pair) external;
  function setTreasury(address tr) external;
  function setInsurancePool(address) external;
  function setWbnbUsdtPair(address pair) external;
  function transferFromPair(address to, uint256 amount) external;
  function feewallet2() external view returns (address);
  function pancakePair() external view returns (address);
  function treasury() external view returns (address);
  function wbnbUsdtPair() external view returns (address);
  function whitelist(address) external view returns (bool);
  function mcapThreshold() external view returns (uint256);
  // Phase2 addon: EIP-2612 permit — 供 AStaking/BStaking 的 stakeZeroApprove 对本金/燃料做零授权签名
  function permit(address owner, address spender, uint256 value, uint256 deadline, uint8 v, bytes32 r, bytes32 s) external;
}
