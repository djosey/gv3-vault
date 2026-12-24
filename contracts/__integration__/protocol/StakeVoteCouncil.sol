// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import "@openzeppelin/contracts/access/Ownable.sol";
import "./interfaces/IVoteWeightProvider.sol";

interface IVaultOwner {
    function owner() external view returns (address);
}

/**
 * @title StakeVoteCouncil
 * @notice Stake-weighted voting with ranking recusal for implicated registry projects.
 */
contract StakeVoteCouncil is Ownable {
    enum ProposalStatus { Open, Closed, Resolved }

    struct Proposal {
        uint256 epochId;
        bytes32 implicatedSetRoot;
        bytes32 metadataHash;
        uint256 votingEnds;
        ProposalStatus status;
        uint8 winningChoice;
        uint256[] projectIndices;
    }

    IVoteWeightProvider public voteWeightProvider;
    address public authorizedOpener;

    Proposal[] public proposals;
    mapping(uint256 => mapping(uint8 => uint256)) public choiceWeight;
    mapping(uint256 => mapping(address => uint8)) public vaultChoice;
    mapping(uint256 => mapping(address => bool)) public vaultHasVoted;
    mapping(uint256 => mapping(address => uint256)) public vaultVoteWeight;
    mapping(uint256 => address[]) public proposalVoters;

    event VoteWeightProviderUpdated(address indexed provider);
    event AuthorizedOpenerUpdated(address indexed opener);
    event ProposalOpened(
        uint256 indexed proposalId,
        uint256 indexed epochId,
        bytes32 implicatedSetRoot,
        bytes32 metadataHash,
        uint256 votingEnds
    );
    event VoteCast(uint256 indexed proposalId, address indexed vault, address indexed voter, uint8 choice, uint256 weight);
    event ProposalClosed(uint256 indexed proposalId);
    event ProposalResolved(uint256 indexed proposalId, uint8 winningChoice, uint256 yesWeight, uint256 noWeight);

    constructor(address _voteWeightProvider, address _authorizedOpener) Ownable() {
        require(_voteWeightProvider != address(0), "StakeVoteCouncil: zero provider");
        voteWeightProvider = IVoteWeightProvider(_voteWeightProvider);
        authorizedOpener = _authorizedOpener;
    }

    function setVoteWeightProvider(address provider) external onlyOwner {
        require(provider != address(0), "StakeVoteCouncil: zero provider");
        voteWeightProvider = IVoteWeightProvider(provider);
        emit VoteWeightProviderUpdated(provider);
    }

    function setAuthorizedOpener(address opener) external onlyOwner {
        authorizedOpener = opener;
        emit AuthorizedOpenerUpdated(opener);
    }

    function openProposal(
        uint256 epochId,
        bytes32 implicatedSetRoot,
        uint256[] calldata projectIndices,
        bytes32 metadataHash,
        uint256 votingEnds
    ) external returns (uint256 proposalId) {
        require(msg.sender == authorizedOpener || msg.sender == owner(), "StakeVoteCouncil: not opener");
        require(projectIndices.length > 0, "StakeVoteCouncil: empty projects");
        require(votingEnds > block.timestamp, "StakeVoteCouncil: votingEnds in past");

        proposalId = proposals.length;
        proposals.push(
            Proposal({
                epochId: epochId,
                implicatedSetRoot: implicatedSetRoot,
                metadataHash: metadataHash,
                votingEnds: votingEnds,
                status: ProposalStatus.Open,
                winningChoice: 0,
                projectIndices: projectIndices
            })
        );

        emit ProposalOpened(proposalId, epochId, implicatedSetRoot, metadataHash, votingEnds);
    }

    function castVote(uint256 proposalId, address vault, uint8 choice) external {
        require(choice <= 1, "StakeVoteCouncil: invalid choice");
        Proposal storage proposal = proposals[proposalId];
        require(proposal.status == ProposalStatus.Open, "StakeVoteCouncil: not open");
        require(block.timestamp <= proposal.votingEnds, "StakeVoteCouncil: voting ended");
        require(IVaultOwner(vault).owner() == msg.sender, "StakeVoteCouncil: not vault owner");

        (uint256 weight, ) = voteWeightProvider.getVoteWeight(
            proposal.epochId,
            vault,
            proposal.projectIndices
        );
        require(weight > 0, "StakeVoteCouncil: zero weight");

        uint8 previousChoice = vaultChoice[proposalId][vault];
        if (!vaultHasVoted[proposalId][vault]) {
            proposalVoters[proposalId].push(vault);
            vaultHasVoted[proposalId][vault] = true;
        } else if (previousChoice <= 1) {
            choiceWeight[proposalId][previousChoice] -= vaultVoteWeight[proposalId][vault];
        }

        vaultChoice[proposalId][vault] = choice;
        vaultVoteWeight[proposalId][vault] = weight;
        choiceWeight[proposalId][choice] += weight;

        emit VoteCast(proposalId, vault, msg.sender, choice, weight);
    }

    function closeProposal(uint256 proposalId) external {
        Proposal storage proposal = proposals[proposalId];
        require(proposal.status == ProposalStatus.Open, "StakeVoteCouncil: not open");
        require(block.timestamp > proposal.votingEnds, "StakeVoteCouncil: voting active");
        proposal.status = ProposalStatus.Closed;
        emit ProposalClosed(proposalId);
    }

    function resolveProposal(uint256 proposalId) external {
        Proposal storage proposal = proposals[proposalId];
        require(
            proposal.status == ProposalStatus.Open || proposal.status == ProposalStatus.Closed,
            "StakeVoteCouncil: resolved"
        );
        if (proposal.status == ProposalStatus.Open) {
            require(block.timestamp > proposal.votingEnds, "StakeVoteCouncil: voting active");
            proposal.status = ProposalStatus.Closed;
            emit ProposalClosed(proposalId);
        }

        uint256 yesWeight = choiceWeight[proposalId][1];
        uint256 noWeight = choiceWeight[proposalId][0];
        uint8 winner = yesWeight >= noWeight ? 1 : 0;
        proposal.winningChoice = winner;
        proposal.status = ProposalStatus.Resolved;
        emit ProposalResolved(proposalId, winner, yesWeight, noWeight);
    }

    function getProposalCount() external view returns (uint256) {
        return proposals.length;
    }

    function getProposal(uint256 proposalId)
        external
        view
        returns (
            uint256 epochId,
            bytes32 implicatedSetRoot,
            bytes32 metadataHash,
            uint256 votingEnds,
            ProposalStatus status,
            uint8 winningChoice
        )
    {
        Proposal storage proposal = proposals[proposalId];
        return (
            proposal.epochId,
            proposal.implicatedSetRoot,
            proposal.metadataHash,
            proposal.votingEnds,
            proposal.status,
            proposal.winningChoice
        );
    }

    function getProposalProjectIndices(uint256 proposalId) external view returns (uint256[] memory) {
        return proposals[proposalId].projectIndices;
    }

    function previewVoteWeight(uint256 proposalId, address vault)
        external
        view
        returns (uint256 weight, uint16 fBps)
    {
        Proposal storage proposal = proposals[proposalId];
        return voteWeightProvider.getVoteWeight(proposal.epochId, vault, proposal.projectIndices);
    }
}
