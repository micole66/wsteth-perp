// SPDX-License-Identifier: MIT
pragma solidity 0.8.24;

import {Ownable} from "@openzeppelin/contracts/access/Ownable.sol";

/// @notice Chainlink-compatible mock feed for Arbitrum Sepolia / tests. Only the owner or updater can push answers.
contract MockAggregator is Ownable {
    struct Round {
        int256 answer;
        uint256 startedAt;
        uint256 updatedAt;
    }

    uint8 public immutable decimals;
    string public description;
    uint80 public latestRound;
    address public updater;
    mapping(uint80 => Round) public rounds;

    event AnswerUpdated(int256 indexed current, uint256 indexed roundId, uint256 updatedAt);

    error NotAuthorized();
    error NoData();

    constructor(address owner_, uint8 decimals_, string memory description_, int256 initialAnswer) Ownable(owner_) {
        decimals = decimals_;
        description = description_;
        _push(initialAnswer, block.timestamp, block.timestamp);
    }

    function setUpdater(address updater_) external onlyOwner {
        updater = updater_;
    }

    function setAnswer(int256 answer) external {
        _auth();
        _push(answer, block.timestamp, block.timestamp);
    }

    /// @dev For sequencer-style feeds `startedAt` carries the status change time.
    function setRound(int256 answer, uint256 startedAt, uint256 updatedAt) external {
        _auth();
        _push(answer, startedAt, updatedAt);
    }

    function version() external pure returns (uint256) {
        return 4;
    }

    function latestRoundData() external view returns (uint80, int256, uint256, uint256, uint80) {
        return getRoundData(latestRound);
    }

    function latestAnswer() external view returns (int256) {
        return rounds[latestRound].answer;
    }

    function getRoundData(uint80 roundId) public view returns (uint80, int256, uint256, uint256, uint80) {
        Round memory r = rounds[roundId];
        if (r.updatedAt == 0 && r.startedAt == 0) revert NoData();
        return (roundId, r.answer, r.startedAt, r.updatedAt, roundId);
    }

    function _push(int256 answer, uint256 startedAt, uint256 updatedAt) internal {
        uint80 id = latestRound + 1;
        rounds[id] = Round(answer, startedAt, updatedAt);
        latestRound = id;
        emit AnswerUpdated(answer, id, updatedAt);
    }

    function _auth() internal view {
        if (msg.sender != owner() && msg.sender != updater) revert NotAuthorized();
    }
}
