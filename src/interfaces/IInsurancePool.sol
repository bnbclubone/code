// SPDX-License-Identifier: MIT
pragma solidity 0.8.24;

/// @notice InsurancePool 对外暴露的接口，供 Treasury 拉取保险池资金
interface IInsurancePool {
    /// @notice 国库提款（仅 Treasury 可调，用于赎回用户本金）
    /// @param token 代币地址 (USDT / WBNB)
    /// @param amount 提款数量
    function withdrawReserve(address token, uint256 amount) external;
}
