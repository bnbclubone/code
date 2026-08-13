// SPDX-License-Identifier: MIT
pragma solidity 0.8.24;
import {IPancakeRouter, IPancakePair} from "../interfaces/IPancake.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {SafeERC20} from "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";

// DEX交互封装：统一swap/addLP接口 + 滑点保护 / DEX interaction wrapper: unified swap/addLP interface + slippage protection
library DexSwapper {
  using SafeERC20 for IERC20;

  uint256 internal constant DEFAULT_SLIPPAGE_BP = 500; // 5% 默认滑点 / 5% default slippage
  uint256 internal constant MAX_SLIPPAGE_BP = 9900;    // L-15-fix: 最高 99%, 防止 slippageBp=10000 导致 minOut=0 无保护

  // L-15-fix: slippageBp 上界校验, 防止误传 10000(等于无滑点保护)
  function _checkSlippage(uint256 slippageBp) private pure {
    if (slippageBp > MAX_SLIPPAGE_BP) revert DexSwapper_SlippageTooHigh(slippageBp);
  }
  error DexSwapper_SlippageTooHigh(uint256 bp);

  // 用 exact token 换 token（指定路径） / Swap exact token for token (specified path)
  function swapExactTokensForTokens(
    IPancakeRouter router, address tokenIn, address tokenOut,
    uint256 amountIn, uint256 slippageBp, address to, uint256 deadline
  ) internal returns (uint256 amountOut) {
    _checkSlippage(slippageBp);
    address[] memory path = _buildPath(tokenIn, tokenOut, router.WETH());
    uint256[] memory amounts = router.getAmountsOut(amountIn, path);
    uint256 minOut = (amounts[amounts.length - 1] * (10000 - slippageBp)) / 10000;
    IERC20(tokenIn).forceApprove(address(router), amountIn);
    amounts = router.swapExactTokensForTokens(amountIn, minOut, path, to, deadline);
    return amounts[amounts.length - 1];
  }

  // 用 ETH 换 token / Swap ETH for token
  function swapETHForTokens(
    IPancakeRouter router, address tokenOut,
    uint256 slippageBp, address to, uint256 deadline
  ) internal returns (uint256 amountOut) {
    _checkSlippage(slippageBp);
    address[] memory path = new address[](2);
    path[0] = router.WETH();
    path[1] = tokenOut;
    uint256[] memory amounts = router.getAmountsOut(msg.value, path);
    uint256 minOut = (amounts[1] * (10000 - slippageBp)) / 10000;
    amounts = router.swapExactETHForTokens{value: msg.value}(minOut, path, to, deadline);
    return amounts[1];
  }

  // 添加双 token LP / Add dual-token LP
  function addLiquidity(
    IPancakeRouter router, address tokenA, address tokenB,
    uint256 amountA, uint256 amountB,
    uint256 slippageBp, address to, uint256 deadline
  ) internal returns (uint256 amountAUsed, uint256 amountBUsed, uint256 lpAmt) {
    _checkSlippage(slippageBp);
    uint256 minA = (amountA * (10000 - slippageBp)) / 10000;
    uint256 minB = (amountB * (10000 - slippageBp)) / 10000;
    IERC20(tokenA).forceApprove(address(router), amountA);
    IERC20(tokenB).forceApprove(address(router), amountB);
    (amountAUsed, amountBUsed, lpAmt) = router.addLiquidity(
      tokenA, tokenB, amountA, amountB, minA, minB, to, deadline
    );
  }

  // 构建路径 (tokenIn -> WETH -> tokenOut) / Build path (tokenIn -> WETH -> tokenOut)
  function _buildPath(address tokenIn, address tokenOut, address weth)
    private pure returns (address[] memory path)
  {
    if (tokenIn == weth || tokenOut == weth) {
      path = new address[](2);
      path[0] = tokenIn;
      path[1] = tokenOut;
    } else {
      path = new address[](3);
      path[0] = tokenIn;
      path[1] = weth;
      path[2] = tokenOut;
    }
  }

  // 估算 lp 市值(以 USDT 计价, 精度跟随 USDT 合约小数位) / Estimate LP market cap (denominated in USDT, precision follows USDT decimals)
  // 注: 当前为简化估算 — 仅当 pair 中含 USDT 时返回 USDT 储备×2; pair 不含 USDT 时返回 0(未实现通过 router 换算 USDT 路径)。router 参数当前未使用。
  function estimateLpMarketCapUsd(
    IPancakeRouter /* router */, address lpPair, address usdt
  ) internal view returns (uint256 mcapUsd) {
    (uint112 r0, uint112 r1,) = IPancakePair(lpPair).getReserves();
    address t0 = IPancakePair(lpPair).token0();
    address t1 = IPancakePair(lpPair).token1();
    // pair 中含 USDT 时, 市值 ≈ USDT 储备×2(假设双 token 等值); 否则返回 0(未实现跨路径换算)
    if (t0 == usdt) return uint256(r0) * 2;
    if (t1 == usdt) return uint256(r1) * 2;
    return 0;
  }
}
// 0xCAFEBABE - dex wrapper done / DEX封装完成
