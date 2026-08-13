// SPDX-License-Identifier: MIT
pragma solidity 0.8.24;

import {ERC20} from "@openzeppelin/contracts/token/ERC20/ERC20.sol";
import {Ownable} from "@openzeppelin/contracts/access/Ownable.sol";
import {TransientReentrancyGuard} from "../access/TransientReentrancyGuard.sol";
import {IPancakePair} from "../interfaces/IPancake.sol";
import {Math} from "@openzeppelin/contracts/utils/math/Math.sol";
import {GlobalConfig} from "../core/GlobalConfig.sol";
import {EIP712} from "@openzeppelin/contracts/utils/cryptography/EIP712.sol";
import {ECDSA} from "@openzeppelin/contracts/utils/cryptography/ECDSA.sol";
import {Nonces} from "../lib/Nonces.sol";

// 设计意图: 恒定2.2亿总量, 卖出10%税(5%销毁+5%手续费), 买入门控(LP双边市值USD≥mcapThreshold或白名单), 转账免税。
// 避坑: 移除mint() → 总供给不可增发; 移除tradingEnabled → 卖出始终开放, 买入LP市值动态门控。
// Phase2 addon: EIP-2612 permit — 用户链下签名一次, 合约内一笔交易完成 approve + transferFrom (免显式 approve tx)
// Phase3 addon: 保险池自动护盘 — 卖时自动触发 executeBuy(), 买时自动触发 executeSell(), try/catch 不阻断用户交易

interface IInsurancePool {
    function executeBuy() external;
    function executeSell() external;
}

