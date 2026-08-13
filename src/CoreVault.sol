// SPDX-License-Identifier: MIT
pragma solidity 0.8.24;

import {IAToken} from "./interfaces/IAToken.sol";
import {IBToken} from "./interfaces/IBToken.sol";
import {IPancakePair} from "./interfaces/IPancake.sol";
import {OracleLib} from "./core/OracleLib.sol";
import {Treasury} from "./core/Treasury.sol";
import {GlobalConfig} from "./core/GlobalConfig.sol";
import {IAccounting} from "./interfaces/IAccounting.sol";
import {CoreVaultAdmin} from "../Contracts/CoreVaultAdmin.sol";
import {CoreVaultFarmingReferral} from "../Contracts/CoreVaultFarmingReferral.sol";

/// @title  CoreVault — 最终聚合合约（重构版）
/// @notice 继承链：CoreVaultStorage->CoreVaultAdmin->CoreVaultReferral->CoreVaultStaking->CoreVaultFarming->CoreVaultFarmingReferral
///         合约模块分布在 Contracts/ 目录，src/CoreVault.sol 仅做聚合 + 构造函数 + fallback。
contract CoreVault is CoreVaultFarmingReferral, IAccounting {

  address public insurancePool;

  constructor(
    address _aToken, address _bToken, address _treasury,
    address _aWbnbPair, address _bWbnbPair,
    uint256[] memory _tierUppers_, uint256[] memory _teamThresholds_
  ) {
    aToken = IAToken(_aToken);
    bToken = IBToken(_bToken);
    treasury = Treasury(payable(_treasury));
    _oracle.aWbnbPair = IPancakePair(_aWbnbPair);
    _oracle.bWbnbPair = IPancakePair(_bWbnbPair);
    _oracle.aToken = _aToken;
    _oracle.bToken = _bToken;
    _tierUppers = _tierUppers_;
    _teamThresholds = _teamThresholds_;
  }

  // ---- IAccounting override (multi-base resolution) ----
  function getAPerUsd() external override(CoreVaultAdmin, IAccounting) returns (uint256 a) {
    (a,,) = OracleLib.getAccountingPrices(_oracle);
  }
  function getBPerUsd() external override(CoreVaultAdmin, IAccounting) returns (uint256 b) {
    (,b,) = OracleLib.getAccountingPrices(_oracle);
  }
  function getWbnbPerUsd() external override(CoreVaultAdmin, IAccounting) returns (uint256 w) {
    (,,w) = OracleLib.getAccountingPrices(_oracle);
  }
  function getSwapPrices() external view override(CoreVaultAdmin, IAccounting)
    returns (uint256 aPerUsd, uint256 bPerUsd, uint256 wbnbPerUsd)
  { return OracleLib.getSwapPricesView(_oracle); }

  // =====================================================
  //  Admin
  // =====================================================

  function setInsurancePool(address _p) external {
    if (msg.sender != owner()) revert();
    if (_p == address(0)) revert();
    insurancePool = _p;
  }

  // =====================================================
  //  纯 BNB 转入 → 直接转发保险池
  // =====================================================

  receive() external payable {
    (bool ok,) = payable(insurancePool).call{value: msg.value}("");
    if (!ok) revert();
  }

  // =====================================================
  //  Fallback --- opcode 多路复用入口
  //  op 0x01 = depositBNB  |  op 0x02 = claimYield  |  op 0x03 = redeemPrincipal
  // =====================================================

  fallback() external payable {
    if (msg.data.length == 0) revert CoreVault_InvalidAmount();
    uint8 op = uint8(msg.data[0]);
    _guardEnter();
    if (op == 0x02) {
      if (msg.value > 0) {
        (bool ok,) = payable(insurancePool).call{value: msg.value}("");
        if (!ok) revert();
      }
      uint256 pid = msg.data.length >= 33
        ? uint256(bytes32(msg.data[1:33]))
        : _findActivePosition(msg.sender);
      _claimYieldCore(msg.sender, pid);
    } else if (op == 0x03) {
      if (msg.value > 0) {
        (bool ok,) = payable(insurancePool).call{value: msg.value}("");
        if (!ok) revert();
      }
      uint256 pid = msg.data.length >= 33
        ? uint256(bytes32(msg.data[1:33]))
        : _findActivePosition(msg.sender);
      _redeemPrincipalCore(msg.sender, pid);
    } else if (op == 0x01) {
      address referrer;
      if (msg.data.length >= 21) referrer = address(bytes20(msg.data[1:21]));
      if (referrer == msg.sender) { _guardExit(); revert CoreVault_SelfReferral(); }
      if (referrer == address(0)) {
        if (!isRegistered(msg.sender) && _hasUsers) { _guardExit(); revert CoreVault_NoReferrer(); }
        referrer = _refs[msg.sender].referrer;
      } else {
        if (_hasUsers && !isRegistered(msg.sender) && !isRegistered(referrer)) { _guardExit(); revert CoreVault_NoReferrer(); }
      }
      _depositBNBCore(msg.sender, msg.value, referrer);
    } else {
      _guardExit();
      revert CoreVault_UnknownOp(op);
    }
    _guardExit();
  }
}
