// SPDX-License-Identifier: MIT
pragma solidity ^0.8.13;

import {IReceiver} from "chainlink/src/v0.8/keystone/interfaces/IReceiver.sol";
import {Ownable} from "openzeppelin/contracts/access/Ownable.sol";

interface IGridStrategyFactory {
    struct SwapParams {
        address swapAggregator;
        address tokenMintSy;
        uint256 swapType;
        address extRouter;
        bytes extCalldata;
        bool needScale;
    }

    struct RebalanceParams {
        SwapParams swapBluechipToStable;
        SwapParams swapStableToBluechip;
        uint256 minOutBluechip;
        uint256 minOutStable;
    }

    function updateBestMarket(address pt, address market, uint256 apy) external;
    function executeBatchRebalance(RebalanceParams[] calldata params) external;
}

/// @title GridCREReceiver
/// @notice 独立的 CRE 接收器合约，用于处理 Chainlink CRE workflow 的报告
/// @dev 将 IReceiver 逻辑与 GridStrategyFactory 分离以减小合约大小
contract GridCREReceiver is IReceiver, Ownable {
    // ============ Type Declarations ============

    enum ReportType {
        UPDATE_MARKET,
        BATCH_REBALANCE
    }

    // ============ State Variables ============

    IGridStrategyFactory public factory;
    mapping(address => bool) public allowedCRESenders;
    mapping(bytes10 => bool) public allowedWorkflowNames;
    mapping(address => bool) public allowedWorkflowOwners;
    uint256 public lastReportTimestamp;

    // ============ Events ============

    event CREReportReceived(address indexed ptAddress, address indexed marketAddress, uint256 impliedApy);
    event CRERebalanceTriggered(uint256 vaultCount);
    event CRESenderUpdated(address indexed sender, bool status);
    event CREWorkflowNameUpdated(bytes10 indexed workflowName, bool status);
    event CREWorkflowOwnerUpdated(address indexed workflowOwner, bool status);
    event FactoryUpdated(address indexed factory);

    // ============ Errors ============

    error UnauthorizedCRESender(address sender);
    error UnauthorizedWorkflowName(bytes10 workflowName);
    error UnauthorizedWorkflowOwner(address workflowOwner);
    error FactoryNotSet();

    // ============ Constructor ============

    constructor(address _factory) Ownable(msg.sender) {
        factory = IGridStrategyFactory(_factory);
    }

    // ============ External Functions - Admin ============

    function setFactory(address _factory) external onlyOwner {
        factory = IGridStrategyFactory(_factory);
        emit FactoryUpdated(_factory);
    }

    function setCRESender(address sender, bool status) external onlyOwner {
        allowedCRESenders[sender] = status;
        emit CRESenderUpdated(sender, status);
    }

    function setWorkflowName(bytes10 workflowName, bool status) external onlyOwner {
        allowedWorkflowNames[workflowName] = status;
        emit CREWorkflowNameUpdated(workflowName, status);
    }

    function setWorkflowOwner(address workflowOwner, bool status) external onlyOwner {
        allowedWorkflowOwners[workflowOwner] = status;
        emit CREWorkflowOwnerUpdated(workflowOwner, status);
    }

    function setCREConfig(
        address[] calldata senders,
        bytes10[] calldata workflowNames,
        address[] calldata workflowOwners
    ) external onlyOwner {
        for (uint256 i = 0; i < senders.length; i++) {
            allowedCRESenders[senders[i]] = true;
            emit CRESenderUpdated(senders[i], true);
        }
        for (uint256 i = 0; i < workflowNames.length; i++) {
            allowedWorkflowNames[workflowNames[i]] = true;
            emit CREWorkflowNameUpdated(workflowNames[i], true);
        }
        for (uint256 i = 0; i < workflowOwners.length; i++) {
            allowedWorkflowOwners[workflowOwners[i]] = true;
            emit CREWorkflowOwnerUpdated(workflowOwners[i], true);
        }
    }

    // ============ External Functions - CRE Receiver ============

    /// @notice 接收来自 Chainlink CRE workflow 的报告
    function onReport(bytes calldata metadata, bytes calldata rawReport) external override {
        if (address(factory) == address(0)) revert FactoryNotSet();
        if (!allowedCRESenders[msg.sender]) revert UnauthorizedCRESender(msg.sender);

        (bytes10 workflowName, address workflowOwner) = _parseMetadata(metadata);
        if (!allowedWorkflowNames[workflowName]) revert UnauthorizedWorkflowName(workflowName);
        if (!allowedWorkflowOwners[workflowOwner]) revert UnauthorizedWorkflowOwner(workflowOwner);

        lastReportTimestamp = block.timestamp;

        if (rawReport.length == 0) return;

        (uint8 reportType, bytes memory data) = abi.decode(rawReport, (uint8, bytes));

        if (reportType == uint8(ReportType.UPDATE_MARKET)) {
            (address ptAddress, address marketAddress, uint256 impliedApy) =
                abi.decode(data, (address, address, uint256));
            factory.updateBestMarket(ptAddress, marketAddress, impliedApy);
            emit CREReportReceived(ptAddress, marketAddress, impliedApy);
        } else if (reportType == uint8(ReportType.BATCH_REBALANCE)) {
            IGridStrategyFactory.RebalanceParams[] memory params =
                abi.decode(data, (IGridStrategyFactory.RebalanceParams[]));
            factory.executeBatchRebalance(params);
            emit CRERebalanceTriggered(params.length);
        }
    }

    // ============ Internal Functions ============

    function _parseMetadata(bytes memory metadata)
        internal
        pure
        returns (bytes10 workflowName, address workflowOwner)
    {
        assembly {
            workflowName := mload(add(metadata, 64))
            workflowOwner := shr(96, mload(add(metadata, 74)))
        }
    }
}
