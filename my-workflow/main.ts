// GridStrategy CRE Workflow
// 功能:
// 1. 读取 Pendle Finance API，获取最优 PT 市场信息
// 2. 获取需要 rebalance 的 vault 列表
// 3. 调用 Pendle Swap API 获取 swap 路由数据
// 4. 执行 batchRebalance 操作

import {
  CronCapability,
  HTTPClient,
  EVMClient,
  handler,
  consensusIdenticalAggregation,
  Runner,
  prepareReportRequest,
  encodeCallMsg,
  type NodeRuntime,
  type Runtime,
} from "@chainlink/cre-sdk"
import {
  encodeAbiParameters,
  parseAbiParameters,
  encodeFunctionData,
  decodeFunctionResult,
  parseAbi,
  type Hex
} from "viem"

// ============ Configuration Types ============

type Config = {
  schedule: string
  pendleApiUrl: string
  factoryAddress: string
}

// ============ Pendle API Response Types ============

// Markets API 响应类型
interface PendleMarketsResponse {
  markets: Array<{
    address: string
    pt: string
    expiry: string
    details: {
      impliedApy: number
      liquidity: number
      aggregatedApy: number
    }
    underlyingAsset: string
  }>
}

// Convert API 响应类型
interface PendleSwapResponse {
  action: string
  routes: Array<{
    contractParamInfo: {
      method: string
      contractCallParams: any[]
    }
    tx: {
      data: string
      to: string
    }
    outputs: Array<{
      token: string
      amount: string
    }>
  }>
}

interface SwapParams {
  swapAggregator: string
  tokenMintSy: string
  swapType: number
  extRouter: string
  extCalldata: string
  needScale: boolean
}

interface RebalanceParams {
  swapBluechipToStable: SwapParams
  swapStableToBluechip: SwapParams
  minOutBluechip: bigint
  minOutStable: bigint
}

interface VaultRebalanceInfo {
  vault: string
  tokenIn: string
  tokenInAmount: bigint
  needsSellBluechip: boolean
}

// CRE Report 类型 (对应合约中的 CREReport 结构体)
interface CREReport {
  ptAddress: string
  marketAddress: string
  impliedApy: bigint // 18 decimals
}

// 报告类型枚举 (对应合约中的 ReportType)
enum ReportType {
  UPDATE_MARKET = 0,
  BATCH_REBALANCE = 1
}

// ============ Constants ============

const ARBITRUM_CHAIN_SELECTOR = EVMClient.SUPPORTED_CHAIN_SELECTORS["ethereum-mainnet-arbitrum-1"]
// Pendle API 端点
const PENDLE_CONVERT_API = "https://api-v2.pendle.finance/core/v2/sdk/42161/convert"
const PENDLE_MARKETS_API = "https://api-v2.pendle.finance/core/v1/42161/markets/active"
const KYBERSWAP_AGGREGATOR = "0xd4f480965d2347d421f1bec7f545682e5ec2151d"
const ZERO_ADDRESS = "0x0000000000000000000000000000000000000000"

// Arbitrum 代币地址
const TOKENS = {
  USDC: "0xaf88d065e77c8cC2239327C5EDb3A432268e5831",
  WETH: "0x82aF49447D8a07e3bd95BD0d56f35241523fBab1",
  WBTC: "0x2f2a2543B76A4166549F7aaB2e75Bef0aefC5B0f",
}

// Factory ABI
const FACTORY_ABI = parseAbi([
  "function vaultAddress(uint256) view returns (address)",
  "function getVaultCount() view returns (uint256)",
])

// Vault ABI
const VAULT_ABI = parseAbi([
  "function getParameters() view returns (uint256 chainid, address tokenIn, uint256 tokenInAmount)",
  "function checkNeedRebalance() view returns (bool needsRebalance, uint256 currentRatio, uint256 targetRatio)",
])

// ============ Workflow Initialization ============

const initWorkflow = (config: Config) => {
  const cron = new CronCapability()
  return [handler(cron.trigger({ schedule: config.schedule }), onCronTrigger)]
}

