# GridStrategy — Automated Grid Trading with Chainlink CRE

> 🏆 **Chainlink Hackathon Project** — An automated DeFi grid strategy vault on Arbitrum, powered by **Chainlink CRE (Chainlink Runtime Environment)** for trustless off-chain computation and on-chain execution.

## 💡 What It Does

GridStrategy is a **non-custodial grid trading vault** that automatically maintains a configurable ratio between **blue-chip tokens** (WETH/WBTC) and **Pendle PT (Principal Tokens)** on Arbitrum. The system uses **Chainlink CRE** to:

1. **Discover** the highest-yield PT market from Pendle Finance every 5 minutes
2. **Reach DON consensus** across multiple Chainlink nodes on the best market data
3. **Update on-chain** the optimal PT market and trigger portfolio rebalancing — fully automated, no manual intervention

```
┌─────────────────┐       ┌─────────────────────┐       ┌────────────────────────┐
│  Pendle Finance │──────>│   Chainlink CRE     │──────>│  GridStrategyFactory   │
│  REST API       │       │   (DON Consensus)   │       │  (Arbitrum Mainnet)    │
└─────────────────┘       └─────────────────────┘       └────────────────────────┘
        Market Data            Off-chain Compute             On-chain Execution
```

---

## 🏗️ Architecture

### Smart Contracts (`gridStrategy-CRE/src/`)

| Contract | Description |
|----------|-------------|
| [**GridStrategy.sol**](gridStrategy-CRE/src/GridStrategy.sol) | Core factory & vault logic — user deposits, vault creation, rebalancing, PT buying, and rollover |
| [**GridCREReceiver.sol**](gridStrategy-CRE/src/GridCREReceiver.sol) | Chainlink CRE receiver — implements `IReceiver` to accept DON-signed reports and dispatch actions |
| [**GridStrategyLib.sol**](gridStrategy-CRE/src/GridStrategyLib.sol) | Library for CRE metadata parsing (workflow name, owner extraction) |
| [**DeployGridStrategy.s.sol**](gridStrategy-CRE/script/DeployGridStrategy.s.sol) | Foundry deployment script — deploys Factory + CRE Receiver with Chainlink price feeds |

### CRE Workflow (`my-workflow/`)

| File | Description |
|------|-------------|
| [**main.ts**](my-workflow/main.ts) | CRE workflow entry — fetches Pendle API, reads vault states, builds rebalance params, writes reports on-chain |
| [**workflow.yaml**](my-workflow/workflow.yaml) | Workflow settings — staging/production targets |
| [**config.production.json**](my-workflow/config.production.json) | Production config — cron schedule, Pendle API URL, factory address |

---

## ⚙️ How It Works

### 1. User Deposits & Vault Creation

Users deposit stablecoins (USDC/USDT/DAI) and choose a blue-chip token (WETH or WBTC) with a target balance ratio (e.g., 60% PT / 40% WETH). The factory creates a personal **GridVault** that holds both PT positions and blue-chip tokens.

### 2. CRE Workflow — Automated Market Discovery

The [CRE workflow](my-workflow/main.ts) runs on the Chainlink DON every 5 minutes:

- **Fetch**: Queries Pendle Finance API for all active PT markets on Arbitrum
- **Select**: Identifies the market with the highest implied APY
- **Consensus**: All DON nodes agree on the same best market data
- **Report**: Encodes `CREReport { ptAddress, marketAddress, impliedApy }` and writes it on-chain

### 3. CRE Receiver — On-chain Report Handling

The [GridCREReceiver](gridStrategy-CRE/src/GridCREReceiver.sol) implements Chainlink's [`IReceiver`](https://github.com/smartcontractkit/chainlink/blob/develop/contracts/src/v0.8/keystone/interfaces/IReceiver.sol) interface and handles two report types:

| Report Type | Action |
|-------------|--------|
| `UPDATE_MARKET` | Updates the best PT market across all active vaults |
| `BATCH_REBALANCE` | Executes portfolio rebalancing for vaults that have drifted from their target ratio |

### 4. Auto-Rebalancing

When a vault's actual ratio deviates beyond its threshold, the CRE workflow:
1. Reads each vault's `checkNeedRebalance()` state on-chain
2. Calls Pendle's swap API to get optimal routing via KyberSwap aggregator
3. Submits a `BATCH_REBALANCE` report that the receiver dispatches to each vault

### 5. PT Rollover

When PT positions expire, vaults automatically redeem matured PTs and reinvest into the current best PT market.

---

## 🔗 Chainlink Integrations

