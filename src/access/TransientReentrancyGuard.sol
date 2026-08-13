// SPDX-License-Identifier: MIT
pragma solidity 0.8.24;

// 设计意图: 基于EIP-1153瞬态存储的重入守卫,比SSTORE方案省~2400 gas(冷SSTORE ~20000,瞬态存储~100)。
//   1) transientNonReentrant: 全局互斥锁,一次交易内不可重入,事务结束后自动清零
//   2) transientLockBySelector: 按函数选择器隔离,不同函数可并发调用,仅同函数不可重入
// 避坑: 瞬态存储只在当前交易内有效,跨交易不会污染;slot 0全局锁优先级最低,避免与selector锁冲突
// EIP-1153 transient reentrancy guard — ~2400 gas saved vs OZ storage-based
abstract contract TransientReentrancyGuard {
  // slot 0 is safe — transient storage is per-tx, no cross-contract collision
  // 设计意图: 全局可重入锁,slot 0用于最简路径。tload(0)!=0→已锁定→revert;否则tstore(0,1)加锁;函数体执行后tstore(0,0)解锁。
  // I4-fix: revert 使用 error ReentrancyTransient() 的精确 4 字节 selector (0x009ad76b),
  //         与 Solidity 声明的 error selector 完全匹配, try/catch 可精确捕获。
  //         selector 计算: bytes4(keccak256("ReentrancyTransient()")) = 0x009ad76b
  modifier transientNonReentrant(){
    assembly{
      if tload(0) {
        mstore(0x00, 0x009ad76b00000000000000000000000000000000000000000000000000000000)
        revert(0x00, 0x04)
      }
      tstore(0, 1)
    }
    _;
    assembly{ tstore(0, 0) }
  }

  // 设计意图: 按函数选择器隔离的锁,用keccak256(selector)作为瞬态slot。
  // 优势: 函数A和函数B可同时在不同调用栈中被调用,不会互相阻塞。
  // 避坑(原bug修复): 旧实现 shl(224, calldataload(0)) 左移把 selector 移出256位范围,
  //   导致内存0x00-0x03恒为0,所有调用共享 keccak256(0x00000000),selector锁退化为全局锁。
  //   正确做法: calldataload(0) 高4字节即selector, mstore(big-endian)后内存0x00-0x03恰为selector。
  //   直接 mstore(0x00, calldataload(0)) + keccak256(0x00, 4) 即可提取selector,无需移位。
  // 内存安全: 0x00槽与revert路径复用,keccak256后slot已存入栈变量,后续mstore不冲突。
  // I4-fix: 同 transientNonReentrant, revert 使用精确 selector 0x009ad76b。
  // per-selector isolation: no cross-function reentrancy false positives
  modifier transientLockBySelector(){
    bytes32 slot;
    assembly{
      mstore(0x00, calldataload(0))
      slot := keccak256(0x00, 4)
      if tload(slot) {
        mstore(0x00, 0x009ad76b00000000000000000000000000000000000000000000000000000000)
        revert(0x00, 0x04)
      }
      tstore(slot, 1)
    }
    _;
    assembly{ tstore(slot, 0) }
  }

  error ReentrancyTransient();

  /// @notice Function-based reentrancy guard (enter). Saves bytecode vs modifier.
  /// @dev EIP-1153 规范: "Transient storage is private to the contract that owns it."
  ///       每条合约独立的瞬态存储页, slot 0 在 CoreVault/Treasury/StakingEntry 之间不冲突。
  ///       已验证: REVM 实现按 (address,slot) 隔离, BSC Geth 实现同规范 — 无跨合约死锁风险。
  function _guardEnter() internal {
    assembly {
      if tload(0) {
        mstore(0x00, 0x009ad76b00000000000000000000000000000000000000000000000000000000)
        revert(0x00, 0x04)
      }
      tstore(0, 1)
    }
  }

  /// @notice Function-based reentrancy guard (exit).
  /// @dev H-robustness-check: 同 _guardEnter, 释放当前合约 slot 0.
  function _guardExit() internal {
    assembly { tstore(0, 0) }
  }
}
// 0x1153 - EIP-1153 transient guard / EIP-1153瞬态存储重入守卫