import { callSDK } from './path-to-callSDK'; // Update with correct path

export async function swapTokenToPt() {
    const res = await callSDK<ConvertResponse>(`/v2/sdk/${CHAIN_ID}/convert`, {
        tokensIn: `${USDC_ADDRESS}`,
        amountsIn: 1000000000,
        tokensOut: `${PT_ADDRESS}`,
        receiver: RECEIVER_ADDRESS,
        slippage: 0.01,
        enableAggregator: true,
        aggregators: "kyberswap",
        additionalData: "impliedApy,effectiveApy",
    });
}