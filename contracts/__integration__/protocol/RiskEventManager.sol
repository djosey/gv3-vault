// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import "@openzeppelin/contracts/access/Ownable.sol";
import "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";
import "./EpochManager.sol";
import "./interfaces/IRankingModule.sol";
import "./interfaces/IEpochController.sol";

/**
 * @title RiskEventManager
 * @notice Manages incident reports and adjudication.
 */
contract RiskEventManager is Ownable {
    using SafeERC20 for IERC20;

    IERC20 public immutable rewardToken;
    EpochManager public immutable epochManager;
    IEpochController public immutable epochController;
    address public adjudicator;
    uint256 public reportBond = 10 * 1e18; // 10 tokens default

    struct Report {
        address reporter;
        address vault;
        uint256 projectId;
        bytes32 projectKey;
        uint256 epochId;
        uint256 bondAmount;
        bool resolved;
        bool accepted;
        uint256 costUsd;
    }

    Report[] public reports;
    mapping(address => uint256[]) public userReports;
    mapping(uint256 => uint256[]) public epochReports;
    mapping(uint256 => uint256) public epochResolvedCount;

    struct Vote {
        uint16 riskPct;
        uint8 stars;
        bool submitted;
    }

    mapping(uint256 => mapping(address => Vote)) public eventVotes;
    mapping(uint256 => address[]) public eventVoters;

    event ReportSubmitted(uint256 indexed reportId, uint256 indexed epochId, uint256 indexed projectId, address reporter, address vault);
    event VoteSubmitted(uint256 indexed reportId, address indexed vault, uint16 riskPct, uint8 stars);
    event EventCostSet(uint256 indexed reportId, uint256 costUsd);
    event EventResolved(uint256 indexed reportId, bool accepted);
    event BondUpdated(uint256 newBond);
    event AdjudicatorUpdated(address indexed newAdjudicator);

    constructor(address _epochManager, address _rewardToken, address _adjudicator) Ownable() {
        epochManager = EpochManager(_epochManager);
        rewardToken = IERC20(_rewardToken);
        adjudicator = _adjudicator;
        epochController = IEpochController(address(epochManager.epochController()));
    }

    modifier onlyAdjudicator() {
        require(msg.sender == adjudicator, "RiskEventManager: only adjudicator");
        _;
    }

    function setAdjudicator(address _adjudicator) external onlyOwner {
        adjudicator = _adjudicator;
        emit AdjudicatorUpdated(_adjudicator);
    }

    function setReportBond(uint256 _bond) external onlyOwner {
        reportBond = _bond;
        emit BondUpdated(_bond);
    }

    /**
     * @notice Submit a report of a security incident (vault is msg.sender).
     */
    function submitReport(uint256 projectId) external {
        _submitReport(projectId, msg.sender);
    }

    /**
     * @notice Submit a report of a security incident for a vault.
     */
    function submitReport(uint256 projectId, address vault) external {
        _submitReport(projectId, vault);
    }

    /**
     * @notice Submit a report using the canonical oracle project key.
     */
    function submitProjectReport(bytes32 projectKey) external {
        _submitProjectReport(projectKey, msg.sender);
    }

    /**
     * @notice Submit a report for a vault using the canonical oracle project key.
     */
    function submitProjectReportForVault(bytes32 projectKey, address vault) external {
        _submitProjectReport(projectKey, vault);
    }

    function _submitReport(uint256 projectId, address vault) internal {
        uint256 epochId = _getTargetEpochId();
        _createReport(projectId, bytes32(0), vault, epochId);
    }

    function _submitProjectReport(bytes32 projectKey, address vault) internal {
        address rankingSubmission = epochManager.rankingSubmission();
        require(rankingSubmission != address(0), "RiskEventManager: ranking submission not set");
        uint256 epochId = _getTargetEpochId();
        uint256 projectId = IRankingModule(rankingSubmission).getProjectIndex(epochId, projectKey);
        _createReport(projectId, projectKey, vault, epochId);
    }

    function _getTargetEpochId() internal view returns (uint256 epochId) {
        epochId = epochController.currentEpochId();
        require(epochId > 0, "RiskEventManager: no active epoch");
        if (!epochController.isEpochActive(epochId)) {
            epochId = epochId + 1;
        }
    }

    function _createReport(uint256 projectId, bytes32 projectKey, address vault, uint256 epochId) internal {
        require(epochController.isRegistered(vault), "RiskEventManager: vault not registered");

        rewardToken.safeTransferFrom(msg.sender, address(this), reportBond);

        uint256 reportId = reports.length;
        reports.push(Report({
            reporter: msg.sender,
            vault: vault,
            projectId: projectId,
            projectKey: projectKey,
            epochId: epochId,
            bondAmount: reportBond,
            resolved: false,
            accepted: false,
            costUsd: 0
        }));

        userReports[msg.sender].push(reportId);
        epochReports[epochId].push(reportId);

        emit ReportSubmitted(reportId, epochId, projectId, msg.sender, vault);
    }

    /**
     * @notice Submit or update a vote for a report (vault is msg.sender).
     */
    function submitVote(uint256 reportId, uint16 riskPct, uint8 stars) external {
        _submitVote(reportId, msg.sender, riskPct, stars);
    }

    /**
     * @notice Submit or update a vote for a report on behalf of a vault.
     */
    function submitVote(uint256 reportId, address vault, uint16 riskPct, uint8 stars) external {
        _submitVote(reportId, vault, riskPct, stars);
    }

    function _submitVote(uint256 reportId, address vault, uint16 riskPct, uint8 stars) internal {
        require(epochController.isRegistered(vault), "RiskEventManager: vault not registered");
        require(riskPct <= 100, "RiskEventManager: invalid risk");
        require(stars <= 4, "RiskEventManager: invalid stars");
        require(reportId < reports.length, "RiskEventManager: invalid report");

        Report storage r = reports[reportId];
        require(!r.resolved, "RiskEventManager: resolved");

        Vote storage vote = eventVotes[reportId][vault];
        if (!vote.submitted) {
            eventVoters[reportId].push(vault);
            vote.submitted = true;
        }
        vote.riskPct = riskPct;
        vote.stars = stars;

        emit VoteSubmitted(reportId, vault, riskPct, stars);
    }

    /**
     * @notice Set the cost value (USD) for a report.
     */
    function setEventCost(uint256 reportId, uint256 costUsd) external onlyAdjudicator {
        require(reportId < reports.length, "RiskEventManager: invalid report");
        reports[reportId].costUsd = costUsd;
        emit EventCostSet(reportId, costUsd);
    }

    /**
     * @notice Resolve a report.
     */
    function resolveEvent(uint256 reportId, bool accept) public onlyAdjudicator {
        Report storage r = reports[reportId];
        require(!r.resolved, "RiskEventManager: already resolved");

        r.resolved = true;
        r.accepted = accept;
        epochResolvedCount[r.epochId] += 1;

        if (accept) {
            rewardToken.safeTransfer(r.reporter, r.bondAmount);
        } else {
            rewardToken.safeTransfer(owner(), r.bondAmount);
        }

        emit EventResolved(reportId, accept);
    }

    // Backward-compatible alias
    function adjudicate(uint256 reportId, bool accept) external onlyAdjudicator {
        resolveEvent(reportId, accept);
    }

    function getReportCount() external view returns (uint256) {
        return reports.length;
    }

    function getEventCount() external view returns (uint256) {
        return reports.length;
    }

    function getEvent(uint256 reportId) external view returns (
        uint256 epochId,
        uint256 projectId,
        address reporter,
        address vault,
        bool resolved,
        bool accepted,
        uint256 costUsd
    ) {
        Report storage r = reports[reportId];
        return (r.epochId, r.projectId, r.reporter, r.vault, r.resolved, r.accepted, r.costUsd);
    }

    function getEpochEventIds(uint256 epochId) external view returns (uint256[] memory) {
        return epochReports[epochId];
    }

    function getEventVoters(uint256 reportId) external view returns (address[] memory) {
        return eventVoters[reportId];
    }

    function getEventVote(uint256 reportId, address vault) external view returns (uint16 riskPct, uint8 stars, bool submitted) {
        Vote storage vote = eventVotes[reportId][vault];
        return (vote.riskPct, vote.stars, vote.submitted);
    }

    function getEventProjectKey(uint256 reportId) external view returns (bytes32) {
        return reports[reportId].projectKey;
    }

    function getEpochEventCounts(uint256 epochId) external view returns (uint256 total, uint256 resolved, uint256 accepted) {
        uint256[] storage eventIds = epochReports[epochId];
        uint256 acceptedCount = 0;
        for (uint256 i = 0; i < eventIds.length; i++) {
            if (reports[eventIds[i]].accepted) {
                acceptedCount++;
            }
        }
        return (eventIds.length, epochResolvedCount[epochId], acceptedCount);
    }
}
