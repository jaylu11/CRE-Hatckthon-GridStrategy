// SPDX-License-Identifier: MIT
pragma solidity ^0.8.13;

import {IERC20} from "openzeppelin/contracts/token/ERC20/IERC20.sol";
import {IERC20Metadata} from "openzeppelin/contracts/token/ERC20/extensions/IERC20Metadata.sol";
import {SafeERC20} from "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";
import {Ownable} from "openzeppelin/contracts/access/Ownable.sol";
import {ReentrancyGuard} from "openzeppelin/contracts/utils/ReentrancyGuard.sol";
import {Clones} from "openzeppelin/contracts/proxy/Clones.sol";
import {Initializable} from "openzeppelin/contracts/proxy/utils/Initializable.sol";
import {IPAllActionV3} from "pendle/interfaces/IPAllActionV3.sol";
import {
    TokenInput,
    TokenOutput,
    SwapData,
    SwapType,
    SwapDataExtra,
    IPSwapAggregator,
    createDefaultApproxParams,
    createEmptyLimitOrderData
} from "pendle/interfaces/IPAllActionTypeV3.sol";
import {IPMarket} from "pendle/interfaces/IPMarket.sol";
import {IPPYLpOracle} from "pendle/interfaces/IPPYLpOracle.sol";
import {AggregatorV3Interface} from "chainlink/src/v0.8/shared/interfaces/AggregatorV3Interface.sol";
/// @title GridStrategyFactory
/// @notice 管理用户的网格策略 Vault，支持蓝筹代币和 PT 之间的自动再平衡
/// @dev 所有 vault 操作都通过 factory 执行，支持 Chainlink CRE workflow 自动化

