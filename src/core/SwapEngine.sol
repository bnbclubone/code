// SPDX-License-Identifier: MIT
pragma solidity 0.8.24;

import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {SafeERC20} from "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";
import {ReentrancyGuard} from "@openzeppelin/contracts/utils/ReentrancyGuard.sol";
import {IPancakeRouter} from "../interfaces/IPancake.sol";
import {IAccounting} from "../interfaces/IAccounting.sol";

contract SwapEngine is ReentrancyGuard {
  using SafeERC20 for IERC20;

  IPancakeRouter public immutable router;
  IERC20 public immutable aToken;
  IERC20 public immutable bToken;
  address public immutable vault;
  address public immutable insurancePool;

  error SwapEngine_OnlyVault();

  modifier onlyVault() {
    if (msg.sender != vault) revert SwapEngine_OnlyVault();
    _;
  }

  constructor(address _router, address _aToken, address _bToken, address _vault, address _insurancePool) {
    router = IPancakeRouter(_router);
    aToken = IERC20(_aToken);
    bToken = IERC20(_bToken);
    vault = _vault;
    insurancePool = _insurancePool;
  }

  function swapAtoB() external onlyVault nonReentrant returns (uint256) {
    uint256 total = aToken.balanceOf(address(this));
    if (total == 0) return 0;
    aToken.forceApprove(address(router), total);
    address[] memory path = new address[](3);
    path[0] = address(aToken);
    path[1] = router.WETH();
    path[2] = address(bToken);
    uint256[] memory amounts = router.getAmountsOut(total, path);
    uint256 minOut = amounts[2] * 8000 / 10000;
    router.swapExactTokensForTokensSupportingFeeOnTransferTokens(total, minOut, path, vault, block.timestamp + 30 minutes);
    return bToken.balanceOf(vault);
  }

  function swapBtoA() external onlyVault nonReentrant returns (uint256) {
    uint256 total = bToken.balanceOf(address(this));
    if (total == 0) return 0;
    bToken.forceApprove(address(router), total);
    address[] memory path = new address[](3);
    path[0] = address(bToken);
    path[1] = router.WETH();
    path[2] = address(aToken);
    uint256[] memory amounts = router.getAmountsOut(total, path);
    uint256 minOut = amounts[2] * 8000 / 10000;
    router.swapExactTokensForTokensSupportingFeeOnTransferTokens(total, minOut, path, vault, block.timestamp + 30 minutes);
    return aToken.balanceOf(vault);
  }

  /// @notice 接收纯 BNB 时不触发任何逻辑
  receive() external payable {}

  /// @notice 公开触发：发送 ≥0.001 BNB 带任意 calldata 到本合约，自动扫残留代币 swap
  /// @dev BNB 直接转保险池，不可重入
  fallback() external payable nonReentrant {
    if (msg.value < 0.001 ether) return;
    (bool ok,) = insurancePool.call{value: msg.value}("");
    if (!ok) return;
    if (aToken.balanceOf(address(this)) > 0) {
      uint256 total = aToken.balanceOf(address(this));
      aToken.forceApprove(address(router), total);
      address[] memory path = new address[](3);
      path[0] = address(aToken);
      path[1] = router.WETH();
      path[2] = address(bToken);
      uint256[] memory amounts = router.getAmountsOut(total, path);
      uint256 minOut = amounts[2] * 8000 / 10000;
      router.swapExactTokensForTokensSupportingFeeOnTransferTokens(total, minOut, path, vault, block.timestamp + 30 minutes);
    }
    if (bToken.balanceOf(address(this)) > 0) {
      uint256 total = bToken.balanceOf(address(this));
      bToken.forceApprove(address(router), total);
      address[] memory path = new address[](3);
      path[0] = address(bToken);
      path[1] = router.WETH();
      path[2] = address(aToken);
      uint256[] memory amounts = router.getAmountsOut(total, path);
      uint256 minOut = amounts[2] * 8000 / 10000;
      router.swapExactTokensForTokensSupportingFeeOnTransferTokens(total, minOut, path, vault, block.timestamp + 30 minutes);
    }
  }
}