// ============ Pendle API Helpers ============

/**
 * 获取当前最高利率的 PT 市场
 * API: /core/v1/42161/markets/active
 * 返回 impliedApy 最高的活跃市场
 */
const fetchBestPTMarket = (
  nodeRuntime: NodeRuntime<Config>
): { ptAddress: string; marketAddress: string; impliedApy: number } | null => {
  const httpClient = new HTTPClient()

  const req = {
    url: `${PENDLE_MARKETS_API}?limit=20`,
    method: "GET" as const,
  }

  const resp = httpClient.sendRequest(nodeRuntime, req).result()
  const bodyText = new TextDecoder().decode(resp.body)
  const data: PendleMarketsResponse = JSON.parse(bodyText)

  if (!data.markets || data.markets.length === 0) {
    return null
  }

  // 找到 impliedApy 最高的市场
  let bestMarket = data.markets[0]
  for (const market of data.markets) {
    if (market.details?.impliedApy > (bestMarket.details?.impliedApy || 0)) {
      bestMarket = market
    }
  }

  // 提取 pt 地址（格式: "chainId-address" 或直接 address）
  let ptAddress = bestMarket.pt
  if (ptAddress.includes("-")) {
    ptAddress = ptAddress.split("-")[1]
  }

  return {
    ptAddress,
    marketAddress: bestMarket.address,
    impliedApy: bestMarket.details?.impliedApy || 0
  }
}

/**
 * 调用 Pendle Convert API v2 获取交换路由和 SwapParams
 * API 文档: https://api-v2.pendle.finance/core/v2/sdk/{chainId}/convert
 * 
 * 参数格式:
 * - tokensIn: 输入代币地址
 * - amountsIn: 输入数量
 * - tokensOut: 输出代币地址（可以是 PT/YT/LP 地址）
 * - slippage: 滑点容忍度 (0.01 = 1%)
 * - enableAggregator: 是否使用聚合器
 */
const fetchPendleConvertRoute = (
  nodeRuntime: NodeRuntime<Config>,
  tokenIn: string,
  tokenOut: string,
  amountIn: string,
  slippage: number = 0.01
): PendleSwapResponse => {
  const httpClient = new HTTPClient()

  // v2/sdk/convert API 使用复数形式参数
  const queryString = [
    `tokensIn=${tokenIn.toLowerCase()}`,
    `amountsIn=${amountIn}`,
    `tokensOut=${tokenOut.toLowerCase()}`,
    `slippage=${slippage.toString()}`,
    `enableAggregator=true`
  ].join("&")

  const req = {
    url: `${PENDLE_CONVERT_API}?${queryString}`,
    method: "GET" as const,
  }

  const resp = httpClient.sendRequest(nodeRuntime, req).result()
  const bodyText = new TextDecoder().decode(resp.body)
  return JSON.parse(bodyText)
}

/**
 * 从 Pendle API 响应中提取 SwapParams
 */
const extractSwapParams = (response: PendleSwapResponse, tokenMintSy: string): SwapParams => {
  if (!response.routes || response.routes.length === 0) {
    return {
      swapAggregator: ZERO_ADDRESS,
      tokenMintSy: tokenMintSy,
      swapType: 0,
      extRouter: ZERO_ADDRESS,
      extCalldata: "0x",
      needScale: false
    }
  }

  const route = response.routes[0]
  const method = route.contractParamInfo.method

  if (method === "swapTokensToTokens") {
    const swaps = route.contractParamInfo.contractCallParams[1]
    if (swaps && swaps.length > 0) {
      const swapData = swaps[0].swapData
      return {
        swapAggregator: route.contractParamInfo.contractCallParams[0] as string,
        tokenMintSy: tokenMintSy,
        swapType: swapData.swapType,
        extRouter: swapData.extRouter,
        extCalldata: swapData.extCalldata,
        needScale: swapData.needScale || false
      }
    }
  }

  return {
    swapAggregator: KYBERSWAP_AGGREGATOR,
    tokenMintSy: tokenMintSy,
    swapType: 0,
    extRouter: ZERO_ADDRESS,
    extCalldata: "0x",
    needScale: false
  }
}