contract GridStrategyFactory is Ownable, ReentrancyGuard {
    using SafeERC20 for IERC20;

    // ============ Type Declarations ============

    struct GridInfo {
        address targetToken;
        string targetTokenSymbol;
        address targetTokenPriceFeed;
        address stableCoin;
        uint256 balanceRatio;
        uint256 rebalanceThreshold;
        uint256 depositAmount;
    }

    // ============ State Variables ============

    bool public isActive;
    address public vaultImplementation;
    address[] public vaultAddress;
    address[] public needRebalanceVaults;

    mapping(address stableCoin => address priceFeed) public stableCoinPriceFeed;
    mapping(string blueChipSymbol => mapping(address stableCoin => address priceFeed)) public blueChipPriceFeed;
    mapping(string blueChipSymbol => address priceFeed) public blueChipPriceFeedDirect;
    mapping(address user => address vault) public userToVault;
    mapping(address keeper => bool status) public isKeeper;
    mapping(string symbol => address tokenAddress) public blueChipTokenAddressBySymbol;

    // CRE 相关状态变量
    address public creReceiver;
    address public currentBestPT;
    address public currentBestMarket;
    uint256 public currentBestApy;
    uint256 public lastReportTimestamp;

    // ============ Events ============

    event Deposit(address indexed user, address indexed vault, address stableCoin, uint256 amount);
    event VaultCreated(address indexed user, address indexed vault);
    event KeeperUpdated(address indexed keeper, bool status);
    event VaultTargetMarketSet(address indexed vault, address market);
    event VaultPTBought(address indexed vault, uint256 amountIn, uint256 ptOut);
    event VaultRebalanced(address indexed vault);
    event VaultRolledOver(address indexed vault, uint256 totalPtOut);
    event VaultWithdrawn(address indexed vault, address indexed user);
    event VaultStateChanged(address indexed vault, bool active);
    event CREReportReceived(address indexed ptAddress, address indexed marketAddress, uint256 impliedApy);
    event CRERebalanceTriggered(uint256 vaultCount);
    event CREReceiverUpdated(address indexed receiver);

    // ============ Errors ============

    error InsufficientDepositAmount();
    error UnsupportedStableCoin();
    error StrategyInactive();
    error InvalidBlueChipToken();
    error VaultNotFound();
    error NotVaultOwner();
    error NotKeeperOrOwner();
    error InvalidRatio();
    error NotCREReceiver();
    error VaultImplementationNotSet();

    // ============ Modifiers ============

    modifier moreThanZero(uint256 amount) {
        if (amount == 0) revert InsufficientDepositAmount();
        _;
    }

    modifier onlyWhenActive() {
        if (!isActive) revert StrategyInactive();
        _;
    }

    modifier isAllowedToken(address token) {
        if (stableCoinPriceFeed[token] == address(0)) revert UnsupportedStableCoin();
        _;
    }

    modifier onlyVaultOwner(address vault) {
        if (userToVault[msg.sender] != vault) revert NotVaultOwner();
        _;
    }

    modifier onlyKeeperOrVaultOwner(address vault) {
        if (!isKeeper[msg.sender] && userToVault[msg.sender] != vault) revert NotKeeperOrOwner();
        _;
    }

    // ============ Constructor ============

    constructor(
        bool _isActive,
        address[] memory _stableCoins,
        address[] memory _priceFeeds,
        address[] memory _blueChipTokens
    ) Ownable(msg.sender) {
        if (_stableCoins.length != _priceFeeds.length) revert UnsupportedStableCoin();

        for (uint256 i = 0; i < _stableCoins.length; i++) {
            stableCoinPriceFeed[_stableCoins[i]] = _priceFeeds[i];
        }

        blueChipTokenAddressBySymbol["WETH"] = _blueChipTokens[0];
        blueChipTokenAddressBySymbol["WBTC"] = _blueChipTokens[1];
        isActive = _isActive;
    }

    // ============ External Functions - Admin ============

    /// @notice 设置蓝筹代币价格源
    function setBlueChipPriceFeed(string calldata blueChipSymbol, address stableCoin, address priceFeed)
        external
        onlyOwner
    {
        blueChipPriceFeed[blueChipSymbol][stableCoin] = priceFeed;
        blueChipPriceFeedDirect[blueChipSymbol] = priceFeed;
    }

    /// @notice 设置稳定币价格源
    function setStableCoinPriceFeed(address stableCoin, address priceFeed) external onlyOwner {
        stableCoinPriceFeed[stableCoin] = priceFeed;
    }

    /// @notice 设置策略激活状态
    function setActive(bool _isActive) external onlyOwner {
        isActive = _isActive;
    }

    /// @notice 设置 Vault 实现合约地址
    function setVaultImplementation(address impl) external onlyOwner {
        vaultImplementation = impl;
    }

    /// @notice 设置 keeper 状态
    function setKeeper(address keeper, bool status) external onlyOwner {
        isKeeper[keeper] = status;
        emit KeeperUpdated(keeper, status);
    }

    // ============ External Functions - CRE ============

    /// @notice 设置 CRE Receiver 合约地址
    function setCREReceiver(address receiver) external onlyOwner {
        creReceiver = receiver;
        emit CREReceiverUpdated(receiver);
    }

    /// @notice 更新最佳市场信息（由 CREReceiver 调用）
    function updateBestMarket(address pt, address market, uint256 apy) external {
        if (msg.sender != creReceiver && msg.sender != owner()) revert NotCREReceiver();
        currentBestPT = pt;
        currentBestMarket = market;
        currentBestApy = apy;
        lastReportTimestamp = block.timestamp;
        _updateVaultsTargetMarket(market);
        emit CREReportReceived(pt, market, apy);
    }

    /// @notice 执行批量 rebalance（由 CREReceiver 调用）
    function executeBatchRebalance(GridVault.RebalanceParams[] calldata params) external {
        if (msg.sender != creReceiver && msg.sender != owner()) revert NotCREReceiver();
        address[] memory vaults = getVaultsNeedingRebalance();
        uint256 count = vaults.length < params.length ? vaults.length : params.length;
        for (uint256 i = 0; i < count; i++) {
            if (vaults[i] != address(0)) {
                try GridVault(vaults[i]).executeRebalance(params[i]) {
                    emit VaultRebalanced(vaults[i]);
                } catch {
                    continue;
                }
            }
        }
        emit CRERebalanceTriggered(count);
    }

    /// @notice 更新所有活跃 vault 的目标市场
    function _updateVaultsTargetMarket(address market) internal {
        for (uint256 i = 0; i < vaultAddress.length; i++) {
            GridVault vault = GridVault(vaultAddress[i]);
            if (vault.isActive()) {
                vault.setTargetMarket(market);
                emit VaultTargetMarketSet(vaultAddress[i], market);
            }
        }
    }

    // ============ External View Functions - CRE ============

    /// @notice 获取当前最佳 PT 市场信息
    function getCurrentBestMarket()
        external
        view
        returns (address pt, address market, uint256 apy, uint256 timestamp)
    {
        return (currentBestPT, currentBestMarket, currentBestApy, lastReportTimestamp);
    }

    // ============ External Functions - User ============

    /// @notice 用户存款并创建 vault
    function deposit(
        address stable,
        uint256 amount,
        uint256 balanceRatio,
        uint256 rebalanceThreshold,
        string calldata blueChipTokenSymbol
    ) external moreThanZero(amount) isAllowedToken(stable) nonReentrant onlyWhenActive {
        if (vaultImplementation == address(0)) revert VaultImplementationNotSet();
        address targetToken = blueChipTokenAddressBySymbol[blueChipTokenSymbol];
        if (targetToken == address(0)) revert InvalidBlueChipToken();
        if (balanceRatio > 100) revert InvalidRatio();
        GridInfo memory gridInfo = GridInfo({
            targetToken: targetToken,
            targetTokenSymbol: blueChipTokenSymbol,
            targetTokenPriceFeed: blueChipPriceFeed[blueChipTokenSymbol][stable],
            stableCoin: stable,
            balanceRatio: balanceRatio,
            rebalanceThreshold: rebalanceThreshold,
            depositAmount: amount
        });

        address vaultAddr = Clones.clone(vaultImplementation);
        GridVault(vaultAddr).initialize(msg.sender, gridInfo);

        userToVault[msg.sender] = vaultAddr;
        vaultAddress.push(vaultAddr);
        IERC20(stable).safeTransferFrom(msg.sender, vaultAddr, amount);

        emit VaultCreated(msg.sender, vaultAddr);
        emit Deposit(msg.sender, vaultAddr, stable, amount);
    }

    /// @notice 用户提取 vault 中的所有资产
    function delegateWithdraw(address vault) external onlyVaultOwner(vault) returns (bool) {
        if (vault == address(0)) revert VaultNotFound();
        GridVault(vault).withdrawAll();
        emit VaultWithdrawn(vault, msg.sender);
        return true;
    }

    /// @notice 更改 vault 的激活状态
    function changeVaultState(address vault, bool active) external onlyVaultOwner(vault) {
        if (vault == address(0)) revert VaultNotFound();
        GridVault(vault).changeState(active);
        emit VaultStateChanged(vault, active);
    }

    // ============ External Functions - Vault Operations ============

    /// @notice 设置 vault 的目标市场
    function batchSetVaultTargetMarket(address market) external onlyOwner onlyWhenActive {
        for (uint256 i = 0; i < vaultAddress.length; i++) {
            GridVault(vaultAddress[i]).setTargetMarket(market);
            emit VaultTargetMarketSet(vaultAddress[i], market);
        }
    }

    /// @notice 初始化 vault - 将稳定币按 balanceRatio 分配购买 PT 和蓝筹币
    function initializeVault(address vault, GridVault.BuyPTParams calldata params)
        external
        onlyKeeperOrVaultOwner(vault)
        onlyWhenActive
        nonReentrant
        returns (uint256 netPtOut)
    {
        if (vault == address(0)) revert VaultNotFound();
        netPtOut = GridVault(vault).initializeVault(params);
        emit VaultPTBought(vault, params.amountIn, netPtOut);
    }

    /// @notice 为指定 vault 购买 PT（追加购买）
    function buyPtForVault(address vault, GridVault.BuyPTParams calldata params)
        external
        onlyKeeperOrVaultOwner(vault)
        onlyWhenActive
        nonReentrant
        returns (uint256 netPtOut)
    {
        if (vault == address(0)) revert VaultNotFound();
        netPtOut = GridVault(vault).buyCurrentBestPT(params);
        emit VaultPTBought(vault, params.amountIn, netPtOut);
    }

    // ============ External Functions - Batch Operations ============

    /// @notice 批量执行 rebalance
    function batchRebalance(GridVault.RebalanceParams[] calldata params)
        external
        onlyWhenActive
        onlyOwner
        nonReentrant
    {
        address[] memory vaults = getVaultsNeedingRebalance();
        for (uint256 i = 0; i < vaults.length; i++) {
            if (vaults[i] != address(0)) {
                _rebalanceVault(vaults[i], params[i]);
            }
        }
    }

    /// @notice 批量执行 rollover
    function batchRollover(GridVault.RolloverParams[] calldata params) external onlyWhenActive onlyOwner nonReentrant {
        address[] memory vaults = getVaultsWithExpiredPT();
        for (uint256 i = 0; i < vaults.length; i++) {
            if (vaults[i] != address(0)) {
                _rolloverVault(vaults[i], params[i]);
            }
        }
    }

    // ============ Public View Functions ============

    /// @notice 批量检查需要 rebalance 的 vault
    function getVaultsNeedingRebalance() public returns (address[] memory vaultsNeedingRebalance) {
        uint256 count = 0;
        for (uint256 i = 0; i < vaultAddress.length; i++) {
            GridVault vault = GridVault(vaultAddress[i]);
            (bool needsRebalance,,) = vault.checkNeedRebalance();
            if (needsRebalance && vault.isActive()) count++;
        }

        vaultsNeedingRebalance = new address[](count);
        uint256 index = 0;
        for (uint256 i = 0; i < vaultAddress.length; i++) {
            GridVault vault = GridVault(vaultAddress[i]);
            (bool needsRebalance,,) = vault.checkNeedRebalance();
            if (needsRebalance && vault.isActive()) {
                needRebalanceVaults.push(vaultAddress[i]);
                vaultsNeedingRebalance[index++] = vaultAddress[i];
            }
        }
    }

    /// @notice 批量检查有到期 PT 的 vault
    function getVaultsWithExpiredPT() public view returns (address[] memory vaultsWithExpiredPT) {
        uint256 count = 0;
        for (uint256 i = 0; i < vaultAddress.length; i++) {
            if (GridVault(vaultAddress[i]).hasExpiredPT()) count++;
        }

        vaultsWithExpiredPT = new address[](count);
        uint256 index = 0;
        for (uint256 i = 0; i < vaultAddress.length; i++) {
            if (GridVault(vaultAddress[i]).hasExpiredPT()) {
                vaultsWithExpiredPT[index++] = vaultAddress[i];
            }
        }
    }

    // ============ External View Functions ============

    function getUserVault(address user) external view returns (address) {
        return userToVault[user];
    }

    function getVaultCount() external view returns (uint256) {
        return vaultAddress.length;
    }

    // ============ Internal Functions ============

    function _rebalanceVault(address vault, GridVault.RebalanceParams calldata params) internal {
        GridVault(vault).executeRebalance(params);
        emit VaultRebalanced(vault);
    }

    function _rolloverVault(address vault, GridVault.RolloverParams calldata params) internal {
        uint256 totalPtOut = GridVault(vault).rolloverExpiredPT(params);
        emit VaultRolledOver(vault, totalPtOut);
    }
}