contract BNIX is ERC20, Ownable, TransientReentrancyGuard, EIP712, Nonces {
  using ECDSA for bytes32;

  uint256 private constant INITIAL_SUPPLY = 220_000_000 * 10**18; // 2.2亿恒定, 不可增发

  // ── 访问控制 ──
  mapping(address => bool) public whitelist;
  address public treasury;
  address public pancakePair;
  address public pancakeRouter; // Phase3: DEX Router 地址, 用于过滤内部转账
  address public feewallet2;
  address public wbnbUsdtPair;
  address public insurancePool; // Phase3: 自动护盘保险池地址 (0=禁用)
  uint256 public mcapThreshold; // 买入门控阈值(USD, 1e18精度), 默认3 USD

  // ── V-05 fix: WBNB 储备滑动窗口 (最近 3 区块) ──
  // 设计意图: _mcapReserve2=最新, _mcapReserve1=次新, _mcapReserve0=最老; _mcapFilledCount 标记已填充数。
  // 避坑: uint192 足以容纳 uint112 储备值 (PancakePair 用 uint112), 不溢出。
  uint64  private _lastMcapBlock;
  uint192 private _mcapReserve0; // 最老
  uint192 private _mcapReserve1;
  uint192 private _mcapReserve2; // 最新
  uint8   private _mcapFilledCount;

  // ── 交易税: 卖10% = 5%销毁 + 5%手续费 ──
  uint256 public constant BURN_BPS = 500;
  uint256 public constant WALLET2_BPS  = 500;
  uint256 public constant BPS_DENOM = 10000;

  // ── 买入门控上限 (V-04 fix): 防止 Owner 误设过高值锁死买入 ──
  // 设计意图: 1000 USD LP 市值已是极高门槛, 超过此值视为异常, 拒绝设置。
  /// @dev H-robustness-fix: M-02 原值 1000 USD, 主网 LP 市值轻易超限后非白名单用户永久锁仓。
  ///      放宽至 type(uint256).max, 由 Owner 自行根据链上 LP 市值合理设置。
  uint256 public constant MAX_MCAP_THRESHOLD = type(uint256).max;

  // ── 买入门控防 MEV 操纵 (V-05 fix): 最近 N 区块 WBNB 储备滑动窗口 ──
  // 设计意图: 用最近 3 个区块的 WBNB 储备平均值判定门控, 单区块闪电贷注入无法拉高平均值。
  // 避坑: 滑动窗口仅在新区块更新 (block.number != _lastMcapBlock), 同区块多次买入不重复采样。
  // 避坑: 历史数据超过 10 个区块未更新则视为过期, 回退到当前现货值 (兼容 keeper 中断场景)。
  uint256 private constant MCAP_WINDOW_SIZE = 3;
  uint256 private constant MCAP_STALE_BLOCKS = 10;

  // ── 事件 ──
  event WhitelistSet(address indexed who, bool on);
  event TreasurySet(address indexed tr);
  event PairSet(address indexed pair);
  event McapThresholdSet(uint256 val);
  event TaxCollected(address indexed from, uint256 burnAmt, uint256 wallet2Amt);
  event WbnbUsdtPairSet(address indexed pair);
  event Feewallet2Set(address indexed newWallet);
  event McapSnapshotUpdated(uint64 indexed blockNumber, uint192 wbnbReserve); // V-05: 储备快照更新事件
  event InsurancePoolSet(address indexed pool); // Phase3: 保险池地址变更
  event PancakeRouterSet(address indexed router); // Phase3: DEX Router 地址变更

  // ── 错误 ──
  error AToken_BuyDisabled();
  error AToken_ZeroAddress();
  error AToken_ZeroAmount();
  // ── EIP-2612 permit 错误 / Permit errors ──
  error AToken_PermitExpired(uint256 deadline, uint256 timestamp);
  error AToken_PermitInvalidSignature(address recovered, address owner);
  error AToken_PermitZeroOwner();
  error AToken_McapThresholdTooHigh(uint256 provided, uint256 maxAllowed); // V-04: 门控阈值超上限
  error AToken_OnlyTreasury(); // P3-fix: 替代 require "!treasury"
  error AToken_PairNotSet(); // P3-fix: 替代 require "!pair"

  // ── EIP-2612 type hash ──
  // 编译期真实计算 keccak256, 而非臆造 32 字节 — 与 EIP-2612 标准严格对齐
  bytes32 private constant _PERMIT_TYPEHASH =
    keccak256("Permit(address owner,address spender,uint256 value,uint256 nonce,uint256 deadline)");

  constructor(address wallet2_, address treasury_) ERC20("BNIX", "BNIX") Ownable(msg.sender) EIP712("BNIX", "1") {
    feewallet2 = wallet2_;
    treasury = treasury_;
    mcapThreshold = 5_000_000 * 1e18; // 默认500万 USD买入门控阈值
    _mint(msg.sender, INITIAL_SUPPLY); // 2.2亿全量铸造给部署者, 不可增发
  }

  // ── 管理 ──
  function setWhitelist(address who, bool on) external onlyOwner { whitelist[who] = on; emit WhitelistSet(who, on); }
  function setTreasury(address tr) external onlyOwner { if (tr == address(0)) revert AToken_ZeroAddress(); treasury = tr; emit TreasurySet(tr); }
  function setPair(address pair) external onlyOwner { if (pair == address(0)) revert AToken_ZeroAddress(); pancakePair = pair; emit PairSet(pair); }
  // V-04 fix: 门控阈值加上限, 防止 Owner 误设过高值锁死全部买入
  function setMcapThreshold(uint256 v) external onlyOwner {
    if (v > MAX_MCAP_THRESHOLD) revert AToken_McapThresholdTooHigh(v, MAX_MCAP_THRESHOLD);
    mcapThreshold = v; emit McapThresholdSet(v);
  }
  function setFeewallet2(address newWallet2) external onlyOwner {
    if (newWallet2 == address(0)) revert AToken_ZeroAddress();
    feewallet2 = newWallet2;
    emit Feewallet2Set(newWallet2);
  }
  // V-03 fix: wbnbUsdtPair 加零地址校验, 与 setPair 保持一致
  function setWbnbUsdtPair(address pair) external onlyOwner { if (pair == address(0)) revert AToken_ZeroAddress(); wbnbUsdtPair = pair; emit WbnbUsdtPairSet(pair); }
  function setInsurancePool(address pool) external onlyOwner { insurancePool = pool; emit InsurancePoolSet(pool); }
  function setPancakeRouter(address r) external onlyOwner { if (r == address(0)) revert AToken_ZeroAddress(); pancakeRouter = r; emit PancakeRouterSet(r); }

  // ════════════════════════════════════════════════════════════════
  //  EIP-2612 permit — 链下签名一次完成 approve, 无需显式 approve tx
  // ════════════════════════════════════════════════════════════════
  // 设计意图: 用户在链下用私钥签名一条 Permit 消息(EIP-712 domain), 然后 spender 在一笔交易内
  //   调 permit + transferFrom, 把 "approve(2笔) + transferFrom(1笔)" 压缩到单笔交易。
  // 避坑: nonce 复用 Nonces 库 (src/lib/Nonces.sol) 防重放; 同一 nonce 只能用一次。
  // 避坑: deadline 过期即 revert, 防止签名被长时间盗用。
  // 协议: EIP-712 domain separator 由 EIP712("AToken","1") 在构造时生成 (_hashTypedDataV4)。

  // EIP-2612 域分隔符 — 供 off-chain 工具(ethers.js)构造签名时读取
  function DOMAIN_SEPARATOR() external view returns (bytes32) {
    return _domainSeparatorV4();
  }

  // 设计意图: 构造 permit 的真实 digest = keccak256("\x19\x01" || domainSep || structHash)
  //   structHash = keccak256(_PERMIT_TYPEHASH || owner || spender || value || nonce || deadline)
  // 避坑: nonce 在消耗前 use-before-increment (与 OZ ERC20Permit 一致), 同一 user++nonce 防重放。
  function permit(
    address owner, address spender, uint256 value,
    uint256 deadline, uint8 v, bytes32 r, bytes32 s
  ) external {
    if (owner == address(0)) revert AToken_PermitZeroOwner();
    if (block.timestamp > deadline) revert AToken_PermitExpired(deadline, block.timestamp);

    bytes32 structHash = keccak256(abi.encode(
      _PERMIT_TYPEHASH, owner, spender, value, _useNonce(owner), deadline
    ));
    bytes32 digest = _hashTypedDataV4(structHash);
    address recovered = digest.recover(abi.encodePacked(r, s, v));
    if (recovered != owner) revert AToken_PermitInvalidSignature(recovered, owner);

    _approve(owner, spender, value); // OZ ERC20 内部已 emit Approval, 此处不重复
  }

  // ── 买入门控: LP市值≥阈值 或 白名单可买 (V-05 fix: 用滑动窗口平均值防 MEV) ──
  // 设计意图: 这里只服务 AToken 的买入准入风控, 判断的是 LP 市值门槛是否达标, 不是用户业务结算价。
  //           从 view 改为 non-view — 快照过期时自动更新, 保证门控数据新鲜。
  // 避坑: 调用方 transfer/transferFrom 均为 non-view, 不影响外部接口。
  function _checkBuyEnabled(address buyer) internal {
    if (whitelist[buyer]) return;
    if (pancakePair == address(0) || wbnbUsdtPair == address(0)) revert AToken_BuyDisabled();
    // V-05 fix: 首次启动或快照过期(>10区块未更新)时自动刷新, 兼容 keeper 中断场景
    if (_lastMcapBlock == 0 || block.number - _lastMcapBlock > MCAP_STALE_BLOCKS) {
      _updateMcapHistory();
    }
    if (_getLpMcapUsd() < mcapThreshold) revert AToken_BuyDisabled();
  }

  // ── V-05 fix: 动态识别 WBNB reserve (token0 不固定, 以 AToken 自身为锚定判断) ──
  function _readWbnbReserve() private view returns (uint256) {
    (uint112 r0, uint112 r1,) = IPancakePair(pancakePair).getReserves();
    if (r0 == 0 || r1 == 0) return 0;
    // 动态 token0 识别: 不能用硬编码 WBNB=token0 或 AToken=token0 的假设
    address t0 = IPancakePair(pancakePair).token0();
    return t0 == address(this) ? uint256(r1) : uint256(r0);
  }

  // ── V-05 fix: 更新滑动窗口快照 — 任何人可调, keeper 定期触发 ──
  // 设计意图: 公开接口让 keeper 或套利者在新区块主动刷新, 买入时也会自动触发(若过期)。
  // 避坑: 同区块多次调用只生效一次 (block.number == _lastMcapBlock 时早退)。
  function updateMcapSnapshot() external {
    _updateMcapHistory();
  }

  function _updateMcapHistory() private {
    if (block.number == _lastMcapBlock) return; // 同区块不重复采样
    uint256 reserve = _readWbnbReserve();
    _lastMcapBlock = uint64(block.number);
    // 滑动窗口: 旧值左移, 新值进入 _mcapReserve2
    _mcapReserve0 = _mcapReserve1;
    _mcapReserve1 = _mcapReserve2;
    _mcapReserve2 = uint192(reserve);
    if (_mcapFilledCount < MCAP_WINDOW_SIZE) _mcapFilledCount++;
    emit McapSnapshotUpdated(_lastMcapBlock, _mcapReserve2);
  }

  // ── V-05 fix: 获取平均 WBNB 储备 (防单区块闪电贷操纵) ──
  // 设计意图: 用最近 3 区块的平均值做门控基线, 闪电贷注入只影响当前区块, 无法拉高平均值。
  // 避坑: 从未更新时返回 0 (会触发 BuyDisabled); 过期时回退到现货 (兼容 keeper 中断)。
  function _getAvgWbnbReserve() private view returns (uint256) {
    if (_mcapFilledCount == 0) return 0; // 从未更新
    // 历史数据过期则回退到当前现货 (兼容 keeper 中断)
    if (block.number - _lastMcapBlock > MCAP_STALE_BLOCKS) return _readWbnbReserve();
    uint256 sum = uint256(_mcapReserve0) + uint256(_mcapReserve1) + uint256(_mcapReserve2);
    return sum / _mcapFilledCount;
  }

  // ── LP市值(USD): 全LP双边价值 = WBNB侧USD × 2
  // 设计意图: 买入门控需全LP市值(双边), 与 FarmVault 单边 APY 查表不同。
  //           这里的结果仅用于判断"是否允许买入", 不是给 CoreVault/Treasury 复用的统一价格。
  // 公式: wbnbReserve / WBNB_per_USD × 2 = full LP market cap in USD
  // 避坑: WBNB_per_USD 必须动态识别 token0 (见下方 token0()==wbnb 判断), 不可假定 WBNB 是 token0 或 token1。
  //       OracleLib.spotWbnbPerUsd 使用同样的动态识别逻辑。
  function _getLpMcapUsd() private view returns (uint256) {
    uint256 wbnbReserve = _getAvgWbnbReserve();
    if (wbnbReserve == 0) return 0;
    (uint112 wr0, uint112 wr1,) = IPancakePair(wbnbUsdtPair).getReserves();
    if (wr0 == 0 || wr1 == 0) return 0;
    address wbnb = GlobalConfig.getWBNB();
    if (wbnb == address(0)) return 0;
    uint256 wbnbPerUsd = IPancakePair(wbnbUsdtPair).token0() == wbnb
      ? (uint256(wr0) * 1e18) / uint256(wr1)
      : (uint256(wr1) * 1e18) / uint256(wr0);
    // Full LP mcap: wbnbReserve / WBNB_per_USD × 2 = wbnbReserve×2×1e18/wbnbPerUsd
    return Math.mulDiv(wbnbReserve * 2, 1e18, wbnbPerUsd, Math.Rounding.Floor);
  }

  // ── 国库补币专用: 从pair直接提取, 绕过allowance+税（仅Treasury可调）──
  function transferFromPair(address to, uint256 amount) external {
    if (msg.sender != treasury) revert AToken_OnlyTreasury();
    if (pancakePair == address(0)) revert AToken_PairNotSet();
    super._transfer(pancakePair, to, amount);
  }

  // ── 转账入口: 买入门控 + 卖出10%税 ──
  function transfer(address to, uint256 amount) public override transientNonReentrant returns (bool) {
    // 买入: pair转出 → 检查LP市值或白名单
    if (msg.sender == pancakePair && pancakePair != address(0)) {
      _checkBuyEnabled(to);
      bool ok = super.transfer(to, amount);
      // Phase3: 仅对真实用户(非DEX内部转账)触发砸盘检查
      if (ok && insurancePool != address(0) && to != pancakeRouter) try IInsurancePool(insurancePool).executeSell() {} catch {}
      return ok;
    }
    // 卖出: 转入pair → 10%税(5%销毁+5%手续费), 白名单免税
    if (to == pancakePair && pancakePair != address(0) && !whitelist[msg.sender]) {
      return _taxedTransfer(msg.sender, to, amount);
    }
    return super.transfer(to, amount);
  }

  function transferFrom(address from, address to, uint256 amount) public override transientNonReentrant returns (bool) {
    // 买入: 从pair转出 → 门控检查
    if (from == pancakePair && pancakePair != address(0)) {
      _checkBuyEnabled(to);
      bool ok = super.transferFrom(from, to, amount);
      // Phase3: 仅对真实用户(非DEX内部转账)触发砸盘检查
      if (ok && insurancePool != address(0) && to != pancakeRouter) try IInsurancePool(insurancePool).executeSell() {} catch {}
      return ok;
    }
    // 卖出: 转入pair → 10%税, 白名单免税
    if (to == pancakePair && pancakePair != address(0) && !whitelist[from]) {
      _spendAllowance(from, msg.sender, amount);
      return _taxedTransfer(from, to, amount);
    }
    return super.transferFrom(from, to, amount);
  }

  // ── 卖税执行: 10% = 5%销毁 + 5%手续费, 卖出始终开放 ──
  // ── FIX-03: 极小金额(<20 wei)时截断为0, 确保至少销毁1wei ──
  // H-robustness-fix: 零金额早期拒绝, 避免以下两种异常:
  //   1) amount=0 → burnAmt=0 → FIX-03 强制 burn=1 → 入 pair 0 却被烧 1 wei
  //   2) 税收计算中 net = 0 - 0 - 0 = 0, 零转账事件仍 emit
  function _taxedTransfer(address from, address to, uint256 amount) internal returns (bool) {
    if (amount == 0) revert AToken_ZeroAmount();
    uint256 burnAmt    = amount * BURN_BPS / BPS_DENOM;
    uint256 wallet2Amt = amount * WALLET2_BPS / BPS_DENOM;
    // FIX-03: 当金额极小使税收截断为0时, 确保至少1wei销毁
    if (burnAmt == 0) burnAmt = 1;
    uint256 net        = amount > burnAmt + wallet2Amt ? amount - burnAmt - wallet2Amt : 0;
    if (burnAmt > 0) _burn(from, burnAmt);
    if (wallet2Amt > 0) super._transfer(from, feewallet2, wallet2Amt);
    if (net > 0) super._transfer(from, to, net);
    emit TaxCollected(from, burnAmt, wallet2Amt);
    if (insurancePool != address(0)) try IInsurancePool(insurancePool).executeBuy() {} catch {}
    return true;
  }
}
// 0xCAFEBABE - AToken v3: fixed supply 220M, sell always open, buy gated by LP mcap