// ============ Contract Read Helpers ============

/**
 * 读取合约数据
 */
const readContract = (
  runtime: Runtime<Config>,
  evmClient: EVMClient,
  contractAddress: string,
  calldata: Hex
): Uint8Array => {
  const result = evmClient.callContract(runtime, {
    call: encodeCallMsg({
      from: ZERO_ADDRESS as `0x${string}`,
      to: contractAddress as `0x${string}`,
      data: calldata
    })
  }).result()

  return result.data
}

/**
 * 获取需要 rebalance 的 vault 信息
 */
const getVaultsNeedingRebalance = (
  runtime: Runtime<Config>,
  evmClient: EVMClient,
  factoryAddress: string
): VaultRebalanceInfo[] => {
  const vaults: VaultRebalanceInfo[] = []

  // 读取 vault 数量
  const countCalldata = encodeFunctionData({
    abi: FACTORY_ABI,
    functionName: "getVaultCount"
  })

  const countResult = readContract(runtime, evmClient, factoryAddress, countCalldata)
  const vaultCount = decodeFunctionResult({
    abi: FACTORY_ABI,
    functionName: "getVaultCount",
    data: `0x${Buffer.from(countResult).toString('hex')}` as Hex
  }) as bigint

  // 遍历每个 vault 检查是否需要 rebalance
  for (let i = 0n; i < vaultCount; i++) {
    // 获取 vault 地址
    const vaultCalldata = encodeFunctionData({
      abi: FACTORY_ABI,
      functionName: "vaultAddress",
      args: [i]
    })

    const vaultResult = readContract(runtime, evmClient, factoryAddress, vaultCalldata)
    const vaultAddress = decodeFunctionResult({
      abi: FACTORY_ABI,
      functionName: "vaultAddress",
      data: `0x${Buffer.from(vaultResult).toString('hex')}` as Hex
    }) as string

    // 检查是否需要 rebalance
    const checkCalldata = encodeFunctionData({
      abi: VAULT_ABI,
      functionName: "checkNeedRebalance"
    })

    const checkResult = readContract(runtime, evmClient, vaultAddress, checkCalldata)
    const [needsRebalance] = decodeFunctionResult({
      abi: VAULT_ABI,
      functionName: "checkNeedRebalance",
      data: `0x${Buffer.from(checkResult).toString('hex')}` as Hex
    }) as [boolean, bigint, bigint]

    if (needsRebalance) {
      // 获取 rebalance 参数
      const paramsCalldata = encodeFunctionData({
        abi: VAULT_ABI,
        functionName: "getParameters"
      })

      const paramsResult = readContract(runtime, evmClient, vaultAddress, paramsCalldata)
      const [, tokenIn, tokenInAmount] = decodeFunctionResult({
        abi: VAULT_ABI,
        functionName: "getParameters",
        data: `0x${Buffer.from(paramsResult).toString('hex')}` as Hex
      }) as [bigint, string, bigint]

      // 判断是卖蓝筹币还是卖 PT
      const needsSellBluechip = tokenIn.toLowerCase() === TOKENS.WETH.toLowerCase() ||
        tokenIn.toLowerCase() === TOKENS.WBTC.toLowerCase()

      vaults.push({
        vault: vaultAddress,
        tokenIn,
        tokenInAmount,
        needsSellBluechip
      })
    }
  }

  return vaults
}

// ============ Report Building ============

/**
 * 构建 rebalance 参数
 */
