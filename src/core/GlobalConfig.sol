// SPDX-License-Identifier: MIT
pragma solidity 0.8.24;
// 全局常量库 / Global Constants Library
// 0xCAFE0001 - single source of truth for all constants

// 设计意图: 所有业务常量集中管理,单一数据源(SSOT)。
//   1) 修改一处值,所有引用合约自动生效(编译时内联为constant)
//   2) 链id自适应地址函数: 主网(bsc mainnet)和测试网(bsc testnet)自动切换,无需部署时传参
//   3) 按业务模块分组: 质押/理财/国库/预言机/代币,一目了然
// 避坑: internal constant在编译时内联,部署后无法修改;如需运行时可变参数,应使用storage变量
library GlobalConfig {
  // ── 精度 / Precision ──
  // 设计意图: 统一精度常量,避免魔法数字。RATE_PRECISION=10000(1e4)用于bps计算,PRICE_PRECISION=1e18用于价格精度。
  uint256 internal constant RATE_PRECISION  = 10000; // 1e4, 100%=10000
  uint256 internal constant PRICE_PRECISION = 1e18;  // 1e18
  uint256 internal constant TEAM_REWARD_SHARE_BP = 10000;

  // ── AStaking / A币质押 ──
  // 设计意图: CYCLE=10天控制质押周期;MIN/MAX_STAKE_A限制单笔质押量,防巨鲸垄断。
  uint256 internal constant CYCLE             = 10 days;
  uint256 internal constant MIN_STAKE_A       = 100 ether;      // 100 A
  uint256 internal constant MAX_STAKE_A       = 1_000_000 ether; // 1M A
  uint256 internal constant MIN_STAKE_B       = 100 ether;      // 100 B
  uint256 internal constant MAX_STAKE_B       = 1_000_000 ether; // 1M B
  uint256 internal constant STAKE_B_FEE_BP    = 200;             // 2% B币燃料费
  uint256 internal constant FIXED_RATE_BP     = 7000;            // 7% 固定利率
  // 设计意图: 9代推荐+100层团队深度,近似无限深度推荐网络,激励病毒式增长。
  // 避坑: MAX_REFERRAL_GEN=9代,超过则奖励归零,防止无限递归。
  uint256 internal constant MAX_REFERRAL_GEN  = 9;               // 9代直推
  uint256 internal constant MAX_TEAM_DEPTH    = 100;             // 100层级差 (入金时向上更新100个祖先)
  uint256 internal constant REFERRAL_TAX_BP   = 2000;            // 20% 推荐奖税
  uint256 internal constant REFERRAL_NET_BP   = 8000;            // 80% 净值
  uint256 internal constant VALID_USER_MIN_USDT = 0.001 ether;   // 测试: 0.001U 有效用户门槛

  // ── FarmVault / BNB理财 ──
  // 设计意图: BNB入金理财，单笔范围 0.2-20 BNB, 7天可领取一次, 24小时后可赎回。
  uint256 internal constant MIN_DEPOSIT_BNB   = 0.2 ether;       // 0.2 BNB 最小入金
  uint256 internal constant MAX_DEPOSIT_BNB   = 20 ether;        // 20 BNB 最大入金
  uint256 internal constant CLAIM_COOLDOWN    = 7 days;          // 7天领息间隔
  uint256 internal constant LOCKUP_MIN        = 24 hours;        // 24小时可赎回
  uint256 internal constant MAX_MULTIPLIER    = 3;               // 3倍出局
  uint256 internal constant FEE_BP_TOTAL      = 500;             // 5% 总手续费
  uint256 internal constant FEE_BP_ASTAKING   = 250;             // 2.5% 给AStaking
  uint256 internal constant FEE_BP_WALLET2    = 250;             // 2.5% 手续费地址

  // ── Treasury / 国库 ──
  // 设计意图: TREASURY_TARGET=8000万A为国库目标储备,REFILL_COOLDOWN=5min防止频繁补库消耗gas。
  // 避坑: MAX_PAYOUT_BP=5%限制单笔提取,防止一次性抽干国库。
  uint256 internal constant TREASURY_TARGET   = 80_000_000 ether; // 8000万A目标
  uint256 internal constant REFILL_COOLDOWN   = 10 seconds;       // 测试: 10秒补库冷却
  uint256 internal constant MAX_PAYOUT_BP     = 500;              // 5% 单笔限额
  uint256 internal constant LP_SLIPPAGE_BP    = 500;              // 5% LP滑点
  uint256 internal constant WBNB_SHARE        = 5000;             // 50% WBNB份额

  // ── Oracle / 预言机 ──
  // 设计意图: TWAP_PERIOD=30min窗口防止闪电贷操纵价格;UQ112=2^112用于PancakePair的UQ112x112定点数格式。
  uint256 internal constant TWAP_PERIOD       = 30 minutes;       // TWAP窗口
  uint256 internal constant TWAP_MIN_ELAPSED  = 10 seconds;       // 测试: 10秒TWAP最小间隔
  uint256 internal constant UQ112             = 2**112;           // UQ112x112 除数

  // ── AToken / A币 ──
  // L-8-fix(SSOT): 卖税常量 (BURN_BPS/WALLET2_BPS) 与初始铸币量 (INITIAL_SUPPLY) 的权威源在 AToken.sol,
  //   此处不再重复定义, 避免双源漂移风险。如需全局引用, 直接 import AToken 并读取其 public constant。
  //   原 ATK_BURN_BPS/ATK_WALLET2_BPS/ATK_INITIAL_MINT 为死常量 (零 src 引用), 已删除。

  // ── BSC地址 / BSC Addresses ──
  // 设计意图: 链id自适应返回正确地址,避免硬编码主网/测试网地址。部署时无需手动传参。
  // 避坑: 非56/97链id返回address(0),调用方需检查返回值,否则与零地址交互将revert。
  function getWBNB() internal view returns (address) {
    if (block.chainid == 56) return 0xbb4CdB9CBd36B01bD1cBaEBF2De08d9173bc095c;
    if (block.chainid == 97) return 0xae13d989daC2f0dEbFf460aC112a837C89BAa7cd;
    return address(0);
  }
  function getUSDT() internal view returns (address) {
    if (block.chainid == 56) return 0x55d398326f99059fF775485246999027B3197955;
    if (block.chainid == 97) return 0x337610d27c682E347C9cD60BD4b3b107C9d34dDd;
    return address(0);
  }
  function getRouter() internal view returns (address) {
    if (block.chainid == 56) return 0x10ED43C718714eb63d5aA57B78B54704E256024E;
    if (block.chainid == 97) return 0xD99D1c33F9fC3444f8101754aBC46c52416550D1;
    return address(0);
  }
  function getFactory() internal view returns (address) {
    if (block.chainid == 56) return 0xcA143Ce32Fe78f1f7019d7d551a6402fC5350c73;
    if (block.chainid == 97) return 0x6725F303b657a9451d8BA641348b6761A6CC7a17;
    return address(0);
  }

  // ── 等级阈值（需求文档定义） ──
  function TIER_UPPERS() internal pure returns (uint256[] memory) {
    uint256[] memory t = new uint256[](12);
    t[0]  = 510_000 ether;   t[1]  = 1_010_000 ether;  t[2]  = 5_010_000 ether;  t[3]  = 10_010_000 ether;
    t[4]  = 15_010_000 ether; t[5]  = 20_010_000 ether; t[6]  = 25_010_000 ether; t[7]  = 30_000_000 ether;
    t[8]  = 35_010_000 ether; t[9]  = 40_010_000 ether; t[10] = 45_010_000 ether; t[11] = 50_010_000 ether;
    return t;
  }

  function TEAM_THRESHOLDS() internal pure returns (uint256[] memory) {
    uint256[] memory t = new uint256[](10);
    t[0] = 0;
    t[1] = 3_000 ether;
    t[2] = 10_000 ether;
    t[3] = 30_000 ether;
    t[4] = 100_000 ether;
    t[5] = 300_000 ether;
    t[6] = 1_000_000 ether;
    t[7] = 3_000_000 ether;
    t[8] = 10_000_000 ether;
    t[9] = 30_000_000 ether;
    return t;
  }
}
// 0xCAFE0001 - global config: single source of truth / 全局常量: 单一数据源