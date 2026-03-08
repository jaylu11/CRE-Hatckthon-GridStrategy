# GridStrategy CRE Workflow

Chainlink CRE (Chainlink Runtime Environment) 自动化工作流，用于监控 Pendle Finance 最优稳定币 PT 市场并自动更新 GridStrategyFactory 合约。

## 架构概述

```
┌─────────────────┐     ┌──────────────────┐     ┌────────────────────────┐
│  Pendle API     │────>│  CRE Workflow    │────>│  GridStrategyFactory   │
│  (PT Markets)   │     │  (DON Consensus) │     │  (Arbitrum Mainnet)    │
└─────────────────┘     └──────────────────┘     └────────────────────────┘
```

1. **CRE Workflow**: 每 5 分钟从 Pendle API 获取最优稳定币 PT 市场数据
2. **DON Consensus**: 多个节点达成共识并生成签名报告
3. **On-chain Update**: 将报告写入 GridStrategyFactory 合约

## 前置条件

### 1. 安装 Bun
```bash
curl -fsSL https://bun.sh/install | bash
```

### 2. 安装 CRE CLI
```bash
npm install -g @chainlink/cre-cli
```

### 3. 安装 Foundry
```bash
curl -L https://foundry.paradigm.xyz | bash
foundryup
```

## 部署步骤

### Step 1: 部署 Solidity 合约到 Arbitrum

```bash
# 进入合约目录
cd ../gridStrategy-CRE

# 设置环境变量
export PRIVATE_KEY=<your-private-key>
export ARBISCAN_API_KEY=<your-arbiscan-api-key>

# 部署合约
forge script script/DeployGridStrategy.s.sol:DeployGridStrategy \
    --rpc-url https://arb1.arbitrum.io/rpc \
    --broadcast \
    --verify

# 记录部署的 Factory 地址
```

### Step 2: 更新配置文件

更新 `config.production.json` 中的 `factoryAddress` 为刚部署的合约地址：

```json
{
  "schedule": "0 */5 * * * *",
  "apiUrl": "https://api-v2.pendle.finance/core/v1/42161/markets/active",
  "factoryAddress": "0x<部署的Factory地址>"
}
```

### Step 3: 配置 CRE 权限

在合约中配置允许的 CRE sender 和 workflow：

```solidity
// 调用 GridStrategyFactory.setCREConfig()
// senders: Chainlink DON forwarder 地址
// workflowNames: bytes10 格式的 workflow name
// workflowOwners: workflow owner 地址
```

### Step 4: 安装 Workflow 依赖

```bash
cd my-workflow
bun install
```

### Step 5: 模拟 Workflow

```bash
# 从项目根目录运行
cre workflow simulate ./my-workflow --target=staging-settings
```

### Step 6: 部署 Workflow 到 Chainlink

```bash
# 设置环境变量
export CRE_ETH_PRIVATE_KEY=<your-private-key>

# 部署到生产环境
cre workflow deploy ./my-workflow --target=production-settings
```

## 配置说明

### workflow.yaml
- `workflow-name`: Workflow Registry 中的名称
- `workflow-path`: 工作流入口文件路径
- `config-path`: 配置文件路径

### config.production.json
- `schedule`: Cron 表达式 (每 5 分钟触发)
- `apiUrl`: Pendle Finance API 端点
- `factoryAddress`: GridStrategyFactory 合约地址

### project.yaml
- `chain-name`: 目标链名称 (`ethereum-mainnet-arbitrum-1`)
- `url`: RPC 端点

## 合约接口

GridStrategyFactory 实现 `IReceiver` 接口接收 CRE 报告：

```solidity
function onReport(bytes calldata metadata, bytes calldata rawReport) external;
```

报告数据结构：
```solidity
struct CREReport {
    address ptAddress;      // 最优 PT 代币地址
    address marketAddress;  // 对应的市场地址
    uint256 impliedApy;     // APY (18 decimals)
}
```

## 注意事项

1. **Gas 费用**: 确保 Workflow Owner 账户有足够的 ETH 支付 Arbitrum 上的 gas 费用
2. **CRE 权限**: 必须在合约中正确配置允许的 sender 和 workflow
3. **API 限制**: Pendle API 可能有速率限制，不要设置过于频繁的触发间隔

```bash
cre workflow simulate ./hello-world --target=staging-settings
```