const buildRebalanceParams = (
  nodeRuntime: NodeRuntime<Config>,
  vaultInfo: VaultRebalanceInfo,
  stableCoin: string
): RebalanceParams => {
  let swapBluechipToStable: SwapParams
  let swapStableToBluechip: SwapParams
  let minOutBluechip = 0n
  let minOutStable = 0n

  if (vaultInfo.needsSellBluechip) {
    // 卖蓝筹币买 PT
    const swapResponse = fetchPendleConvertRoute(
      nodeRuntime,
      vaultInfo.tokenIn,
      stableCoin,
      vaultInfo.tokenInAmount.toString(),
      0.01
    )

    swapBluechipToStable = extractSwapParams(swapResponse, stableCoin)
    swapStableToBluechip = {
      swapAggregator: ZERO_ADDRESS,
      tokenMintSy: stableCoin,
      swapType: 0,
      extRouter: ZERO_ADDRESS,
      extCalldata: "0x",
      needScale: false
    }

    if (swapResponse.routes && swapResponse.routes.length > 0) {
      const outputAmount = BigInt(swapResponse.routes[0].outputs[0].amount)
      minOutStable = outputAmount * 95n / 100n
    }
  } else {
    // 卖 PT 买蓝筹币
    swapBluechipToStable = {
      swapAggregator: ZERO_ADDRESS,
      tokenMintSy: stableCoin,
      swapType: 0,
      extRouter: ZERO_ADDRESS,
      extCalldata: "0x",
      needScale: false
    }

    const targetBluechip = TOKENS.WETH

    const swapResponse = fetchPendleConvertRoute(
      nodeRuntime,
      stableCoin,
      targetBluechip,
      vaultInfo.tokenInAmount.toString(),
      0.01
    )

    swapStableToBluechip = extractSwapParams(swapResponse, stableCoin)

    if (swapResponse.routes && swapResponse.routes.length > 0) {
      const outputAmount = BigInt(swapResponse.routes[0].outputs[0].amount)
      minOutBluechip = outputAmount * 95n / 100n
    }
  }

  return {
    swapBluechipToStable,
    swapStableToBluechip,
    minOutBluechip,
    minOutStable
  }
}

// ============ Main Workflow Handler ============

