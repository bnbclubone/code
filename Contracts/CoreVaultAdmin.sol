// SPDX-License-Identifier: MIT
pragma solidity 0.8.24;

import {Math} from "@openzeppelin/contracts/utils/math/Math.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {SafeERC20} from "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";
import {IPancakePair} from "../src/interfaces/IPancake.sol";
import {OracleLib} from "../src/core/OracleLib.sol";
import {GlobalConfig} from "../src/core/GlobalConfig.sol";
import {CoreVaultStorage} from "./CoreVaultStorage.sol";

/// @title  CoreVaultAdmin — 管理配置 & Oracle 价格视图
/// @notice set* 管理函数 + 现货/均价价格查询函数
abstract contract CoreVaultAdmin is CoreVaultStorage {
  using SafeERC20 for IERC20;

  // ── Oracle 配置 ──
  function setAPerUsd(uint256 r) external onlyOwner { if (r == 0) revert CoreVault_ZeroPrice(); _oracle.aPerUsd = r; }
  function setBPerUsd(uint256 r) external onlyOwner { if (r == 0) revert CoreVault_ZeroPrice(); _oracle.bPerUsd = r; }
  function setWbnbPerUsd(uint256 r) external onlyOwner { if (r == 0) revert CoreVault_ZeroPrice(); _oracle.wbnbPerUsd = r; }
  function setAWbnbPair(address p) external onlyOwner { if (p == address(0)) revert CoreVault_ZeroAddress(); _oracle.aWbnbPair = IPancakePair(p); }
  function setBWbnbPair(address p) external onlyOwner { if (p == address(0)) revert CoreVault_ZeroAddress(); _oracle.bWbnbPair = IPancakePair(p); }
  function setWbnbUsdtPair(address p) external onlyOwner { if (p == address(0)) revert CoreVault_ZeroAddress(); _oracle.wbnbUsdtPair = IPancakePair(p); }
  function setWbnbAddress(address w) external onlyOwner { if (w == address(0)) revert CoreVault_ZeroAddress(); _oracle.wbnb = w; }
  function setBPool(address p) external onlyOwner { if (p == address(0)) revert CoreVault_ZeroAddress(); bPool = p; }
  function setAPool(address p) external onlyOwner { if (p == address(0)) revert CoreVault_ZeroAddress(); aPool = p; }
  function setFeewallet1(address w) external onlyOwner { if (w == address(0)) revert CoreVault_ZeroAddress(); feewallet1 = w; }
  function setSwapEngine(address se) external onlyOwner { if (se == address(0)) revert CoreVault_ZeroAddress(); swapEngine = se; }

  // ── 价格视图 ──

  function getAPerUsd() external virtual returns (uint256) {
    (uint256 aPerUsd, , ) = OracleLib.getAccountingPrices(_oracle);
    return aPerUsd;
  }

  function getBPerUsd() external virtual returns (uint256) {
    (, uint256 bPerUsd, ) = OracleLib.getAccountingPrices(_oracle);
    return bPerUsd;
  }

  function getWbnbPerUsd() external virtual returns (uint256) {
    (, , uint256 wbnbPerUsd) = OracleLib.getAccountingPrices(_oracle);
    return wbnbPerUsd;
  }

  function getSwapPrices() external view virtual returns (uint256 aPerUsd, uint256 bPerUsd, uint256 wbnbPerUsd) {
    return OracleLib.getSwapPricesView(_oracle);
  }

  // ── 质押燃料费现货价格（private → internal 供子合约调用） ──

  function _getSpotStakePrices() internal view returns (uint256 aPrice, uint256 bPrice) {
    uint256 wbnbPerUsd = OracleLib.spotWbnbPerUsd(_oracle);
    uint256 aPerWbnb = OracleLib.spotAPerWbnb(_oracle);
    uint256 bPerWbnb = OracleLib.spotBPerWbnb(_oracle);
    if (wbnbPerUsd == 0 || aPerWbnb == 0 || bPerWbnb == 0) revert CoreVault_PriceUnavailable();
    aPrice = Math.mulDiv(aPerWbnb, wbnbPerUsd, 1e18, Math.Rounding.Floor);
    bPrice = Math.mulDiv(bPerWbnb, wbnbPerUsd, 1e18, Math.Rounding.Floor);
    if (aPrice == 0 || bPrice == 0) revert CoreVault_PriceUnavailable();
  }

  // ── 公共 payout（向上开放供 CoreVaultReferral / CoreVaultStaking 调用） ──

  function _payoutStaking(address to, uint256 amount, TokenType t) internal {
    if (amount == 0) return;
    IERC20 token = (t == TokenType.A) ? IERC20(address(aToken)) : IERC20(address(bToken));
    uint256 bal = token.balanceOf(address(this));
    if (amount > bal) revert CoreVault_Shortfall(amount, bal);
    token.safeTransfer(to, amount);
  }
}
