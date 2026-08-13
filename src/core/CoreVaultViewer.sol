// SPDX-License-Identifier: MIT
pragma solidity 0.8.24;

import {CoreVault} from "../CoreVault.sol";

contract CoreVaultViewer {
    CoreVault public immutable vault;

    constructor(address _vault) {
        vault = CoreVault(payable(_vault));
    }

    // ── 推荐链路 ──

    function getDirectReferrals(address user) external view returns (address[] memory) {
        uint256 n = vault.getDirectReferralsCount(user);
        address[] memory r = new address[](n);
        for (uint256 i; i < n; i++) {
            r[i] = vault.getDirectReferralAt(user, i);
        }
        return r;
    }

    function directReferralCount(address user) external view returns (uint256) {
        return vault.getDirectReferralsCount(user);
    }

    // ── 理财 (Farming) ──

    function farmingInfo(address user) external view returns (
        uint256 totalInvestedUsd, uint256 totalTeamUsd, uint256 totalDirectUsd,
        uint256 earnedDirect, uint256 earnedTeam
    ) {
        return vault.getFarmingRaw(user);
    }

    function positionInfo(address user, uint256 pid) external view returns (
        uint256 principalUsd, uint256 earnedUsd, uint256 snapshotDirect, uint256 snapshotTeam,
        uint256 cap, uint256 released, uint256 remaining
    ) {
        (uint256 pu, uint256 eu, uint256 sd, uint256 st) = vault.getPositionRaw(user, pid);
        if (pu == 0) return (0, 0, 0, 0, 0, 0, 0);
        principalUsd = pu;
        earnedUsd = eu;
        snapshotDirect = sd;
        snapshotTeam = st;
        cap = pu * 3;
        released = eu + (sd + st);
        remaining = cap > released ? cap - released : 0;
    }

    function positionCount(address user) external view returns (uint256) {
        return vault.positionCount(user);
    }

    function threeXCapInfo(address user, uint256 pid) external view returns (
        uint256 cap, uint256 released, uint256 remaining
    ) {
        (uint256 pu, uint256 eu, uint256 sd, uint256 st) = vault.getPositionRaw(user, pid);
        if (pu == 0) return (0, 0, 0);
        // 排除已关闭订单（flags & 1 != 0），仅活跃订单参与3倍计算
        if (vault.getPositionFlags(user, pid) & 1 != 0) return (0, 0, 0);
        (,,, uint256 ed, uint256 et) = vault.getFarmingRaw(user);
        unchecked {
            cap = pu * 3;
            released = eu + (ed - sd) + (et - st);
            remaining = cap > released ? cap - released : 0;
        }
    }

    // ── 质押 (Staking A / B) ──

    function stakingInfo(address user) external view returns (
        uint256 teamA, uint256 directA, uint256 stakedA,
        uint256 teamB, uint256 directB, uint256 stakedB,
        uint256 earnedDirect, uint256 earnedTeam, uint256 totalEarned
    ) {
        (uint256 ta, uint256 tb, uint256 da, uint256 db, uint256 ma, uint256 mb, uint256 ed, uint256 et)
            = vault.getModValues(user);
        teamA = ta; directA = da; stakedA = ma;
        teamB = tb; directB = db; stakedB = mb;
        earnedDirect = ed; earnedTeam = et;
        totalEarned = vault.totalEarnedAllStaking(user);
    }

    function getModValues(address user) external view returns (
        uint256 teamA, uint256 teamB, uint256 directA, uint256 directB,
        uint256 maxA, uint256 maxB, uint256 earnedDirect, uint256 earnedTeam
    ) {
        return vault.getModValues(user);
    }

    // ── 推荐信息 + 团队等级 ──

    function refInfo(address user) external view returns (
        address referrer, uint8 teamLevel, uint8 validDirectCount, uint8 flags
    ) {
        return vault.getRefInfo(user);
    }

    // ── 用户全景汇总 ──

    function userSummaryRef(address user) external view returns (
        address referrer, uint8 teamLevel, uint8 effectiveLevel, uint8 validDirectCount, uint8 fvFlags
    ) {
        (referrer, teamLevel, validDirectCount,) = vault.getRefInfo(user);
        effectiveLevel = vault.getEffectiveLevel(user);
        (, fvFlags) = vault.getFvUserMaxAndFlags(user);
    }

    function userSummaryFarming(address user) external view returns (
        uint256 invested, uint256 maxUsd, uint256 teamUsd, uint256 directUsd, uint256 earned
    ) {
        uint256 earnedD;
        (invested, teamUsd, directUsd, earnedD, earned) = vault.getFarmingRaw(user);
        (maxUsd,) = vault.getFvUserMaxAndFlags(user);
    }

    function userSummaryStaking(address user) external view returns (
        uint256 teamA, uint256 directA, uint256 stakedA,
        uint256 teamB, uint256 directB, uint256 stakedB,
        uint256 earnedDirect, uint256 earnedTeam, uint256 totalEarned
    ) {
        (uint256 ta, uint256 tb, uint256 da, uint256 db, uint256 ma, uint256 mb, uint256 ed, uint256 et)
            = vault.getModValues(user);
        teamA = ta; directA = da; stakedA = ma;
        teamB = tb; directB = db; stakedB = mb;
        earnedDirect = ed; earnedTeam = et;
        totalEarned = vault.totalEarnedAllStaking(user);
    }

    // ── 三板块全景汇总（一次调用） ──
    function userSummaryAll(address user) external view returns (
        address referrer,
        uint8  teamLevel,
        uint8  effectiveLevel,
        uint8  validDirectCount,
        uint8  fvFlags,
        uint256 farmInvested,
        uint256 farmMaxUsd,
        uint256 farmTeamUsd,
        uint256 farmDirectUsd,
        uint256 farmEarned,
        uint256 stakeTeamA,
        uint256 stakeDirectA,
        uint256 stakeStakedA,
        uint256 stakeTeamB,
        uint256 stakeDirectB,
        uint256 stakeStakedB,
        uint256 stakeEarnedDirect,
        uint256 stakeEarnedTeam,
        uint256 stakeTotalEarned
    ) {
        (referrer, teamLevel, validDirectCount,) = vault.getRefInfo(user);
        effectiveLevel = vault.getEffectiveLevel(user);
        uint256 farmEarnedD;
        (farmInvested, farmTeamUsd, farmDirectUsd, farmEarnedD, farmEarned) = vault.getFarmingRaw(user);
        (farmMaxUsd, fvFlags) = vault.getFvUserMaxAndFlags(user);
        (uint256 ta, uint256 tb, uint256 da, uint256 db, uint256 ma, uint256 mb, uint256 ed, uint256 et)
            = vault.getModValues(user);
        stakeTeamA = ta; stakeDirectA = da; stakeStakedA = ma;
        stakeTeamB = tb; stakeDirectB = db; stakeStakedB = mb;
        stakeEarnedDirect = ed; stakeEarnedTeam = et;
        stakeTotalEarned = vault.totalEarnedAllStaking(user);
    }

    function totalFarmingEarned(address user) external view returns (uint256) {
        return vault.totalFarmingEarned(user);
    }

    function getEffectiveLevel(address user) external view returns (uint8) {
        return vault.getEffectiveLevel(user);
    }

    function getTotalPoolA() external view returns (uint256) {
        return vault.getTotalPoolA();
    }

    function getTotalPoolB() external view returns (uint256) {
        return vault.getTotalPoolB();
    }

    function getFvUserMaxAndFlags(address user) external view returns (uint256 maxUsd, uint8 fvFlags) {
        return vault.getFvUserMaxAndFlags(user);
    }

    function getDirectReferralSummary(address user, uint256 offset, uint256 limit) external view returns (
        address[] memory refs,
        uint256[] memory farmingInvested,
        uint256[] memory farmingTeam,
        uint256[] memory stakingTeamA,
        uint256[] memory stakingTeamB
    ) {
        return vault.getDirectReferralSummary(user, offset, limit);
    }
}
