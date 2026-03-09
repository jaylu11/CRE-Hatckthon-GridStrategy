// SPDX-License-Identifier: MIT
pragma solidity ^0.8.13;

import {Script, console} from "forge-std/Script.sol";
import {GridStrategyFactory, GridVault} from "../src/GridStrategy.sol";
import {GridCREReceiver} from "../src/GridCREReceiver.sol";

contract DeployGridStrategy is Script {
    // Arbitrum Mainnet 地址
    address constant USDC = 0xaf88d065e77c8cC2239327C5EDb3A432268e5831;
    address constant USDT = 0xFd086bC7CD5C481DCC9C85ebE478A1C0b69FCbb9;
    address constant DAI = 0xDA10009cBd5D07dd0CeCc66161FC93D7c9000da1;

    // WETH 和 WBTC
    address constant WETH = 0x82aF49447D8a07e3bd95BD0d56f35241523fBab1;
    address constant WBTC = 0x2f2a2543B76A4166549F7aaB2e75Bef0aefC5B0f;

    // Chainlink Price Feeds on Arbitrum
    address constant USDC_USD_FEED = 0x50834F3163758fcC1Df9973b6e91f0F0F0434aD3;
    address constant USDT_USD_FEED = 0x3f3f5dF88dC9F13eac63DF89EC16ef6e7E25DdE7;
    address constant DAI_USD_FEED = 0xc5C8E77B397E531B8EC06BFb0048328B30E9eCfB;
    address constant ETH_USD_FEED = 0x639Fe6ab55C921f74e7fac1ee960C0B6293ba612;
    address constant BTC_USD_FEED = 0x6CE185860a4963106506c203335a2910a0b65bE7;

    function run() external {
        vm.startBroadcast();

        // 稳定币和对应的价格源
        address[] memory stableCoins = new address[](3);
        stableCoins[0] = USDC;
        stableCoins[1] = USDT;
        stableCoins[2] = DAI;

        address[] memory priceFeeds = new address[](3);
        priceFeeds[0] = USDC_USD_FEED;
        priceFeeds[1] = USDT_USD_FEED;
        priceFeeds[2] = DAI_USD_FEED;

        // 蓝筹代币
        address[] memory blueChipTokens = new address[](2);
        blueChipTokens[0] = WETH;
        blueChipTokens[1] = WBTC;

        // 1. 部署 GridVault 实现合约 (用于 Clone)
        GridVault vaultImpl = new GridVault();
        console.log("GridVault implementation deployed at:", address(vaultImpl));

        // 2. 部署 GridStrategyFactory
        GridStrategyFactory factory = new GridStrategyFactory(
            true, // isActive
            stableCoins,
            priceFeeds,
            blueChipTokens
        );
        console.log("GridStrategyFactory deployed at:", address(factory));

        // 3. 设置 Vault 实现合约
        factory.setVaultImplementation(address(vaultImpl));
        console.log("Vault implementation linked to Factory");

        // 4. 部署 GridCREReceiver
        GridCREReceiver creReceiver = new GridCREReceiver(address(factory));
        console.log("GridCREReceiver deployed at:", address(creReceiver));

        // 5. 配置 Factory 的 CREReceiver
        factory.setCREReceiver(address(creReceiver));
        console.log("CREReceiver linked to Factory");

        // 6. 设置蓝筹代币价格源
        factory.setBlueChipPriceFeed("WETH", USDC, ETH_USD_FEED);
        factory.setBlueChipPriceFeed("WETH", USDT, ETH_USD_FEED);
        factory.setBlueChipPriceFeed("WETH", DAI, ETH_USD_FEED);

        factory.setBlueChipPriceFeed("WBTC", USDC, BTC_USD_FEED);
        factory.setBlueChipPriceFeed("WBTC", USDT, BTC_USD_FEED);
        factory.setBlueChipPriceFeed("WBTC", DAI, BTC_USD_FEED);
        console.log("Price feeds configured");

        // 7. 注意：部署后需要配置 CRE 权限
        // creReceiver.setCREConfig(senders, workflowNames, workflowOwners);

        vm.stopBroadcast();
    }
}