/// @title GridVault
/// @notice 用户专属的网格策略 Vault，管理 PT 和蓝筹代币的持仓
contract GridVault is Initializable {
    using SafeERC20 for IERC20;

    // ============ Type Declarations ============

    struct TokenBalance {
        uint256 currentBluechipBalance;
        uint256 currentPTBalance;
    }

    struct SwapParams {
        address swapAggregator;
        address tokenMintSy;
        uint256 swapType;
        address extRouter;
        bytes extCalldata;
        bool needScale;
    }

    struct BuyPTParams {
        uint256 amountIn;
        uint256 minPtOut;
        address targetPT;
        SwapParams swap;
    }

    struct RebalanceParams {
        SwapParams swapBluechipToStable;
        SwapParams swapStableToBluechip;
        uint256 minOutBluechip;
        uint256 minOutStable;
    }

    struct RolloverParams {
        address newMarket;
        address newPT;
        uint256 minPtOut;
        SwapParams swap;
    }

    // ============ Constants ============

    address public constant PENDLE_ROUTER_V4 = 0x888888888889758F76e7103c6CbF23ABbF58F946;
    address public constant PENDLE_ORACLE = 0x1Fd95db7B7C0067De8D45C0cb35D59796adfD187;
    uint32 public constant TWAP_DURATION = 900;

    // ============ Immutables ============

    address public owner;
    address public gridStrategyFactory;

    // ============ State Variables ============

    IPAllActionV3 private pendleRouter;
    IPPYLpOracle private pendleOracle;

    GridStrategyFactory.GridInfo public gridInfo;
    TokenBalance public tokenBalance;
    address public targetMarket;
    address[] public purchasedPTs;
    bool public needRebalance;
    bool public isActive;

    mapping(address pt => address market) public ptToMarket;
    mapping(address market => address pt) public marketToPt;
    mapping(address pt => bool matured) public isPtMatured;

    // ============ Events ============

    event PTAutobuyExecuted(address indexed buyer, uint256 amountIn, uint256 ptOut);
    event RolloverExecuted(address indexed executor, uint256 totalRedeemed, uint256 totalPtOut, address newPT);
    event Rebalanced(uint256 oldRatio, uint256 newRatio, uint256 bluechipBalance, uint256 ptBalance);
    event GridInfoUpdated(uint256 balanceRatio, uint256 rebalanceThreshold);
    event DepositAdded(uint256 amount, uint256 newTotal);
    event TargetMarketSet(address market);
    event StateChanged(bool active);
    event WithdrawAll(address indexed owner);

    // ============ Errors ============

    error OnlyGridStrategyFactory();
    error OnlyOwner();
    error TargetMarketNotSet();
    error PriceFeedNotSet();
    error InvalidPrice();
    error RebalanceNotNeeded();
    error NoExpiredPT();

    // ============ Modifiers ============

    modifier onlyVaultOwner() {
        if (msg.sender != owner) revert OnlyOwner();
        _;
    }

    modifier onlyFactory() {
        if (msg.sender != gridStrategyFactory) revert OnlyGridStrategyFactory();
        _;
    }

    // ============ Constructor ============

    /// @custom:oz-upgrades-unsafe-allow constructor
    constructor() {
        _disableInitializers();
    }

    // ============ Initializer ============

    function initialize(address _owner, GridStrategyFactory.GridInfo memory _gridInfo) external initializer {
        owner = _owner;
        gridStrategyFactory = msg.sender;
        gridInfo = _gridInfo;
        needRebalance = true;
        isActive = true;

        pendleRouter = IPAllActionV3(PENDLE_ROUTER_V4);
        pendleOracle = IPPYLpOracle(PENDLE_ORACLE);
    }

    // ============ External Functions ============

    /// @notice 设置目标市场
    function setTargetMarket(address market) external onlyFactory {
        targetMarket = market;
        emit TargetMarketSet(market);
    }

    /// @notice 初始化 vault - 将稳定币按 balanceRatio 分配购买 PT 和蓝筹币
    /// @dev 仅在 vault 刚创建时调用（PT 和蓝筹币余额均为 0）
    function initializeVault(BuyPTParams calldata params) external onlyFactory returns (uint256 netPtOut) {
        if (targetMarket == address(0)) revert TargetMarketNotSet();
        // 只能在初始状态调用
        require(
            tokenBalance.currentPTBalance == 0 && tokenBalance.currentBluechipBalance == 0, "Vault already initialized"
        );

        address depositCoin = gridInfo.stableCoin;
        uint256 totalStable = IERC20(depositCoin).balanceOf(address(this));

        // 计算 PT 和蓝筹币各自的份额
        // balanceRatio 是 PT 占总价值的百分比
        uint256 amountForPT = (totalStable * gridInfo.balanceRatio) / 100;

        // 1. 购买 PT
        IERC20(depositCoin).forceApprove(PENDLE_ROUTER_V4, amountForPT);
        TokenInput memory input = _createTokenInput(depositCoin, amountForPT, params.swap);
        (netPtOut,,) = pendleRouter.swapExactTokenForPt(
            address(this),
            targetMarket,
            params.minPtOut,
            createDefaultApproxParams(),
            input,
            createEmptyLimitOrderData()
        );

        purchasedPTs.push(params.targetPT);
        ptToMarket[params.targetPT] = targetMarket;
        marketToPt[targetMarket] = params.targetPT;
        tokenBalance.currentPTBalance += netPtOut;

        // 2. 购买蓝筹币（包括 PT 购买后可能退还的稳定币）
        uint256 remainingStable = IERC20(depositCoin).balanceOf(address(this));
        if (remainingStable > 0) {
            _swapStableToBluechipToken(remainingStable, params.swap);
        }

        emit PTAutobuyExecuted(msg.sender, amountForPT, netPtOut);
    }

    /// @notice 购买当前最优 PT（用于追加购买，非初始化）
    function buyCurrentBestPT(BuyPTParams calldata params) external onlyFactory returns (uint256 netPtOut) {
        if (targetMarket == address(0)) revert TargetMarketNotSet();

        address depositCoin = gridInfo.stableCoin;
        IERC20(depositCoin).forceApprove(PENDLE_ROUTER_V4, params.amountIn);

        TokenInput memory input = _createTokenInput(depositCoin, params.amountIn, params.swap);
        (netPtOut,,) = pendleRouter.swapExactTokenForPt(
            address(this),
            targetMarket,
            params.minPtOut,
            createDefaultApproxParams(),
            input,
            createEmptyLimitOrderData()
        );

        // 将剩余稳定币兑换为 bluechip token
        uint256 remainingStable = IERC20(depositCoin).balanceOf(address(this));
        if (remainingStable > 0) {
            _swapStableToBluechipToken(remainingStable, params.swap);
        }

        purchasedPTs.push(params.targetPT);
        ptToMarket[params.targetPT] = targetMarket;
        marketToPt[targetMarket] = params.targetPT;
        tokenBalance.currentPTBalance += netPtOut;

        emit PTAutobuyExecuted(msg.sender, params.amountIn, netPtOut);
    }

    /// @notice 执行自动 rebalance
    /// @dev 考虑合约中的稳定币余额（用户追加存款等），优先使用稳定币余额进行再平衡
    function executeRebalance(RebalanceParams calldata params) external onlyFactory {
        (bool needsRebalance, uint256 currentRatio,) = checkNeedRebalance();
        if (!needsRebalance) revert RebalanceNotNeeded();

        (uint256 bluechipValue, uint256 ptValue, uint256 stableValue,) = calculateBothValueRatio();
        uint256 totalValue = bluechipValue + ptValue + stableValue;

        // balanceRatio 是 PT 占总价值的百分比 (0-100)
        uint256 targetPtValue = (totalValue * gridInfo.balanceRatio) / 100;
        uint256 targetBluechipValue = totalValue - targetPtValue;

        // 获取可用的稳定币余额
        uint256 stableBalance = IERC20(gridInfo.stableCoin).balanceOf(address(this));

        if (ptValue < targetPtValue) {
            // PT 不足，需要买 PT
            uint256 ptDeficit = targetPtValue - ptValue;

            if (stableValue >= ptDeficit && stableBalance > 0) {
                // 优先用稳定币直接买 PT
                uint256 stableToUse = _usdValueToStableAmount(ptDeficit);
                if (stableToUse > stableBalance) stableToUse = stableBalance;
                _buyPTWithStable(stableToUse, params);
            } else if (stableBalance > 0) {
                // 先把所有稳定币买 PT，再卖蓝筹币补差额
                _buyPTWithStable(stableBalance, params);
                uint256 remainingDeficit = ptDeficit - stableValue;
                if (remainingDeficit > 0 && bluechipValue > targetBluechipValue) {
                    _sellBluechipForPT(remainingDeficit, params);
                }
            } else {
                // 没有稳定币，卖蓝筹币买 PT
                _sellBluechipForPT(ptDeficit, params);
            }
        } else if (ptValue > targetPtValue) {
            // PT 过多，卖 PT 买蓝筹币
            uint256 ptExcess = ptValue - targetPtValue;
            _sellPTForBluechip(ptExcess, params);
        }

        needRebalance = false;
        (,,, uint256 newRatio) = calculateBothValueRatio();
        emit Rebalanced(currentRatio, newRatio, tokenBalance.currentBluechipBalance, tokenBalance.currentPTBalance);
    }

    /// @notice Rollover 到期的 PT 到新 PT
    function rolloverExpiredPT(RolloverParams calldata params) external onlyFactory returns (uint256 totalPtOut) {
        uint256 totalRedeemed = _redeemAllExpiredPT(params);
        if (totalRedeemed == 0) revert NoExpiredPT();

        targetMarket = params.newMarket;
        totalPtOut = _buyNewPT(params, totalRedeemed);

        purchasedPTs.push(params.newPT);
        ptToMarket[params.newPT] = params.newMarket;

        emit RolloverExecuted(msg.sender, totalRedeemed, totalPtOut, params.newPT);
    }

    /// @notice 提取所有资产到用户地址
    function withdrawAll() external onlyFactory {
        // 转移所有 PT 到用户地址
        for (uint256 i = 0; i < purchasedPTs.length; i++) {
            address pt = purchasedPTs[i];
            uint256 ptBalance = IERC20(pt).balanceOf(address(this));
            if (ptBalance > 0) {
                IERC20(pt).safeTransfer(owner, ptBalance);
            }
        }

        // 转移所有蓝筹代币到用户地址
        uint256 bluechipBalance = tokenBalance.currentBluechipBalance;
        if (bluechipBalance > 0) {
            IERC20(gridInfo.targetToken).safeTransfer(owner, bluechipBalance);
        }
        IERC20(gridInfo.stableCoin).safeTransfer(owner, IERC20(gridInfo.stableCoin).balanceOf(address(this)));

        // 重置状态
        tokenBalance.currentBluechipBalance = 0;
        tokenBalance.currentPTBalance = 0;
        delete purchasedPTs;
        isActive = false;

        emit WithdrawAll(owner);
    }

    /// @notice 更改 vault 激活状态
    function changeState(bool active) external onlyFactory {
        isActive = active;
        emit StateChanged(active);
    }

    /// @notice 更新 GridInfo 参数
    function updateGridInfo(uint256 _balanceRatio, uint256 _rebalanceThreshold) external onlyVaultOwner {
        gridInfo.balanceRatio = _balanceRatio;
        gridInfo.rebalanceThreshold = _rebalanceThreshold;
        emit GridInfoUpdated(_balanceRatio, _rebalanceThreshold);
    }

    /// @notice 追加存款
    function addDeposit(uint256 amount) external onlyVaultOwner {
        gridInfo.depositAmount += amount;
        emit DepositAdded(amount, gridInfo.depositAmount);
    }

    // ============ Public View Functions ============

    /// @notice 计算蓝筹代币、PT 和稳定币的价值及 PT 占比
    /// @dev 所有价值统一转换为 USD 价值（18 decimals）
    /// @return bluechipValue 蓝筹代币的 USD 价值
    /// @return ptValue PT 的 USD 价值
    /// @return stableValue 合约中稳定币余额的 USD 价值
    /// @return ratio PT 占总价值的百分比
    function calculateBothValueRatio()
        public
        view
        returns (uint256 bluechipValue, uint256 ptValue, uint256 stableValue, uint256 ratio)
    {
        // 1. 计算蓝筹代币价值
        address priceFeed =
            GridStrategyFactory(gridStrategyFactory).blueChipPriceFeed(gridInfo.targetTokenSymbol, gridInfo.stableCoin);
        if (priceFeed == address(0)) revert PriceFeedNotSet();

        int256 bluechipPrice = _getLatestPrice(priceFeed);
        if (bluechipPrice <= 0) revert InvalidPrice();

        uint8 priceDecimals = AggregatorV3Interface(priceFeed).decimals();
        uint8 tokenDecimals = IERC20Metadata(gridInfo.targetToken).decimals();

        bluechipValue = (tokenBalance.currentBluechipBalance * uint256(bluechipPrice) * 1e18) / (10 ** tokenDecimals)
            / (10 ** priceDecimals);

        // 2. 计算 PT 价值
        ptValue = _calculatePTValue();

        // 3. 计算稳定币余额价值
        stableValue = _calculateStableValue();

        // 4. 计算 PT 占总价值的百分比
        uint256 totalValue = bluechipValue + ptValue + stableValue;
        ratio = totalValue > 0 ? (ptValue * 100) / totalValue : 0;
    }

    /// @notice 检查是否需要 rebalance
    function checkNeedRebalance()
        public
        view
        returns (bool needsRebalance, uint256 currentRatio, uint256 targetRatio)
    {
        (,,, currentRatio) = calculateBothValueRatio();
        targetRatio = gridInfo.balanceRatio;
        uint256 threshold = gridInfo.rebalanceThreshold;

        uint256 diff = currentRatio > targetRatio ? currentRatio - targetRatio : targetRatio - currentRatio;
        needsRebalance = diff > threshold;
    }

    /// @notice 获取 rebalance 参数
    /// @dev 仅在初始化后调用，返回需要卖出的 token 和数量以达到 balanceRatio
    /// @dev 如果合约中有稳定币余额，将 tokenIn 返回为稳定币地址（表示可直接使用稳定币购买 PT）
    /// @return chainid 链 ID
    /// @return tokenIn 需要卖出的 token 地址
    /// @return tokenInAmount 需要卖出的数量
    function getParameters() external view returns (uint256 chainid, address tokenIn, uint256 tokenInAmount) {
        chainid = block.chainid;

        // 获取当前价值（18 decimals USD），包含稳定币余额
        (uint256 bluechipValue, uint256 ptValue, uint256 stableValue,) = calculateBothValueRatio();
        uint256 totalValue = bluechipValue + ptValue + stableValue;

        // 计算目标价值
        // balanceRatio 是 PT 占总价值的百分比
        uint256 targetPtValue = (totalValue * gridInfo.balanceRatio) / 100;

        if (ptValue > targetPtValue) {
            // PT 价值过高，需要卖 PT 买蓝筹币
            tokenIn = marketToPt[targetMarket];
            uint256 sellValue = ptValue - targetPtValue;

            // 从 USD 价值（18 decimals）转换为 PT 数量
            address stablePriceFeed = GridStrategyFactory(gridStrategyFactory).stableCoinPriceFeed(gridInfo.stableCoin);
            int256 stablePrice = stablePriceFeed != address(0) ? _getLatestPrice(stablePriceFeed) : int256(1e8);
            uint8 stablePriceDecimals =
                stablePriceFeed != address(0) ? AggregatorV3Interface(stablePriceFeed).decimals() : 8;

            // 先将 USD 价值转为稳定币价值
            uint256 assetValue = (sellValue * (10 ** stablePriceDecimals)) / uint256(stablePrice);

            // 再转换为 PT 数量
            uint256 ptToAssetRate = pendleOracle.getPtToAssetRate(targetMarket, TWAP_DURATION);
            tokenInAmount = (assetValue * 1e18) / ptToAssetRate;
        } else if (ptValue < targetPtValue) {
            // PT 不足，需要买 PT
            uint256 ptDeficit = targetPtValue - ptValue;

            if (stableValue >= ptDeficit) {
                // 有足够的稳定币直接买 PT，返回稳定币信息
                tokenIn = gridInfo.stableCoin;
                uint8 stableDecimals = IERC20Metadata(gridInfo.stableCoin).decimals();
                address stablePriceFeed =
                    GridStrategyFactory(gridStrategyFactory).stableCoinPriceFeed(gridInfo.stableCoin);
                int256 stablePrice = stablePriceFeed != address(0) ? _getLatestPrice(stablePriceFeed) : int256(1e8);
                uint8 stablePriceDecimals =
                    stablePriceFeed != address(0) ? AggregatorV3Interface(stablePriceFeed).decimals() : 8;
                tokenInAmount =
                    (ptDeficit * (10 ** stableDecimals) * (10 ** stablePriceDecimals)) / (uint256(stablePrice) * 1e18);
            } else {
                // 蓝筹币价值过高，需要卖蓝筹币买 PT（扣除可用的稳定币后）
                tokenIn = gridInfo.targetToken;
                uint256 sellValue = ptDeficit - stableValue;

                // 从 USD 价值（18 decimals）转换为蓝筹币数量
                address priceFeed =
                    GridStrategyFactory(gridStrategyFactory).blueChipPriceFeedDirect(gridInfo.targetTokenSymbol);
                int256 bluechipPrice = _getLatestPrice(priceFeed);
                uint8 priceDecimals = AggregatorV3Interface(priceFeed).decimals();
                uint8 tokenDecimals = IERC20Metadata(gridInfo.targetToken).decimals();

                tokenInAmount =
                    (sellValue * (10 ** tokenDecimals) * (10 ** priceDecimals)) / (uint256(bluechipPrice) * 1e18);
            }
        }
    }

    // ============ External View Functions ============

    function getBlueChipToken() external view returns (address) {
        return gridInfo.targetToken;
    }

    function getDepositCoin() external view returns (address) {
        return gridInfo.stableCoin;
    }

    function getGridInfo() external view returns (GridStrategyFactory.GridInfo memory) {
        return gridInfo;
    }

    function getTokenBalance() external view returns (TokenBalance memory) {
        return tokenBalance;
    }

    function getNeedRebalance() external view returns (bool) {
        return needRebalance;
    }

    function getExpiredPTCount() external view returns (uint256 count) {
        for (uint256 i = 0; i < purchasedPTs.length; i++) {
            address pt = purchasedPTs[i];
            address market = ptToMarket[pt];
            if (market != address(0) && IPMarket(market).isExpired()) {
                count++;
            }
        }
    }

    function hasExpiredPT() external view returns (bool) {
        for (uint256 i = 0; i < purchasedPTs.length; i++) {
            address pt = purchasedPTs[i];
            address market = ptToMarket[pt];
            if (market != address(0) && IPMarket(market).isExpired()) {
                if (IERC20(pt).balanceOf(address(this)) > 0) return true;
            }
        }
        return false;
    }

    function getPurchasedPTsCount() external view returns (uint256) {
        return purchasedPTs.length;
    }

    // ============ Internal Functions ============

    function _getLatestPrice(address priceFeed) internal view returns (int256) {
        (, int256 price,,,) = AggregatorV3Interface(priceFeed).latestRoundData();
        return price;
    }

    /// @notice 计算所有 PT 的 USD 价值（18 decimals）
    function _calculatePTValue() internal view returns (uint256 totalValue) {
        address stablePriceFeed = GridStrategyFactory(gridStrategyFactory).stableCoinPriceFeed(gridInfo.stableCoin);
        int256 stablePrice = stablePriceFeed != address(0) ? _getLatestPrice(stablePriceFeed) : int256(1e8);
        uint8 stablePriceDecimals =
            stablePriceFeed != address(0) ? AggregatorV3Interface(stablePriceFeed).decimals() : 8;
        uint8 stableDecimals = IERC20Metadata(gridInfo.stableCoin).decimals();

        for (uint256 i = 0; i < purchasedPTs.length; i++) {
            address pt = purchasedPTs[i];
            address market = ptToMarket[pt];
            uint256 ptBalance = IERC20(pt).balanceOf(address(this));

            if (ptBalance > 0 && market != address(0)) {
                // ptToAssetRate 是 1e18 精度，表示 1 PT = X underlying asset
                uint256 ptToAssetRate = pendleOracle.getPtToAssetRate(market, TWAP_DURATION);
                // assetAmount 单位是 stableDecimals
                uint256 assetAmount = (ptBalance * ptToAssetRate) / 1e18;
                // 转换为 18 decimals 的 USD 价值
                totalValue +=
                    (assetAmount * uint256(stablePrice) * 1e18) / (10 ** stableDecimals) / (10 ** stablePriceDecimals);
            }
        }
    }

    /// @notice 计算合约中稳定币余额的 USD 价值（18 decimals）
    function _calculateStableValue() internal view returns (uint256) {
        uint256 stableBalance = IERC20(gridInfo.stableCoin).balanceOf(address(this));
        if (stableBalance == 0) return 0;

        address stablePriceFeed = GridStrategyFactory(gridStrategyFactory).stableCoinPriceFeed(gridInfo.stableCoin);
        int256 stablePrice = stablePriceFeed != address(0) ? _getLatestPrice(stablePriceFeed) : int256(1e8);
        uint8 stablePriceDecimals =
            stablePriceFeed != address(0) ? AggregatorV3Interface(stablePriceFeed).decimals() : 8;
        uint8 stableDecimals = IERC20Metadata(gridInfo.stableCoin).decimals();

        return (stableBalance * uint256(stablePrice) * 1e18) / (10 ** stableDecimals) / (10 ** stablePriceDecimals);
    }

    /// @notice 将 USD 价值（18 decimals）转换为稳定币数量
    function _usdValueToStableAmount(uint256 usdValue) internal view returns (uint256) {
        address stablePriceFeed = GridStrategyFactory(gridStrategyFactory).stableCoinPriceFeed(gridInfo.stableCoin);
        int256 stablePrice = stablePriceFeed != address(0) ? _getLatestPrice(stablePriceFeed) : int256(1e8);
        uint8 stablePriceDecimals =
            stablePriceFeed != address(0) ? AggregatorV3Interface(stablePriceFeed).decimals() : 8;
        uint8 stableDecimals = IERC20Metadata(gridInfo.stableCoin).decimals();

        // usdValue (18 dec) -> stableAmount (stableDecimals)
        return (usdValue * (10 ** stableDecimals) * (10 ** stablePriceDecimals)) / (uint256(stablePrice) * 1e18);
    }

    /// @notice 使用稳定币余额直接购买 PT
    function _buyPTWithStable(uint256 stableAmount, RebalanceParams calldata params) internal {
        if (targetMarket == address(0)) revert TargetMarketNotSet();

        IERC20(gridInfo.stableCoin).forceApprove(PENDLE_ROUTER_V4, stableAmount);

        TokenInput memory input = TokenInput({
            tokenIn: gridInfo.stableCoin,
            netTokenIn: stableAmount,
            tokenMintSy: gridInfo.stableCoin,
            pendleSwap: params.swapStableToBluechip.swapAggregator,
            swapData: _createSwapData(params.swapStableToBluechip)
        });

        (uint256 netPtOut,,) = pendleRouter.swapExactTokenForPt(
            address(this), targetMarket, 0, createDefaultApproxParams(), input, createEmptyLimitOrderData()
        );

        tokenBalance.currentPTBalance += netPtOut;
    }

    function _swapStableToBluechipToken(uint256 stableAmount, SwapParams calldata swap) internal {
        IERC20(gridInfo.stableCoin).forceApprove(PENDLE_ROUTER_V4, stableAmount);

        SwapDataExtra[] memory swaps = new SwapDataExtra[](1);
        swaps[0] = SwapDataExtra({
            tokenIn: gridInfo.stableCoin,
            tokenOut: gridInfo.targetToken,
            minOut: 0,
            swapData: _createSwapData(swap)
        });

        uint256[] memory netSwaps = new uint256[](1);
        netSwaps[0] = stableAmount;

        uint256[] memory netOut =
            pendleRouter.swapTokensToTokens(IPSwapAggregator(swap.swapAggregator), swaps, netSwaps);
        tokenBalance.currentBluechipBalance += netOut[0];
    }

    /// @notice 卖出蓝筹币购买 PT
    /// @param valueToSell 要卖出的 USD 价值（18 decimals）
    function _sellBluechipForPT(uint256 valueToSell, RebalanceParams calldata params) internal {
        address priceFeed =
            GridStrategyFactory(gridStrategyFactory).blueChipPriceFeed(gridInfo.targetTokenSymbol, gridInfo.stableCoin);
        int256 bluechipPrice = _getLatestPrice(priceFeed);
        uint8 priceDecimals = AggregatorV3Interface(priceFeed).decimals();
        uint8 tokenDecimals = IERC20Metadata(gridInfo.targetToken).decimals();

        // 从 USD 价值（18 decimals）转换为 token 数量（tokenDecimals）
        // amountToSell = valueToSell * 10^tokenDecimals * 10^priceDecimals / (price * 1e18)
        uint256 amountToSell =
            (valueToSell * (10 ** tokenDecimals) * (10 ** priceDecimals)) / (uint256(bluechipPrice) * 1e18);
        if (amountToSell > tokenBalance.currentBluechipBalance) {
            amountToSell = tokenBalance.currentBluechipBalance;
        }

        // 蓝筹 -> 稳定币
        IERC20(gridInfo.targetToken).forceApprove(PENDLE_ROUTER_V4, amountToSell);

        SwapDataExtra[] memory swaps = new SwapDataExtra[](1);
        swaps[0] = SwapDataExtra({
            tokenIn: gridInfo.targetToken,
            tokenOut: gridInfo.stableCoin,
            minOut: params.minOutStable,
            swapData: _createSwapData(params.swapBluechipToStable)
        });

        uint256[] memory netSwaps = new uint256[](1);
        netSwaps[0] = amountToSell;

        uint256[] memory netOut = pendleRouter.swapTokensToTokens(
            IPSwapAggregator(params.swapBluechipToStable.swapAggregator), swaps, netSwaps
        );

        tokenBalance.currentBluechipBalance -= amountToSell;
        uint256 stableReceived = netOut[0];

        // 稳定币 -> PT
        IERC20(gridInfo.stableCoin).forceApprove(PENDLE_ROUTER_V4, stableReceived);
        TokenInput memory input = TokenInput({
            tokenIn: gridInfo.stableCoin,
            netTokenIn: stableReceived,
            tokenMintSy: gridInfo.stableCoin,
            pendleSwap: params.swapStableToBluechip.swapAggregator,
            swapData: _createSwapData(params.swapStableToBluechip)
        });

        (uint256 netPtOut,,) = pendleRouter.swapExactTokenForPt(
            address(this), targetMarket, 0, createDefaultApproxParams(), input, createEmptyLimitOrderData()
        );

        tokenBalance.currentPTBalance += netPtOut;
    }

    /// @notice 卖出 PT 购买蓝筹币
    /// @param valueToGet 要获取的 USD 价值（18 decimals）
    function _sellPTForBluechip(uint256 valueToGet, RebalanceParams calldata params) internal {
        // 从 USD 价值转换为 PT 数量
        // PT 的 underlying asset 是稳定币
        address stablePriceFeed = GridStrategyFactory(gridStrategyFactory).stableCoinPriceFeed(gridInfo.stableCoin);
        int256 stablePrice = stablePriceFeed != address(0) ? _getLatestPrice(stablePriceFeed) : int256(1e8);
        uint8 stablePriceDecimals =
            stablePriceFeed != address(0) ? AggregatorV3Interface(stablePriceFeed).decimals() : 8;

        // 先将 USD 价值转换为稳定币价值（考虑稳定币可能不是 $1）
        uint256 assetValue = (valueToGet * (10 ** stablePriceDecimals)) / uint256(stablePrice);

        // 再将稳定币价值转换为 PT 数量
        uint256 ptToAssetRate = pendleOracle.getPtToAssetRate(targetMarket, TWAP_DURATION);
        // PT 数量 = assetValue * 1e18 / ptToAssetRate（因为 ptToAssetRate 是 1e18 精度）
        uint256 ptToRedeem = (assetValue * 1e18) / ptToAssetRate;

        if (ptToRedeem > tokenBalance.currentPTBalance) {
            ptToRedeem = tokenBalance.currentPTBalance;
        }

        uint256 totalRedeemed = 0;
        for (uint256 i = 0; i < purchasedPTs.length && totalRedeemed < ptToRedeem; i++) {
            address pt = purchasedPTs[i];
            address market = ptToMarket[pt];
            uint256 ptBalance = IERC20(pt).balanceOf(address(this));

            if (ptBalance > 0 && market != address(0)) {
                uint256 amountToRedeem =
                    ptBalance > (ptToRedeem - totalRedeemed) ? (ptToRedeem - totalRedeemed) : ptBalance;

                IERC20(pt).forceApprove(PENDLE_ROUTER_V4, amountToRedeem);

                TokenOutput memory output = TokenOutput({
                    tokenOut: gridInfo.stableCoin,
                    minTokenOut: 0,
                    tokenRedeemSy: gridInfo.stableCoin,
                    pendleSwap: params.swapBluechipToStable.swapAggregator,
                    swapData: _createSwapData(params.swapBluechipToStable)
                });

                (uint256 netTokenOut,,) = pendleRouter.swapExactPtForToken(
                    address(this), market, amountToRedeem, output, createEmptyLimitOrderData()
                );

                totalRedeemed += amountToRedeem;
                tokenBalance.currentPTBalance -= amountToRedeem;

                if (netTokenOut > 0) {
                    _swapStableToBluechipDirect(netTokenOut, params);
                }
            }
        }
    }

    function _swapStableToBluechipDirect(uint256 stableAmount, RebalanceParams calldata params) internal {
        IERC20(gridInfo.stableCoin).forceApprove(PENDLE_ROUTER_V4, stableAmount);

        SwapDataExtra[] memory swaps = new SwapDataExtra[](1);
        swaps[0] = SwapDataExtra({
            tokenIn: gridInfo.stableCoin,
            tokenOut: gridInfo.targetToken,
            minOut: params.minOutBluechip,
            swapData: _createSwapData(params.swapStableToBluechip)
        });

        uint256[] memory netSwaps = new uint256[](1);
        netSwaps[0] = stableAmount;

        uint256[] memory netOut = pendleRouter.swapTokensToTokens(
            IPSwapAggregator(params.swapStableToBluechip.swapAggregator), swaps, netSwaps
        );

        tokenBalance.currentBluechipBalance += netOut[0];
    }

    function _redeemAllExpiredPT(RolloverParams calldata params) internal returns (uint256 totalRedeemed) {
        for (uint256 i = 0; i < purchasedPTs.length; i++) {
            address pt = purchasedPTs[i];
            address market = ptToMarket[pt];

            if (market != address(0) && IPMarket(market).isExpired()) {
                uint256 ptBalance = IERC20(pt).balanceOf(address(this));
                if (ptBalance > 0) {
                    totalRedeemed += _redeemSinglePT(pt, market, ptBalance, params);
                    isPtMatured[pt] = true;
                }
            }
        }
    }

    function _redeemSinglePT(address pt, address market, uint256 ptBalance, RolloverParams calldata params)
        internal
        returns (uint256 netTokenOut)
    {
        IERC20(pt).forceApprove(PENDLE_ROUTER_V4, ptBalance);

        TokenOutput memory output = TokenOutput({
            tokenOut: gridInfo.stableCoin,
            minTokenOut: 0,
            tokenRedeemSy: gridInfo.stableCoin,
            pendleSwap: params.swap.swapAggregator,
            swapData: _createSwapData(params.swap)
        });

        (netTokenOut,,) =
            pendleRouter.swapExactPtForToken(address(this), market, ptBalance, output, createEmptyLimitOrderData());
    }

    function _buyNewPT(RolloverParams calldata params, uint256 amount) internal returns (uint256 netPtOut) {
        IERC20(gridInfo.stableCoin).forceApprove(PENDLE_ROUTER_V4, amount);
        TokenInput memory input = _createTokenInput(gridInfo.stableCoin, amount, params.swap);

        (netPtOut,,) = pendleRouter.swapExactTokenForPt(
            address(this),
            params.newMarket,
            params.minPtOut,
            createDefaultApproxParams(),
            input,
            createEmptyLimitOrderData()
        );
    }

    function _createTokenInput(address tokenIn, uint256 netTokenIn, SwapParams calldata swap)
        internal
        pure
        returns (TokenInput memory)
    {
        return TokenInput({
            tokenIn: tokenIn,
            netTokenIn: netTokenIn,
            tokenMintSy: swap.tokenMintSy,
            pendleSwap: swap.swapAggregator,
            swapData: _createSwapData(swap)
        });
    }

    function _createSwapData(SwapParams calldata swap) internal pure returns (SwapData memory) {
        return SwapData({
            swapType: SwapType(swap.swapType),
            extRouter: swap.extRouter,
            extCalldata: swap.extCalldata,
            needScale: swap.needScale
        });
    }
}
