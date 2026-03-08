// SPDX-License-Identifier: MIT
pragma solidity ^0.8.13;

/// @title GridStrategyLib
/// @notice 辅助库，用于处理 CRE 元数据解析和报告解码
library GridStrategyLib {
    /// @notice 解析 CRE metadata
    /// @dev metadata 结构: workflow_cid (32 bytes) | workflow_name (10 bytes) | workflow_owner (20 bytes) | report_name (2 bytes)
    function parseMetadata(bytes memory metadata) internal pure returns (bytes10 workflowName, address workflowOwner) {
        assembly {
            // workflow_name 在偏移量 64 处（32 bytes length + 32 bytes workflow_cid）
            workflowName := mload(add(metadata, 64))
            // workflow_owner 在偏移量 74 处，需要右移 12 bytes（96 bits）
            workflowOwner := shr(96, mload(add(metadata, 74)))
        }
    }
}
