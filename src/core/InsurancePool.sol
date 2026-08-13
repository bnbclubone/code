// SPDX-License-Identifier: MIT
pragma solidity 0.8.24;

import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {SafeERC20} from "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";
import {ReentrancyGuard} from "@openzeppelin/contracts/utils/ReentrancyGuard.sol";
import {Auth} from "../access/Auth.sol";
import {IAccounting} from "../interfaces/IAccounting.sol";
import {IPancakeRouter, IPancakePair} from "../interfaces/IPancake.sol";

// ── 自动护盘/砸盘保险池（纯 BNB 版） ──
// 设计意图: 24h周期(8AM UTC+8开盘价), 自动计算方向与金额; 不设紧急暂停中心化后门
// V2-BNB-only: 移除 USDT 依赖, 护盘资金全用 BNB 计算与兑换
contract InsurancePool is Auth, ReentrancyGuard {
    using SafeERC20 for IERC20;

    // ── 外部依赖 ──
    IERC20 public aToken;
    IPancakeRouter public router;
    IPancakePair public aWbnbPair;
    IPancakePair public wbnbUsdtPair;
    IAccounting public accounting;
    address public treasury;

    // ── 日内参考价 ──
    uint256 public dailyRefPrice;
    uint256 public refPeriodStart;

    // ── 护盘跟踪（多笔熔断） ──
    uint256 public lastBuyAt;
    uint256 public todayBuyBnbUsed;
    uint256 public todayMaxBuyBudget;
    uint32 public todayBuyDay;
    bool public todayBuyFinished;
    uint32 public todaySellDay;

    // ── 可调参数（打包存储优化） ──
    uint48 public buyCooldown;
    uint48 public slippageBp;
    uint256 public maxBnbPerOrder;

    // ── 参数时间锁 ──
    uint256 private _pendingSlippageBp;
    uint256 private _pendingCooldown;
    uint256 private _pendingMaxBnb;
    uint256 private _pendingAt;

    // ── 固定参数 ──
    uint256 private constant BP = 10000;
    uint256 private constant BUY_TRIGGER_DROP_BP = 1000;
    uint256 private constant BUY_TARGET_DROP_BP = 500;
    uint256 private constant POOL_BUDGET_BP = 500;
    uint256 private constant SELL_TRIGGER_RISE_BP = 1000;
    uint256 private constant SELL_TARGET_RISE_BP = 300;
    uint256 private constant TIMELOCK_DELAY = 2 days;
    uint256 private constant SLIPPAGE_MAX_BP = 5000;
    // BNB→ATK 单跳 0.25% fee, 3% buffer 覆盖波动
    uint256 private constant SWAP_BUFFER_BP = 10300;

    // ── 事件 ──
    event DailyReferenceUpdated(uint256 price, uint256 periodStart);
    event BuyExecuted(uint256 bnbAmount, uint256 aReceived);
    event SellExecuted(uint256 aTokenAmount, uint256 bnbReceived);
    event ParamsProposed(uint256 slippageBp, uint256 buyCooldown, uint256 maxBnbPerOrder, uint256 executeAt);
    event ParamsExecuted(uint256 slippageBp, uint256 buyCooldown, uint256 maxBnbPerOrder);
    event ParamsCancelled();
    event TreasurySet(address indexed treasury);
    event ReserveWithdrawn(address indexed token, address indexed to, uint256 amount);

    // ── 自定义错误 ──
    error InsPool_ZeroAddress();
    error InsPool_ZeroPrice();
    error InsPool_RefNotSet();
    error InsPool_NoDip();
    error InsPool_NoPump();
    error InsPool_Cooldown();
    error InsPool_CapReached();
    error InsPool_BuyFinished();
    error InsPool_NoAToken();
    error InsPool_CalcZero();
    error InsPool_SoldToday();
    error InsPool_Unauthorized();
    error InsPool_BadSlippage();
    error InsPool_PendingNone();
    error InsPool_TimelockPending();
    error InsPool_SweepZero();
    error InsPool_TransferFailed();

    constructor(
        address _aToken, address _router,
        address _aWbnbPair, address _accounting
    ) Auth() {
        if (_aToken == address(0) || _router == address(0))
            revert InsPool_ZeroAddress();
        aToken = IERC20(_aToken);
        router = IPancakeRouter(_router);
        if (_aWbnbPair != address(0)) aWbnbPair = IPancakePair(_aWbnbPair);
        if (_accounting != address(0)) accounting = IAccounting(_accounting);
        slippageBp = 500;
        buyCooldown = 5 minutes;
        maxBnbPerOrder = 1000 * 1e18;
    }

    // ── 公开执行入口 ──

    function updateDailyReference() external nonReentrant { _autoRef(); }

    function executeBuy() external nonReentrant {
        _autoRef();
        if (todayBuyFinished) revert InsPool_BuyFinished();
        uint256 curPrice = _getPrice();
        if (curPrice >= dailyRefPrice) revert InsPool_NoDip();
        if (block.timestamp < lastBuyAt + buyCooldown) revert InsPool_Cooldown();

        uint32 day = uint32(block.timestamp / 86400);
        if (day != todayBuyDay) _resetBuyDay();

        uint256 dropBp = (dailyRefPrice - curPrice) * BP / dailyRefPrice;
        if (dropBp < BUY_TRIGGER_DROP_BP) revert InsPool_NoDip();

        uint256 targetPrice = dailyRefPrice * (BP - BUY_TARGET_DROP_BP) / BP;
        if (curPrice >= targetPrice) { todayBuyFinished = true; return; }

        uint256 amount = _calcBuyCap(targetPrice);
        if (amount == 0) revert InsPool_CalcZero();

        // CEI
        lastBuyAt = block.timestamp;
        todayBuyBnbUsed += amount;
        if (todayBuyBnbUsed >= todayMaxBuyBudget) todayBuyFinished = true;

        uint256 received = _swapBnbForAToken(amount);

        if (_getPrice() >= targetPrice) todayBuyFinished = true;
        emit BuyExecuted(amount, received);
    }

    function executeSell() external nonReentrant {
        _autoRef();
        uint256 curPrice = _getPrice();
        if (curPrice <= dailyRefPrice) revert InsPool_NoPump();
        uint256 dev = (curPrice - dailyRefPrice) * BP / dailyRefPrice;
        if (dev < SELL_TRIGGER_RISE_BP) revert InsPool_NoPump();

        uint32 day = uint32(block.timestamp / 86400);
        if (day == todaySellDay) revert InsPool_SoldToday();

        uint256 aHeld = aToken.balanceOf(address(this));
        if (aHeld == 0) revert InsPool_NoAToken();

        uint256 toSell = _calcSellAmount(curPrice);
        if (toSell > aHeld) toSell = aHeld;
        if (toSell == 0) revert InsPool_CalcZero();

        todaySellDay = day;
        uint256 received = _swapATokenForBnb(toSell);
        emit SellExecuted(toSell, received);
    }

    // ── 国库提款（仅国库可调, 支持原生 BNB + 任意 ERC20） ──
    function withdrawReserve(address token, uint256 amount) external nonReentrant {
        if (msg.sender != treasury) revert InsPool_Unauthorized();
        if (amount == 0) return;
        if (token == address(0)) {
            (bool success,) = treasury.call{value: amount}("");
            if (!success) revert InsPool_TransferFailed();
        } else {
            IERC20(token).safeTransfer(treasury, amount);
        }
        emit ReserveWithdrawn(token, treasury, amount);
    }

    // ── 内部 ──

    /// @dev 重置买入日状态 + 快照预算（纯 BNB, 不再 sweep 换 USDT）
    function _resetBuyDay() internal {
        todayBuyDay = uint32(block.timestamp / 86400);
        todayBuyBnbUsed = 0;
        todayMaxBuyBudget = 0;
        todayBuyFinished = false;
        lastBuyAt = 0;
        uint256 poolBal = address(this).balance;
        todayMaxBuyBudget = poolBal * POOL_BUDGET_BP / BP;
        if (todayMaxBuyBudget == 0) revert InsPool_CapReached();
    }

    /// @dev CPMM 精算买入量 + 熔断裁剪（返回 BNB 数量）
    function _calcBuyCap(uint256 targetPrice) internal returns (uint256 amount) {
        uint256 bnbNeeded = _calcBuyAmount(targetPrice);
        uint256 remaining = todayMaxBuyBudget > todayBuyBnbUsed ? todayMaxBuyBudget - todayBuyBnbUsed : 0;
        if (remaining == 0) return 0;
        amount = bnbNeeded;
        if (amount > maxBnbPerOrder) amount = maxBnbPerOrder;
        if (amount > remaining) amount = remaining;
        uint256 bnbHeld = address(this).balance;
        if (amount > bnbHeld) amount = bnbHeld;
    }

    /// @dev 自动参考价维护（零 keeper）— 直接读 A/WBNB pair 储备量计算实时价格
    function _autoRef() internal {
        uint256 ps = _currentPeriodStart();
        if (dailyRefPrice != 0 && ps <= refPeriodStart) return;
        uint256 price = _getPairPrice();
        dailyRefPrice = price;
        refPeriodStart = ps;
        emit DailyReferenceUpdated(price, ps);
    }

    function _getPrice() internal returns (uint256) {
        return _getPairPrice();
    }

    /// @dev 通过 A/WBNB pair + WBNB/USDT pair 实时计算 ATK/USD 价格，零外部依赖
    function _getPairPrice() internal view returns (uint256) {
        uint256 wbnbPerUsd = _getWbnbPerUsd();
        if (wbnbPerUsd == 0) revert InsPool_ZeroPrice();
        (uint112 r0, uint112 r1,) = aWbnbPair.getReserves();
        address t0 = aWbnbPair.token0();
        uint256 rA = t0 == address(aToken) ? uint256(r0) : uint256(r1);
        uint256 rW = t0 == address(aToken) ? uint256(r1) : uint256(r0);
        if (rA == 0 || rW == 0) revert InsPool_ZeroPrice();
        return rA * wbnbPerUsd / rW; // ATK per USD
    }

    /// @dev 通过 WBNB/USDT pair 储备量计算 WBNB per USD（USDT=18 decimals, ≈USD）
    function _getWbnbPerUsd() internal view returns (uint256) {
        if (address(wbnbUsdtPair) == address(0)) return 0;
        (uint112 r0, uint112 r1,) = wbnbUsdtPair.getReserves();
        if (r0 == 0 || r1 == 0) return 0;
        address weth = router.WETH();
        // WBNB 在 pair 中可能是 token0 或 token1
        // WBNB_per_USD = WBNB_reserve * 1e18 / USDT_reserve
        if (wbnbUsdtPair.token0() == weth) {
            return uint256(r0) * 1e18 / uint256(r1);
        } else {
            return uint256(r1) * 1e18 / uint256(r0);
        }
    }

    /// @dev CPMM 精算: 拉到 targetPrice 所需 BNB（直接返回 BNB wei）
    function _calcBuyAmount(uint256 targetPrice) internal view returns (uint256 bnbNeeded) {
        uint256 wbnbPerUsd = _getWbnbPerUsd();
        if (wbnbPerUsd == 0) return 0;
        uint256 targetWbnb = targetPrice * wbnbPerUsd / 1e18;
        (uint112 r0, uint112 r1,) = aWbnbPair.getReserves();
        address t0 = aWbnbPair.token0();
        uint256 rA = t0 == address(aToken) ? uint256(r0) : uint256(r1);
        uint256 rW = t0 == address(aToken) ? uint256(r1) : uint256(r0);
        if (rA == 0 || rW == 0) return 0;
        uint256 curPriceWbnb = rW * 1e18 / rA;
        if (targetWbnb <= curPriceWbnb) return 0;
        uint256 ratio = targetWbnb * 1e18 / curPriceWbnb;
        uint256 sqrtRatio = _sqrt(ratio);
        if (sqrtRatio <= 1e9) return 0;
        // Δw = rW × (sqrt(ratio)-1), +3% buffer 覆盖单跳(BNB→ATK)费用
        bnbNeeded = rW * (sqrtRatio - 1e9) / 1e9 * SWAP_BUFFER_BP / BP;
    }

    /// @dev CPMM 精算: 从 curPrice 压到 ref+3% 所需 ATK
    function _calcSellAmount(uint256 curPrice) internal view returns (uint256) {
        uint256 wbnbPerUsd = _getWbnbPerUsd();
        if (wbnbPerUsd == 0) return 0;
        uint256 targetWbnb = dailyRefPrice * (BP + SELL_TARGET_RISE_BP) / BP * wbnbPerUsd / 1e18;
        (uint112 r0, uint112 r1,) = aWbnbPair.getReserves();
        address t0 = aWbnbPair.token0();
        uint256 aR = t0 == address(aToken) ? uint256(r0) : uint256(r1);
        uint256 wR = t0 == address(aToken) ? uint256(r1) : uint256(r0);
        if (aR == 0 || wR == 0) return 0;
        uint256 curPriceWbnb = wR * 1e18 / aR;
        if (curPriceWbnb <= targetWbnb) return 0;
        uint256 ratio = curPriceWbnb * 1e18 / targetWbnb;
        uint256 sqrtRatio = _sqrt(ratio);
        if (sqrtRatio <= 1e9) return 0;
        return aR * (sqrtRatio - 1e9) / 1e9;
    }

    /// @dev BNB → ATK 护盘买入（swapExactETHForTokens 2跳，直接 router 报价）
    function _swapBnbForAToken(uint256 amount) internal returns (uint256) {
        address weth = router.WETH();
        address[] memory path = new address[](2);
        path[0] = weth;
        path[1] = address(aToken);

        uint256[] memory amounts = router.getAmountsOut(amount, path);
        uint256 expectedA = amounts[amounts.length - 1];
        uint256 minOut = expectedA * (BP - slippageBp) / BP;

        if (minOut == 0) revert InsPool_SweepZero();
        uint256[] memory result = router.swapExactETHForTokens{value: amount}(minOut, path, address(this), block.timestamp + 30 minutes);
        return result[result.length - 1];
    }

    /// @dev ATK → BNB 砸盘卖出（swapExactTokensForETH 2跳，直接 router 报价）
    function _swapATokenForBnb(uint256 amount) internal returns (uint256) {
        address weth = router.WETH();
        aToken.forceApprove(address(router), amount);
        address[] memory path = new address[](2);
        path[0] = address(aToken);
        path[1] = weth;

        uint256[] memory amounts = router.getAmountsOut(amount, path);
        uint256 expectedBnb = amounts[amounts.length - 1];
        uint256 minOut = expectedBnb * (BP - slippageBp) / BP;

        if (minOut == 0) revert InsPool_SweepZero();
        uint256[] memory result = router.swapExactTokensForETH(amount, minOut, path, address(this), block.timestamp + 30 minutes);
        return result[result.length - 1];
    }

    function _currentPeriodStart() internal view returns (uint256) {
        return (block.timestamp / 86400) * 86400;
    }

    function _sqrt(uint256 x) internal pure returns (uint256 y) {
        if (x == 0) return 0;
        uint256 z = (x + 1) / 2;
        y = x;
        while (z < y) { y = z; z = (x / z + z) / 2; }
    }

    // ── 管理员: 参数时间锁 ──

    function proposeParams(uint256 _slippageBp, uint256 _buyCooldown, uint256 _maxBnbPerOrder) external onlyOwner {
        if (_slippageBp == 0 || _slippageBp > SLIPPAGE_MAX_BP) revert InsPool_BadSlippage();
        _pendingSlippageBp = _slippageBp;
        _pendingCooldown = _buyCooldown;
        _pendingMaxBnb = _maxBnbPerOrder;
        _pendingAt = block.timestamp;
        emit ParamsProposed(_slippageBp, _buyCooldown, _maxBnbPerOrder, block.timestamp + TIMELOCK_DELAY);
    }

    function executeParams() external onlyOwner {
        if (_pendingAt == 0) revert InsPool_PendingNone();
        if (block.timestamp < _pendingAt + TIMELOCK_DELAY) revert InsPool_TimelockPending();
        slippageBp = uint48(_pendingSlippageBp);
        buyCooldown = uint48(_pendingCooldown);
        maxBnbPerOrder = _pendingMaxBnb;
        _pendingAt = 0;
        emit ParamsExecuted(_pendingSlippageBp, _pendingCooldown, _pendingMaxBnb);
    }

    function cancelParams() external onlyOwner {
        _pendingAt = 0;
        emit ParamsCancelled();
    }

    // ── 管理员: 其他 ──

    function emergencyWithdrawToken(address token, address to, uint256 amount) external onlyOwner {
        if (to == address(0)) revert InsPool_ZeroAddress();
        if (token == address(0)) {
            (bool ok,) = to.call{value: amount}("");
            if (!ok) revert InsPool_TransferFailed();
        } else {
            IERC20(token).safeTransfer(to, amount);
        }
    }

    function setAWbnbPair(address _pair) external onlyOwner {
        if (_pair == address(0)) revert InsPool_ZeroAddress();
        aWbnbPair = IPancakePair(_pair);
    }

    function setWbnbUsdtPair(address _pair) external onlyOwner {
        wbnbUsdtPair = IPancakePair(_pair);
    }

    function setAccounting(address _accounting) external onlyOwner {
        if (_accounting == address(0)) revert InsPool_ZeroAddress();
        accounting = IAccounting(_accounting);
    }

    function setTreasury(address _treasury) external onlyOwner {
        if (_treasury == address(0)) revert InsPool_ZeroAddress();
        treasury = _treasury;
        emit TreasurySet(_treasury);
    }

    receive() external payable {}
}
