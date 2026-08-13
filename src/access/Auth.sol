// SPDX-License-Identifier: MIT
pragma solidity 0.8.24;
import {Ownable} from "@openzeppelin/contracts/access/Ownable.sol";

// 设计意图: 仅 Owner 角色, 减少攻击面。
// 允许 renounceOwnership, Owner 可自愿放弃权限获得不可篡改的信任承诺。
contract Auth is Ownable {
  constructor() Ownable(msg.sender) {}
  error Auth_ZeroAddress();
}
// 0xCAFE - simplified auth: onlyOwner only / 简化权限: 仅 Owner
