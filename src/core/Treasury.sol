// SPDX-License-Identifier: MIT
pragma solidity 0.8.24;
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {SafeERC20} from "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";
import {TransientReentrancyGuard} from "../access/TransientReentrancyGuard.sol";
import {Auth} from "../access/Auth.sol";
import {IAToken} from "../interfaces/IAToken.sol";
import {Math} from "@openzeppelin/contracts/utils/math/Math.sol";
import {IBToken} from "../interfaces/IBToken.sol";
import {IPancakeRouter, IPancakePair} from "../interfaces/IPancake.sol";
import {DexSwapper} from "../lib/DexSwapper.sol";
import {IInsurancePool} from "../interfaces/IInsurancePool.sol";
import {IAccounting} from "../interfaces/IAccounting.sol";

// ============================================================
//  FILENAME:   Treasury.sol
//  PURPOSE:    国库管理 - 8000万A币恒定/DEX自动补币/LP管理 / Treasury Management - 80M A-coin constant/DEX auto-refill/LP management
//  AUDIT RISK: CRITICAL - 金库层，直接控制所有资产安全 / Treasury layer, directly controls all asset security
//  V21-fix:    _doAddLp 使用动态滑点 — 先读spot A/WBNB ratio, 与3区块平均ratio比较,
//              若偏差>15%则回退到平均ratio计算预期aAmt, 再用slippageBp(3%)做紧滑点保护
//  BNB-only:   移除 USDT 入金/做市/USDT→LP 等死代码，只保留 BNB 资金分配路径
// ============================================================
contract Treasury is Auth, TransientReentrancyGuard {
  using SafeERC20 for IERC20;
  using DexSwapper for IPancakeRouter;

  // 避坑: 以下常量与GlobalConfig.TREASURY_TARGET/REFILL_COOLDOWN必须保持同步,修改时需两处同时更新
  uint256 public constant TREASURY_TARGET = 80_000_000 * 1e18;
  // 设计意图: 8000万A币为恒定目标 — 低于此值自动从pair补币，高于则停止。维持国库流动性底池，确保reward payout和farmVault赎回有充足储备。
  uint256 public constant REFILL_COOLDOWN = 5 minutes; // 自动补库冷却期：5分钟内只补一次 / Auto-refill cooldown: only once per 5 minutes
  // 避坑: 冷却期5分钟防止MEV机器人反复触发补库套利，也防止gas浪费。
  uint256 public lastRefillTime; // 上次refill时间 / Last refill timestamp

  IAToken public aToken;
  IBToken public bToken;
  IERC20 public wbnb;
  IPancakeRouter public router;
  IPancakePair public aWbnbPair;

  address public insurancePool;
  address public bPool;
  address public farmVault;
  address public aStaking;

  // ── V21-fix: A/WBNB ratio 滑动窗口 (最近3个区块) / Sliding window for A/WBNB ratio (3 blocks) ──
  // 设计意图: 存储最近3个独特区块的 A-per-WBNB ratio (1e18精度)。
  // 用于 _doAddLp 的 MEV 防护: spot ratio 与平均ratio偏差 > 15% 时回退到平均ratio。
  // 避坑: uint256 足以容纳 uint112*1e18/uint112 = ratio (最大 ~5e33/1 ≈ 5e33)。
  uint64  private _lastRatioBlock;
  uint256 private _ratioHistory0; // 最老
  uint256 private _ratioHistory1;
  uint256 private _ratioHistory2; // 最新
  uint8   private _ratioFilledCount;

  uint256 internal constant RATIO_WINDOW_SIZE = 3;
  uint256 internal constant RATIO_STALE_BLOCKS = 10;
  uint256 internal constant MAX_DEVIATION_BP  = 1500; // 15%

  event TreasuryRefilled(uint256 amount, uint256 costWbnb);
  event LpAdded(uint256 aAmt, uint256 bnbAmt, uint256 lpAmt);
  event RewardPaid(address indexed to, uint256 amount);
  event SyncFailed(address pair);
  event EmergencyWithdrawn(address indexed token, address indexed to, uint256 amount);
  event EthWithdrawn(address indexed to, uint256 amount);
  // 设计意图: 赎回资金以 BNB 支付（BNB-only），usdtAmount 参数名保留兼容
  event TreasuryPayout(address indexed to, uint256 bnbAmount);
  event InsuranceFundsPulled(address indexed caller, address indexed token, uint256 amount);
  // V21-fix: ratio 快照更新事件
  event RatioSnapshotUpdated(uint64 indexed blockNumber, uint256 ratio);
  // M-7-fix: allocateDeposit 入口级汇总事件, 便于索引与审计追溯
  event DepositAllocated(address indexed user, uint256 bnbAmt, uint256 lpAmt);
  // 设计意图: LP 添加后未用完的 ATK/BNB dust 自动转发保险池用于做市, 零浪费
  event LpDustForwarded(address indexed to, uint256 aAmt, uint256 bnbAmt);

  // 设计意图: 构造函数注入所有外部依赖(IoC)。
  // 避坑: 零地址检查覆盖核心依赖; _insurancePool/_bPool 可通过 setter 更新;
  //       _wbnb/_router 无 setter, 部署时必须传入正确地址。
  constructor(
    address _aToken, address _bToken, address _wbnb,
    address _router, address _insurancePool, address _bPool
  ) Auth() {
    if (_aToken == address(0) || _bToken == address(0) || _wbnb == address(0) || _router == address(0)) revert Treasury_ZeroAddress();
    aToken = IAToken(_aToken);
    bToken = IBToken(_bToken);
    wbnb = IERC20(_wbnb);
    router = IPancakeRouter(_router);
    insurancePool = _insurancePool;
    bPool = _bPool;
  }

  function setFarmVault(address _v) external onlyOwner { if (_v == address(0)) revert Treasury_ZeroAddress(); farmVault = _v; }
  function setAStaking(address _s) external onlyOwner { if (_s == address(0)) revert Treasury_ZeroAddress(); aStaking = _s; }
  function setInsurancePool(address _p) external onlyOwner { if (_p == address(0)) revert Treasury_ZeroAddress(); insurancePool = _p; }
  function setBPool(address _p) external onlyOwner { if (_p == address(0)) revert Treasury_ZeroAddress(); bPool = _p; }
  function setPair(address _pair) external onlyOwner { if (_pair == address(0)) revert Treasury_ZeroAddress(); aWbnbPair = IPancakePair(_pair); }

  // 低于8000万则从 pair 中直接转移 A 币补充国库 / If below 80M, directly transfer A-coin from pair to refill treasury
  // pair 中 A 币减少 → A 币价格自然上涨，WBNB 留在 pair 增加流动性深度 / A-coin reduction in pair → A-coin price naturally rises, WBNB stays in pair to deepen liquidity
  // 设计意图: 手动触发补库，冷却期5分钟防止频繁操作。从pair直接提取A币而非swap，避免滑点损失且天然推高A币价格。
  // 避坑: 仅Owner可调用，冷却期未到静默返回不revert。
  function refillTreasury() external transientNonReentrant onlyOwner {
    if (block.timestamp < lastRefillTime + REFILL_COOLDOWN) return;
    uint256 bal = aToken.balanceOf(address(this));
    if (bal >= TREASURY_TARGET) return;
    // L-001 fix: CEI 顺序 — lastRefillTime 在外部调用前更新
    lastRefillTime = block.timestamp;
    _refillFromPair(TREASURY_TARGET - bal);
  }

  // 设计意图: BNB-only 的资金三分法 — 10%→B池(燃料BStaking奖励)，45%→insurancePool(做市生息)，45%→A/WBNB LP(LP归insurancePool)。
  // 避坑: 仅FarmVault可调用，防止任意地址直接入金绕过FarmVault的质押逻辑。
  function allocateDeposit(address user, uint256 bnbAmt, uint256 slippageBp)
    external payable transientNonReentrant returns (uint256 lpAmt)
  {
    if (msg.sender != farmVault) revert Treasury_Unauthorized();
    if (bnbAmt == 0) revert Treasury_ZeroAmount();
    if (msg.value != bnbAmt) revert Treasury_ValueMismatch();
    if (slippageBp == 0 || slippageBp > 9900) revert Treasury_BadSlippage(slippageBp);
    uint256 deadline = block.timestamp + 30 minutes;

    uint256 tenPct = Math.mulDiv(bnbAmt, 10, 100, Math.Rounding.Floor);
    _swapBnbToBAndSend(tenPct, slippageBp, deadline);         // 10% → B池
    uint256 fortyFivePct = Math.mulDiv(bnbAmt, 45, 100, Math.Rounding.Floor);
    // 45% BNB 直接转入 InsurancePool(赎回储备+自动做市生息)
    (bool insSuccess,) = insurancePool.call{value: fortyFivePct}("");
    if (!insSuccess) revert Treasury_TransferFailed();
    uint256 rest = bnbAmt - tenPct - fortyFivePct;            // 剩余45% → LP
    uint256 halfRest = rest / 2;
    lpAmt = _swapHalfBnbAndAddLp(halfRest, halfRest, slippageBp, deadline);

    emit DepositAllocated(user, bnbAmt, lpAmt);
  }

  // 设计意图: BNB→BToken两跳路径(BNB即WETH)，swap后的BToken发送到 CoreVault（farmVault）合约池。
  function _swapBnbToBAndSend(uint256 bnbAmt, uint256 slippageBp, uint256 deadline) private {
    if (bnbAmt == 0) return;
    address[] memory path = new address[](2);
    path[0] = router.WETH();
    path[1] = address(bToken);
    
    uint256 wbnbPerUsd = IAccounting(farmVault).getWbnbPerUsd();
    uint256 bPerUsd = IAccounting(farmVault).getBPerUsd();
    uint256 expectedB = 0;
    if (wbnbPerUsd > 0 && bPerUsd > 0) {
        expectedB = Math.mulDiv(bnbAmt, wbnbPerUsd, bPerUsd, Math.Rounding.Floor);
    } else {
        uint256[] memory amounts = router.getAmountsOut(bnbAmt, path);
        expectedB = amounts[amounts.length - 1];
    }
    uint256 minOut = Math.mulDiv(expectedB, 10000 - slippageBp, 10000, Math.Rounding.Floor);
    router.swapExactETHForTokens{value: bnbAmt}(minOut, path, farmVault, deadline);
  }

  // ════════════════════════════════════════════════════════════
  //  核心LP添加逻辑 — V21-fix: 动态滑点保护 (spot vs 3-block avg)
  // ════════════════════════════════════════════════════════════
  // 设计意图:
  //   1) 读取当前 A/WBNB pair 的 spot ratio (A-per-WBNB)
  //   2) 读取已维护的3区块平均 ratio (滑动窗口)
  //   3) 若 spot vs avg 偏差 > 15% → 回退到 avg ratio (防止闪电贷单区块操纵)
  //   4) 用 effective ratio 计算预期可得 aAmt
  //   5) minA/minB 基于预期值 + slippageBp(3%) 紧保护, 不再硬编码 15%
  //  设计边界: 这里的 effective ratio 是 LP 执行保护价, 只用于估算 addLiquidity 前的预期成交比例与最小可接受数量。
  //           它不是 CoreVault 的业务结算价, 也不是 AToken 的买入门控价。
  // 避坑: _updateRatioHistory 必须在 swap 之前调用, 捕获操纵前的真实储备。
  function _doAddLp(uint256 totalWbnb, uint256 slippageBp, uint256 deadline) private returns (uint256 lpAmt) {
    _updateRatioHistory();
    // V22-fix: 在 swap 之前捕获 effective ratio, 避免 swap 后 pool ratio 变化导致 expectedA 高估
    uint256 effectiveRatio = _getEffectiveRatio();
    uint256 wbnbHalf = totalWbnb / 2;
    uint256 wbnbForA = totalWbnb - wbnbHalf;
    uint256 aAmt = router.swapExactTokensForTokens(
      router.WETH(), address(aToken), wbnbForA, slippageBp, address(this), deadline
    );
    IERC20(address(aToken)).forceApprove(address(router), aAmt);
    wbnb.forceApprove(address(router), wbnbHalf);
    uint256 minA;
    uint256 minB;
    uint256 aUsed;
    uint256 bUsed;
    { // scope to avoid stack too deep in old codegen
      uint256 expectedA = effectiveRatio > 0
        ? Math.mulDiv(wbnbForA, effectiveRatio, 1e18, Math.Rounding.Floor)
        : aAmt;
      minA = Math.mulDiv(expectedA, uint256(10000) - slippageBp, 10000, Math.Rounding.Floor);
      minB = Math.mulDiv(wbnbHalf, uint256(10000) - slippageBp, 10000, Math.Rounding.Floor);
    }
    (aUsed, bUsed, lpAmt) = router.addLiquidity(
      address(aToken), address(wbnb), aAmt, wbnbHalf, minA, minB, insurancePool, deadline
    );
    emit LpAdded(aAmt, wbnbHalf, lpAmt);
    // 设计意图: 将 LP 添加后剩余的 ATK/WBNB dust 自动转发 insurancePool 做市, 零浪费
    uint256 aDust = aAmt > aUsed ? aAmt - aUsed : 0;
    uint256 bDust = wbnbHalf > bUsed ? wbnbHalf - bUsed : 0;
    if (aDust > 0) IERC20(address(aToken)).safeTransfer(insurancePool, aDust);
    if (bDust > 0) wbnb.safeTransfer(insurancePool, bDust);
    if (aDust > 0 || bDust > 0) emit LpDustForwarded(insurancePool, aDust, bDust);
  }

  // 设计意图: BNB版本的LP添加 — 与 _doAddLp 保持同等 3-block ratio 保护。
  // 使用 swapExactETHForTokens + addLiquidityETH,
  // 由 Router 内部处理 BNB→WBNB wrap, 省掉 Treasury 手动 wrap 和 approve WBNB 的开销.
  // Gas优化: 原方案 3 次外部调用(wrap + WBNB→A swap + addLiquidity), 现方案 2 次(ETH→A swap + addLiquidityETH), 省 ~66k gas.
  // 避坑: _updateRatioHistory 必须在 swap 之前调用, 捕获操纵前的真实储备。_getEffectiveRatio 用于计算 expectedA 和 minA, 与 _doAddLp 口径一致。
  // 设计边界: 这里的 effective ratio 是 LP 执行保护价, 与 _doAddLp 共用同一套 ratio 窗口, 不对 CoreVault 业务结算价或 AToken 门控价透传。
  // Stack-too-deep fix: 拆分 addLiquidityETH 调用到独立 helper, 减少 caller stack frame 占用
  function _swapHalfBnbAndAddLp(uint256 aHalfBnb, uint256 wbnbHalfBnb,
    uint256 slippageBp, uint256 deadline) private returns (uint256 lpAmt)
  {
    uint256 bnbForSwap = aHalfBnb;
    uint256 bnbForLp   = wbnbHalfBnb;

    _updateRatioHistory();
    // V22-fix: 在 swap 之前捕获 effective ratio, 避免 swap 后 pool ratio 变化导致 expectedA 高估
    uint256 er = _getEffectiveRatio();
    address[] memory path = new address[](2);
    path[0] = router.WETH();
    path[1] = address(aToken);
    uint256[] memory amounts = router.getAmountsOut(bnbForSwap, path);
    amounts = router.swapExactETHForTokens{value: bnbForSwap}(
      (amounts[1] * (uint256(10000) - slippageBp)) / 10000, path, address(this), deadline
    );
    uint256 aAmt = amounts[1];
    IERC20(address(aToken)).forceApprove(address(router), aAmt);
    uint256 ex = er > 0 ? Math.mulDiv(bnbForSwap, er, 1e18, Math.Rounding.Floor) : aAmt;
    lpAmt = _addEthLiquidity(aAmt, bnbForLp, ex, slippageBp, deadline);
    emit LpAdded(aAmt, bnbForLp, lpAmt);
  }

  /// @dev 独立 helper: 隔离 addLiquidityETH 调用, 解决 stack-too-deep
  /// @dev Router 只 safeTransferFrom 实际用量 aUsed, 多余 ATK 留 Treasury; ETH 退款也还给 Treasury.
  ///      两者的 dust 自动转发 insurancePool 做市, 零浪费.
  function _addEthLiquidity(uint256 aAmt, uint256 bnbForLp, uint256 expectedA,
    uint256 slippageBp, uint256 deadline) private returns (uint256 lpAmt)
  {
    uint256 mna = Math.mulDiv(expectedA, uint256(10000) - slippageBp, 10000, Math.Rounding.Floor);
    uint256 mnb = (bnbForLp * (uint256(10000) - slippageBp)) / 10000;
    uint256 aUsed;
    uint256 bnbUsed;
    (aUsed, bnbUsed, lpAmt) = router.addLiquidityETH{value: bnbForLp}(
      address(aToken), aAmt, mna, mnb, insurancePool, deadline
    );
    // 设计意图: Router 只从 Treasury pull aUsed ATK, 多余 ATK dust 留在 Treasury; ETH 退款也返回 Treasury.
    //          两者均自动转发 insurancePool 做市.
    uint256 aDust = aAmt > aUsed ? aAmt - aUsed : 0;
    if (aDust > 0) IERC20(address(aToken)).safeTransfer(insurancePool, aDust);
    uint256 ethDust = bnbForLp > bnbUsed ? bnbForLp - bnbUsed : 0;
    if (ethDust > 0) {
      (bool sent,) = payable(insurancePool).call{value: ethDust}("");
      require(sent, "Treasury: ETH forward failed");
    }
    if (aDust > 0 || ethDust > 0) emit LpDustForwarded(insurancePool, aDust, ethDust);
  }

  // 设计意图: 双调用者模式 — FarmVault无限制(赎回场景)，Owner按单笔5%上限且只能打给aStaking/bPool(奖励发放场景)。余额不足时自动从pair补币，支付后自动补库。
  // 避坑: cap计算基于当前余额而非固定值，防止国库被一次性掏空。先补后付再补的三段式确保支付成功。
  function payoutReward(address to, uint256 aAmt) external transientNonReentrant {
    bool isContractCaller = msg.sender == farmVault;
    if (!isContractCaller && msg.sender != owner()) revert Treasury_Unauthorized();
    // owner受限：单笔最多5%国库余额，且只能打给aStaking主池或bPool / Owner restricted: max 5% treasury balance per tx, only to aStaking pool or bPool
    if (!isContractCaller) {
      if (to != aStaking && to != bPool) revert Treasury_Unauthorized();
      uint256 balCheck = aToken.balanceOf(address(this));
      uint256 cap = balCheck / 20; // 5% = 1/20
      if (aAmt > cap) aAmt = cap;
    }
    uint256 bal = aToken.balanceOf(address(this));
    // 余额不足时先从 pair 补币 / If balance insufficient, refill from pair first
    if (aAmt > bal && address(aWbnbPair) != address(0)) {
      _refillFromPair(aAmt - bal);
      bal = aToken.balanceOf(address(this));
    }
    if (aAmt > bal) aAmt = bal; // 最终兜底：补完还不够则付全部余额
    if (aAmt > 0) {
      // M-6-fix: 使用 SafeERC20.safeTransfer 检查返回值, 防止失败静默
      IERC20(address(aToken)).safeTransfer(to, aAmt);
      emit RewardPaid(to, aAmt);
    }
    // 自动补库：每次支付后检查，冷却期+低于目标→自动从pair补充 / Auto-refill: check after every payout, cooldown + below target → auto refill from pair
    _autoRefill();
  }

  // 从 pair 直接转移 A 币补国库，WBNB 留存 pair → A 价格上涨 / Directly transfer A-coin from pair to refill treasury, WBNB stays in pair → A price rises
  // 设计意图: 不通过swap而是直接transferFromPair提取A币，绕过swap税和滑点。WBNB留在pair中使A币相对WBNB变稀缺，天然推高A币价格。单次最多提取pair储备的5%防止价格冲击。
  // 避坑: transferFromPair后必须sync()更新pair内部储备数据，否则后续swap会使用过期价格导致套利。sync失败时仅emit事件不revert，因为A币已转移成功，sync失败不影响国库安全。
  function _refillFromPair(uint256 need) private {
    if (need == 0 || address(aWbnbPair) == address(0)) return;
    uint256 bal = aToken.balanceOf(address(this));
    if (bal >= TREASURY_TARGET) return; // 已达目标不补 / Already at target, skip refill
    uint256 gap = TREASURY_TARGET - bal;
    uint256 target = need > gap ? gap : need; // 不超过缺口 / Not exceeding the gap
    (uint112 r0, uint112 r1,) = aWbnbPair.getReserves();
    address t0 = aWbnbPair.token0();
    uint256 aR = t0 == address(aToken) ? uint256(r0) : uint256(r1);
    if (aR == 0) return;
    // 单次最多取 pair A 储备的 5% / Max 5% of pair A reserves per tx
    uint256 maxTake = aR / 20;
    if (target > maxTake) target = maxTake;
    if (target == 0) return;
    // 从 pair 直接转移 A 币（super._transfer 绕过 allowance + 税），sync 更新储备 / Directly transfer A from pair (super._transfer bypasses allowance + tax), sync updates reserves
    aToken.transferFromPair(address(this), target);
    try aWbnbPair.sync() {} catch { emit SyncFailed(address(aWbnbPair)); }
    emit TreasuryRefilled(target, 0);
  }

  // 自动补库：payoutReward后触发，冷却期5分钟 + 低于8000万 → 从pair补币 / Auto-refill: triggered after payoutReward, 5-min cooldown + below 80M → refill from pair
  // 设计意图: 每次奖励支付后自动维持8000万储备底线。不单独暴露为public，仅在payoutReward内部调用。
  // 避坑: 冷却期防止频繁补库导致的gas浪费和价格冲击。
  function _autoRefill() private {
    if (block.timestamp < lastRefillTime + REFILL_COOLDOWN) return;
    uint256 bal = aToken.balanceOf(address(this));
    if (bal >= TREASURY_TARGET) return;
    // H-1-fix(CEI): lastRefillTime 必须在外部调用 _refillFromPair 之前更新，保证 CEI 顺序正确
    lastRefillTime = block.timestamp;
    _refillFromPair(TREASURY_TARGET - bal);
  }

  // ── V21-fix: A/WBNB ratio 滑动窗口管理 ──

  // 设计意图: 任何人可调, keeper 定期触发, _doAddLp 内部自动调。
  // 避坑: 同区块多次调用只生效一次。
  // Secure: transientNonReentrant 防止通过 treasury.call{value:} 回调篡改 ratio 窗口。
  //         攻击路径: payoutBnb → withdrawReserve → treasury.call → receive() → updateRatioSnapshot()
  function updateRatioSnapshot() external transientNonReentrant {
    _updateRatioHistory();
  }

  // 设计意图: 读取 pair 当前 A/WBNB ratio (A-per-WBNB, 1e18 精度)
  function _readSpotRatio() private view returns (uint256) {
    if (address(aWbnbPair) == address(0)) return 0;
    (uint112 r0, uint112 r1,) = aWbnbPair.getReserves();
    if (r0 == 0 || r1 == 0) return 0;
    address t0 = aWbnbPair.token0();
    uint256 aR = t0 == address(aToken) ? uint256(r0) : uint256(r1);
    uint256 wR = t0 == address(aToken) ? uint256(r1) : uint256(r0);
    return Math.mulDiv(aR, 1e18, wR, Math.Rounding.Floor);
  }

  // 设计意图: 更新3区块 ratio 滑动窗口。新区块写入, 同区块跳过。
  // 避坑: 必须传入当前储备值(外部读取), 避免在 pair 储备更新后重复读取过时值。
  // V22-fix: 若窗口超过 RATIO_STALE_BLOCKS(10 区块)未更新, 视为数据过期, 重置窗口(填充计数=1),
  //          避免陈旧数据导致 avg ratio 严重偏离当前 spot, 进而使 _getEffectiveRatio 返回虚高的 avg ratio。
  function _updateRatioHistory() private {
    if (address(aWbnbPair) == address(0)) return;
    if (block.number == _lastRatioBlock) return;
    uint256 ratio = _readSpotRatio();
    // 窗口过期: 重置而非平移, 丢弃陈旧历史数据
    if (block.number - _lastRatioBlock > RATIO_STALE_BLOCKS) {
      _ratioHistory0 = 0;
      _ratioHistory1 = 0;
      _ratioHistory2 = ratio;
      _ratioFilledCount = 1;
    } else {
      _ratioHistory0 = _ratioHistory1;
      _ratioHistory1 = _ratioHistory2;
      _ratioHistory2 = ratio;
      if (_ratioFilledCount < RATIO_WINDOW_SIZE) _ratioFilledCount++;
    }
    _lastRatioBlock = uint64(block.number);
    emit RatioSnapshotUpdated(_lastRatioBlock, ratio);
  }

  // 设计意图: 计算3区块平均 ratio。
  // 避坑: 从未更新时返回 0; 超过 RATIO_STALE_BLOCKS(10) 区块未更新则回退到当前 spot。
  function _getAvgRatio() private view returns (uint256) {
    if (_ratioFilledCount == 0) return 0;
    if (block.number - _lastRatioBlock > RATIO_STALE_BLOCKS) return _readSpotRatio();
    uint256 sum = _ratioHistory0 + _ratioHistory1 + _ratioHistory2;
    return sum / _ratioFilledCount;
  }

  // 设计意图: 计算偏差 (bp)。返回 0 当 avg=0。
  function _deviationBp(uint256 spot, uint256 avg) private pure returns (uint256) {
    if (avg == 0) return 0;
    uint256 diff = spot > avg ? spot - avg : avg - spot;
    return diff * 10000 / avg;
  }

  // 设计意图: 返回 effective A/WBNB ratio (A-per-WBNB, 1e18精度)。
  //   规则: spot 偏差 <= 15% → 用 spot; 偏差 > 15% → 回退到 avg。
  //   当 avg 不可用(未初始化)时用 spot。
  //  设计边界: 这是 Treasury 内部 LP 执行保护 ratio, 不向 CoreVault 的业务结算或 AToken 买入门控透传。
  function _getEffectiveRatio() private view returns (uint256) {
    uint256 spotRatio = _readSpotRatio();
    if (spotRatio == 0) return 0;
    uint256 avgRatio = _getAvgRatio();
    if (avgRatio == 0) return spotRatio;
    return _deviationBp(spotRatio, avgRatio) > MAX_DEVIATION_BP ? avgRatio : spotRatio;
  }

  // ── 公开视图函数 ──
  // 设计意图: 返回当前 spot ratio (A-per-WBNB), 3-block avg ratio, 偏差(bp), effective ratio。
  function getRatioInfo() external view returns (
    uint256 spotRatio, uint256 avgRatio, uint256 deviationBp, uint256 effectiveRatio
  ) {
    spotRatio = _readSpotRatio();
    avgRatio = _getAvgRatio();
    deviationBp = _deviationBp(spotRatio, avgRatio);
    effectiveRatio = _getEffectiveRatio();
  }

  // 获取 A/WBNB 汇率（1 WBNB = ? A，1e18 精度），从 pair reserves 直接读取 / Get A/WBNB rate (1 WBNB = ? A, 1e18 precision), read directly from pair reserves
  // 设计意图: 直接从pair储备计算A/WBNB汇率，无外部依赖，零Gas(view函数)。用于前端显示和计算。
  // 注意: 此函数返回 A_per_WBNB (A币对WBNB的现货汇率)，不是A_per_USD。
  //       A_per_USD 请通过 CoreVault.getAPerUsd() (IAccounting 接口) 获取。
  function getAPerWbnb() external view returns (uint256) {
    if (address(aWbnbPair) == address(0)) return 0;
    (uint112 r0, uint112 r1,) = aWbnbPair.getReserves();
    address t0 = aWbnbPair.token0();
    uint256 aR = t0 == address(aToken) ? r0 : r1;
    uint256 wbnbR = t0 == address(aToken) ? r1 : r0;
    if (aR == 0 || wbnbR == 0) return 0;
    // 1 WBNB = aR / wbnbR A  (1e18 精度) / 1 WBNB = aR / wbnbR A (1e18 precision)
    return Math.mulDiv(aR, 1e18, wbnbR, Math.Rounding.Floor);
  }

  /// @notice 以 BNB 支付赎回本金（替代原 payoutFromTreasury USDT 路径，已清理）
  /// @dev   国库 BNB 不足时自动从保险池拉取差额; 仅 farmVault 可调用
  function payoutBnb(address to, uint256 bnbAmount) external transientNonReentrant {
    if (msg.sender != farmVault) revert Treasury_Unauthorized();
    if (bnbAmount == 0) return;
    uint256 balance = address(this).balance;
    if (balance < bnbAmount) {
      uint256 deficit = bnbAmount - balance;
      uint256 insuranceBal = address(insurancePool).balance;
      uint256 toPull = deficit < insuranceBal ? deficit : insuranceBal;
      if (toPull > 0) {
        IInsurancePool(insurancePool).withdrawReserve(address(0), toPull);
      }
    }
    balance = address(this).balance;
    if (balance < bnbAmount) revert Treasury_ReserveInsufficient(bnbAmount, balance);
    (bool success,) = to.call{value: bnbAmount}("");
    if (!success) revert Treasury_TransferFailed();
    emit TreasuryPayout(to, bnbAmount);
  }

  /// @notice 从保险池拉取指定资产到 Treasury（通用函数, 支持 ERC20 + 原生 BNB）
  /// @param token  代币地址（ERC20, 或 address(0) 表示原生 BNB）
  /// @param amount 拉取数量
  /// @dev 通过 InsurancePool.withdrawReserve 直接拉取，无需 approve
  function pullFromInsurancePool(address token, uint256 amount) external transientNonReentrant {
    if (msg.sender != farmVault && msg.sender != owner()) revert Treasury_Unauthorized();
    if (amount == 0) revert Treasury_ZeroAmount();
    uint256 toPull;
    if (token == address(0)) {
      uint256 insuranceBal = address(insurancePool).balance;
      toPull = amount < insuranceBal ? amount : insuranceBal;
      if (toPull == 0) revert Treasury_ZeroAmount();
      IInsurancePool(insurancePool).withdrawReserve(address(0), toPull);
    } else {
      uint256 insuranceBal = IERC20(token).balanceOf(insurancePool);
      toPull = amount < insuranceBal ? amount : insuranceBal;
      if (toPull == 0) revert Treasury_ZeroAmount();
      IInsurancePool(insurancePool).withdrawReserve(token, toPull);
    }
    emit InsuranceFundsPulled(msg.sender, token, toPull);
  }

  // ── 紧急提款 ──

  // 设计意图: owner 紧急提款 — A 代币为协议核心储备(8000万恒定)硬锁不可提取, 其他任意 ERC20/原生 BNB 均可由 owner 提走。
  // 避坑: A 代币黑名单硬编码在提款路径, 确保国库 A 币储备不被挪用, 即使 owner 被盗也无法转走 A 币。
  function emergencyWithdraw(address token, address to, uint256 amount) external onlyOwner {
    if (to == address(0)) revert Treasury_ZeroAddress();
    if (token == address(aToken)) revert Treasury_AProtected(); // A 币硬锁
    IERC20(token).safeTransfer(to, amount);
    emit EmergencyWithdrawn(token, to, amount);
  }

  // 设计意图: 提取合约中的原生 BNB(入金 wrap 前的残留、MEV 退款、误转)。仅 owner 可调用。
  // 避坑: BNB 非 A 代币, 属于可提取范围; 与 emergencyWithdraw 权限对齐统一归 owner。
  function withdrawEth(address to, uint256 amount) external onlyOwner transientNonReentrant {
    if (to == address(0)) revert Treasury_ZeroAddress();
    (bool ok,) = to.call{value: amount}("");
    if (!ok) revert Treasury_WithdrawFailed();
    emit EthWithdrawn(to, amount);
  }

  receive() external payable {}

  error Treasury_ZeroAddress();
  error Treasury_ZeroAmount();
  error Treasury_WrapFailed();
  error Treasury_Unauthorized();
  error Treasury_WithdrawFailed();
  error Treasury_AProtected(); // A 代币硬锁, 不可经 emergencyWithdraw 提取
  // 设计意图: 国库 BNB 储备不足时显式报错 — 绝不让赎回静默失败
  error Treasury_ReserveInsufficient(uint256 required, uint256 balance);
  error Treasury_TransferFailed();
  error Treasury_ValueMismatch();
  error Treasury_BadSlippage(uint256 bp);
}
// 0xFACEB00C - treasury with auto-refill / 国库自动补币系统
// V21-fix: _doAddLp 动态滑点 — spot vs 3-block avg ratio, 偏差>15%回退到avg
// BNB-only: 移除 USDT 死代码, 只保留 BNB 资金分配路径
