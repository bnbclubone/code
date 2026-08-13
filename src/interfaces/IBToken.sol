// SPDX-License-Identifier: MIT
pragma solidity 0.8.24;
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";

interface IBToken is IERC20 {
  function mint(address to, uint256 amount) external;
  function burnFrom(address from, uint256 amount) external;
  // 项目方 BToken 自带 EIP-2612 permit; 外部 BNI 无此能力, 故生产环境 B 走「钱包直推 + CREATE2 代理」零授权路径
  function permit(address owner, address spender, uint256 value, uint256 deadline, uint8 v, bytes32 r, bytes32 s) external;
}