const onCronTrigger = (runtime: Runtime<Config>): string => {
  runtime.log("GridStrategy workflow triggered")

  const evmClient = new EVMClient(ARBITRUM_CHAIN_SELECTOR)
  const factoryAddress = runtime.config.factoryAddress
  const receiverAddress = factoryAddress.toLowerCase()
  const results: string[] = []

  // ========== 步骤 1: 更新最佳 PT 市场 ==========
  runtime.log("Step 1: Fetching best PT market...")

  const bestMarket = runtime.runInNodeMode(
    (nodeRuntime: NodeRuntime<Config>) => fetchBestPTMarket(nodeRuntime),
    consensusIdenticalAggregation<{ ptAddress: string; marketAddress: string; impliedApy: number } | null>()
  )().result()

  if (bestMarket) {
    runtime.log(`Found best market: ${bestMarket.marketAddress} with APY: ${(bestMarket.impliedApy * 100).toFixed(2)}%`)

    // 编码 CREReport (对应合约中的 CREReport 结构体)
    // impliedApy 转换为 18 decimals
    const impliedApyBigInt = BigInt(Math.floor(bestMarket.impliedApy * 1e18))

    const creReportData = encodeAbiParameters(
      parseAbiParameters("address ptAddress, address marketAddress, uint256 impliedApy"),
      [bestMarket.ptAddress as `0x${string}`, bestMarket.marketAddress as `0x${string}`, impliedApyBigInt]
    )

    // 编码为 RebalanceReport 格式 (reportType = 0 for UPDATE_MARKET)
    const updateMarketPayload = encodeAbiParameters(
      parseAbiParameters("uint8 reportType, bytes data"),
      [ReportType.UPDATE_MARKET, creReportData]
    )

    const updateMarketRequest = prepareReportRequest(updateMarketPayload)
    const updateMarketReport = runtime.report(updateMarketRequest).result()

    const updateResult = evmClient.writeReport(runtime, {
      receiver: receiverAddress,
      report: updateMarketReport,
      gasConfig: {
        gasLimit: "500000",
      },
    }).result()

    runtime.log(`Market update report written. Status: ${updateResult.txStatus}`)
    results.push(`Updated best market: ${bestMarket.marketAddress}`)
  } else {
    runtime.log("No best market found, skipping market update")
  }

  // ========== 步骤 2: 执行 Batch Rebalance ==========
  runtime.log("Step 2: Checking vaults for rebalance...")

  const vaultsToRebalance = getVaultsNeedingRebalance(runtime, evmClient, factoryAddress)

  if (vaultsToRebalance.length === 0) {
    runtime.log("No vaults need rebalancing")
    results.push("No vaults need rebalancing")
    return results.join("; ")
  }

  runtime.log(`Found ${vaultsToRebalance.length} vaults needing rebalance`)

  // 为每个 vault 构建 rebalance 参数
  const rebalanceParamsArray: RebalanceParams[] = runtime.runInNodeMode(
    (nodeRuntime: NodeRuntime<Config>) => {
      const params: RebalanceParams[] = []
      for (const vaultInfo of vaultsToRebalance) {
        const rebalanceParams = buildRebalanceParams(nodeRuntime, vaultInfo, TOKENS.USDC)
        params.push(rebalanceParams)
      }
      return params
    },
    consensusIdenticalAggregation<RebalanceParams[]>()
  )().result()

  // 编码 rebalance 参数
  const SWAP_PARAMS_TYPE = "(address swapAggregator, address tokenMintSy, uint256 swapType, address extRouter, bytes extCalldata, bool needScale)"
  const REBALANCE_PARAMS_ABI = parseAbiParameters(`${SWAP_PARAMS_TYPE} swapBluechipToStable, ${SWAP_PARAMS_TYPE} swapStableToBluechip, uint256 minOutBluechip, uint256 minOutStable`)

  const encodedParams = rebalanceParamsArray.map((params: RebalanceParams) => {
    return encodeAbiParameters(REBALANCE_PARAMS_ABI, [
      {
        swapAggregator: params.swapBluechipToStable.swapAggregator as `0x${string}`,
        tokenMintSy: params.swapBluechipToStable.tokenMintSy as `0x${string}`,
        swapType: BigInt(params.swapBluechipToStable.swapType),
        extRouter: params.swapBluechipToStable.extRouter as `0x${string}`,
        extCalldata: params.swapBluechipToStable.extCalldata as `0x${string}`,
        needScale: params.swapBluechipToStable.needScale
      },
      {
        swapAggregator: params.swapStableToBluechip.swapAggregator as `0x${string}`,
        tokenMintSy: params.swapStableToBluechip.tokenMintSy as `0x${string}`,
        swapType: BigInt(params.swapStableToBluechip.swapType),
        extRouter: params.swapStableToBluechip.extRouter as `0x${string}`,
        extCalldata: params.swapStableToBluechip.extCalldata as `0x${string}`,
        needScale: params.swapStableToBluechip.needScale
      },
      params.minOutBluechip,
      params.minOutStable
    ])
  })

  // 编码为 RebalanceReport 格式 (ReportType = 1 for BATCH_REBALANCE)
  const rebalancePayload = encodeAbiParameters(
    parseAbiParameters("uint8 reportType, bytes data"),
    [ReportType.BATCH_REBALANCE, encodeAbiParameters(parseAbiParameters("bytes[] params"), [encodedParams as `0x${string}`[]])]
  )

  const rebalanceRequest = prepareReportRequest(rebalancePayload)
  const rebalanceReport = runtime.report(rebalanceRequest).result()

  const rebalanceResult = evmClient.writeReport(runtime, {
    receiver: receiverAddress,
    report: rebalanceReport,
    gasConfig: {
      gasLimit: "2000000",
    },
  }).result()

  runtime.log(`Rebalance report written. Status: ${rebalanceResult.txStatus}, Vaults: ${vaultsToRebalance.length}`)
  results.push(`Rebalanced ${vaultsToRebalance.length} vaults`)

  return results.join("; ")
}

// ============ Main Entry Point ============

export async function main() {
  const runner = await Runner.newRunner<Config>()
  await runner.run(initWorkflow)
}