| Chainlink Service | Usage | Related Files |
|-------------------|-------|---------------|
| **CRE (Runtime Environment)** | Off-chain workflow execution with DON consensus | [main.ts](my-workflow/main.ts), [workflow.yaml](my-workflow/workflow.yaml), [config.production.json](my-workflow/config.production.json) |
| **CRE `IReceiver`** | On-chain report ingestion from CRE workflows | [GridCREReceiver.sol](gridStrategy-CRE/src/GridCREReceiver.sol) |
| **Data Feeds (Price Feeds)** | USDC/USDT/DAI and ETH/BTC price oracles for vault value calculation | [GridStrategy.sol](gridStrategy-CRE/src/GridStrategy.sol), [DeployGridStrategy.s.sol](gridStrategy-CRE/script/DeployGridStrategy.s.sol) |
| **CRE SDK** | `@chainlink/cre-sdk` — CronCapability, HTTPClient, EVMClient, consensus, report signing | [main.ts](my-workflow/main.ts), [package.json](my-workflow/package.json) |

---

## 🚀 Quick Start

### Prerequisites

```bash
# Install Bun
curl -fsSL https://bun.sh/install | bash

# Install CRE CLI
npm install -g @chainlink/cre-cli

# Install Foundry
curl -L https://foundry.paradigm.xyz | bash && foundryup
```

### Deploy Contracts

```bash
cd gridStrategy-CRE

export PRIVATE_KEY=<your-private-key>

forge script script/DeployGridStrategy.s.sol:DeployGridStrategy \
    --rpc-url https://arb1.arbitrum.io/rpc \
    --broadcast --verify
```

### Run CRE Workflow

```bash
cd my-workflow && bun install

# Simulate locally
cre workflow simulate ../my-workflow --target staging-settings

# Deploy to Chainlink DON
export CRE_ETH_PRIVATE_KEY=<your-private-key>
cre workflow deploy ../my-workflow --target production-settings
```

---

## 🔑 Deployed Contracts (Arbitrum Mainnet)

| Contract | Address |
|----------|---------|
| **GridVault** (Implementation) | [`0xfE919a43b730f3dBa1d78F2144a4faB89F8977C0`](https://arbiscan.io/address/0xfE919a43b730f3dBa1d78F2144a4faB89F8977C0) |
| **GridStrategyFactory** | [`0xF8a241EbE072949BDfeDEa1e4d920d8B2E680fe2`](https://arbiscan.io/address/0xF8a241EbE072949BDfeDEa1e4d920d8B2E680fe2) |
| **GridCREReceiver** | [`0xaBD946D61924968b56975007742abad2Eb246e04`](https://arbiscan.io/address/0xaBD946D61924968b56975007742abad2Eb246e04) |

> All contracts are verified on Arbiscan. The Factory uses the **EIP-1167 Minimal Proxy (Clone)** pattern — each user vault is a lightweight clone of the GridVault implementation, drastically reducing deployment gas costs.

---

## ✅ Simulation Result

The workflow has been successfully tested using the CRE CLI simulator against production settings:

```
$ cre workflow simulate my-workflow --target production-settings

✓ Workflow compiled
[SIMULATION] Simulator Initialized
[SIMULATION] Running trigger trigger=cron-trigger@1.0.0
[USER LOG] GridStrategy workflow triggered
[USER LOG] Step 1: Fetching best PT market...
[USER LOG] Found best market: 0x44688047c0a8bab55bf0b19f9d47d567b2c3319f with APY: 22.25%
[USER LOG] Market update report written. Status: 2
[USER LOG] Step 2: Checking vaults for rebalance...
[USER LOG] Found 1 vaults needing rebalance
[USER LOG] Rebalance report written. Status: 2, Vaults: 1

✓ Workflow Simulation Result:
"Updated best market: 0x44688047c0a8bab55bf0b19f9d47d567b2c3319f; Rebalanced 1 vaults"

[SIMULATION] Execution finished signal received
╭──────────────────────────────────────────────────────╮
│ Simulation complete! Ready to deploy your workflow?  │
╰──────────────────────────────────────────────────────╯
```

> **What this demonstrates:**
> - ✅ CRE workflow compiles and initializes correctly
> - ✅ Cron trigger fires and executes the handler
> - ✅ Pendle Finance API is queried successfully — best PT market discovered (APY: 22.25%)
> - ✅ DON consensus report is built and written on-chain (`Status: 2`)
> - ✅ Vault rebalance check runs against the live Arbitrum factory contract
> - ✅ Rebalance detection works — found 1 vault needing rebalance and built swap report

---

## 📁 Project Structure

```
my-project/
├── project.yaml                     # CRE project config (RPCs, chains)
├── gridStrategy-CRE/               # Solidity contracts (Foundry)
│   ├── src/
│   │   ├── GridStrategy.sol         # Factory + Vault logic
│   │   ├── GridCREReceiver.sol      # Chainlink CRE IReceiver
│   │   └── GridStrategyLib.sol      # CRE metadata parser
│   ├── script/
│   │   └── DeployGridStrategy.s.sol # Deployment script
│   └── lib/                         # Dependencies (OpenZeppelin, Pendle, Chainlink)
└── my-workflow/                     # CRE TypeScript workflow
    ├── main.ts                      # Workflow logic
    ├── workflow.yaml                # Workflow settings
    └── config.production.json       # Production config
```

---

## 📜 License

MIT
