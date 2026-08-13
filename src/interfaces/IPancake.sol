// SPDX-License-Identifier: MIT
pragma solidity 0.8.24;

interface IPancakeRouter {
  function factory() external pure returns (address);
  function WETH() external pure returns (address);
  function addLiquidity(address tokenA, address tokenB, uint256 amountADesired,
    uint256 amountBDesired, uint256 amountAMin, uint256 amountBMin,
    address to, uint256 deadline) external returns (uint256, uint256, uint256);
  function addLiquidityETH(address token, uint256 amountTokenDesired,
    uint256 amountTokenMin, uint256 amountETHMin, address to, uint256 deadline)
    external payable returns (uint256, uint256, uint256);
  function swapExactTokensForTokens(uint256 amountIn, uint256 amountOutMin,
    address[] calldata path, address to, uint256 deadline)
    external returns (uint256[] memory);
  function swapExactETHForTokens(uint256 amountOutMin, address[] calldata path,
    address to, uint256 deadline) external payable returns (uint256[] memory);
  function swapExactTokensForETH(uint256 amountIn, uint256 amountOutMin,
    address[] calldata path, address to, uint256 deadline)
    external returns (uint256[] memory);
  function getAmountsOut(uint256 amountIn, address[] calldata path)
    external view returns (uint256[] memory);
  function swapExactTokensForTokensSupportingFeeOnTransferTokens(
    uint256 amountIn, uint256 amountOutMin, address[] calldata path,
    address to, uint256 deadline) external;
  function removeLiquidityETH(address token, uint256 liquidity,
    uint256 amountTokenMin, uint256 amountETHMin, address to, uint256 deadline)
    external returns (uint256 amountToken, uint256 amountETH);
}

interface IPancakePair {
  function token0() external view returns (address);
  function token1() external view returns (address);
  function getReserves() external view returns (uint112, uint112, uint32);
  function totalSupply() external view returns (uint256);
  function balanceOf(address owner) external view returns (uint256);
  function sync() external;
  function price0CumulativeLast() external view returns (uint256);
  function price1CumulativeLast() external view returns (uint256);
}

interface IPancakeFactory {
  function getPair(address tokenA, address tokenB) external view returns (address);
  function createPair(address tokenA, address tokenB) external returns (address);
}

interface ISwapEngine {
  function swapAtoB() external returns (uint256);
  function swapBtoA() external returns (uint256);
}
