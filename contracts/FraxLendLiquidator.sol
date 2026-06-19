// SPDX-License-Identifier: MIT
pragma solidity ^0.8.19;

import "@openzeppelin/contracts/access/Ownable.sol";
import "@openzeppelin/contracts/security/ReentrancyGuard.sol";
import "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";

interface IFraxLendPair {
    function userCollateralBalance(address _user) external view returns (uint256);
    function userBorrowBalance(address _user) external view returns (uint256);
    function collateralContract() external view returns (address);
    function asset() external view returns (address);
    function liquidationFee() external view returns (uint256);
    function cleanLiquidationFee() external view returns (uint256);
    function maxLTV() external view returns (uint256);
    function liquidate(
        address[] calldata _borrowers,
        uint256[] calldata _shares,
        address _swapper,
        bytes calldata _swapperData
    ) external;
    function repayAsset(uint256 _shares, address _repayTo) external returns (uint256);
    function borrowAsset(uint256 _borrowAmount, uint256 _initialCollateralAmount, address _receiver) external;
    function addCollateral(uint256 _collateralAmount, address _borrower) external;
    function removeCollateral(uint256 _collateralAmount, address _recipient) external;
}

interface IFlashLoanReceiver {
    function executeOperation(
        address asset,
        uint256 amount,
        uint256 premium,
        address initiator,
        bytes calldata params
    ) external returns (bytes32);
}

interface IAaveFlashLoanProvider {
    function flashLoan(
        address receiver,
        address token,
        uint256 amount,
        bytes calldata params
    ) external;
}

interface IUniswapV3Router {
    struct ExactInputSingleParams {
        bytes32 poolKey;
        address tokenIn;
        address tokenOut;
        uint24 fee;
        address recipient;
        uint256 deadline;
        uint256 amountIn;
        uint256 amountOutMinimum;
        uint160 sqrtPriceLimitX96;
    }

    function exactInputSingle(ExactInputSingleParams calldata params) external returns (uint256 amountOut);
}

/**
 * @title FraxLendLiquidator
 * @notice Smart contract to identify and liquidate FraxLend positions that are close to liquidation
 * @dev Uses flash loans to execute liquidations and capture collateral + liquidation rewards
 */
contract FraxLendLiquidator is Ownable, ReentrancyGuard, IFlashLoanReceiver {
    using SafeERC20 for IERC20;

    // ==================== State Variables ====================
    IAaveFlashLoanProvider public flashLoanProvider;
    IUniswapV3Router public uniswapRouter;
    
    // Configuration
    uint256 public minHealthFactorThreshold = 1.1e18; // 110% - liquidation target threshold
    uint256 public profitabilityThreshold = 100; // 1% minimum profit (in basis points / 10000)
    
    // Tracking
    mapping(address => bool) public registeredPairs;
    address[] public monitoredPairs;
    
    // Flash loan state
    struct FlashLoanContext {
        address pair;
        address borrower;
        uint256 debtAmount;
        bytes liquidationData;
    }
    
    FlashLoanContext private currentFlashContext;

    // ==================== Events ====================
    event PairRegistered(address indexed pair);
    event PairUnregistered(address indexed pair);
    event LiquidationExecuted(
        address indexed pair,
        address indexed borrower,
        uint256 debtRepaid,
        uint256 collateralRecovered,
        uint256 profit
    );
    event FlashLoanInitiated(address indexed pair, address indexed borrower, uint256 amount);
    event ProfitTransferred(address indexed recipient, uint256 amount);

    // ==================== Constructor ====================
    constructor(address _flashLoanProvider, address _uniswapRouter) {
        require(_flashLoanProvider != address(0), "Invalid flash loan provider");
        require(_uniswapRouter != address(0), "Invalid uniswap router");
        flashLoanProvider = IAaveFlashLoanProvider(_flashLoanProvider);
        uniswapRouter = IUniswapV3Router(_uniswapRouter);
    }

    // ==================== Public Functions ====================

    /**
     * @notice Register a FraxLend pair for monitoring and liquidation
     * @param _pair Address of the FraxLend pair
     */
    function registerPair(address _pair) external onlyOwner {
        require(_pair != address(0), "Invalid pair address");
        require(!registeredPairs[_pair], "Pair already registered");
        
        registeredPairs[_pair] = true;
        monitoredPairs.push(_pair);
        
        emit PairRegistered(_pair);
    }

    /**
     * @notice Unregister a FraxLend pair
     * @param _pair Address of the FraxLend pair
     */
    function unregisterPair(address _pair) external onlyOwner {
        require(registeredPairs[_pair], "Pair not registered");
        
        registeredPairs[_pair] = false;
        for (uint256 i = 0; i < monitoredPairs.length; i++) {
            if (monitoredPairs[i] == _pair) {
                monitoredPairs[i] = monitoredPairs[monitoredPairs.length - 1];
                monitoredPairs.pop();
                break;
            }
        }
        
        emit PairUnregistered(_pair);
    }

    /**
     * @notice Scan a specific FraxLend pair for liquidation opportunities
     * @param _pair Address of the FraxLend pair
     * @param _borrowers Array of borrower addresses to check
     * @return liquidationTargets Array of borrowers ready for liquidation
     */
    function scanForLiquidationTargets(
        address _pair,
        address[] calldata _borrowers
    ) external view returns (address[] memory liquidationTargets) {
        require(registeredPairs[_pair], "Pair not registered");
        
        IFraxLendPair pair = IFraxLendPair(_pair);
        address[] memory tempTargets = new address[](_borrowers.length);
        uint256 targetCount = 0;

        for (uint256 i = 0; i < _borrowers.length; i++) {
            address borrower = _borrowers[i];
            uint256 collateral = pair.userCollateralBalance(borrower);
            uint256 borrow = pair.userBorrowBalance(borrower);

            if (collateral > 0 && borrow > 0) {
                // Calculate health factor: (collateral * maxLTV) / borrow
                uint256 maxLTV = pair.maxLTV();
                uint256 healthFactor = (collateral * maxLTV) / borrow;

                // Check if close to liquidation threshold
                if (healthFactor < minHealthFactorThreshold) {
                    tempTargets[targetCount] = borrower;
                    targetCount++;
                }
            }
        }

        // Return only non-zero targets
        liquidationTargets = new address[](targetCount);
        for (uint256 i = 0; i < targetCount; i++) {
            liquidationTargets[i] = tempTargets[i];
        }
    }

    /**
     * @notice Execute liquidation via flash loan
     * @param _pair FraxLend pair address
     * @param _borrower Borrower address to liquidate
     * @param _debtAmount Amount of debt to repay (in asset tokens)
     */
    function executeLiquidation(
        address _pair,
        address _borrower,
        uint256 _debtAmount
    ) external onlyOwner nonReentrant {
        require(registeredPairs[_pair], "Pair not registered");
        require(_debtAmount > 0, "Invalid debt amount");

        IFraxLendPair pair = IFraxLendPair(_pair);
        address asset = pair.asset();

        // Set flash loan context
        currentFlashContext = FlashLoanContext({
            pair: _pair,
            borrower: _borrower,
            debtAmount: _debtAmount,
            liquidationData: ""
        });

        // Initiate flash loan
        bytes memory params = abi.encode(_pair, _borrower, _debtAmount);
        flashLoanProvider.flashLoan(address(this), asset, _debtAmount, params);

        emit FlashLoanInitiated(_pair, _borrower, _debtAmount);
    }

    /**
     * @notice Aave flash loan callback
     * @param asset Token borrowed via flash loan
     * @param amount Amount borrowed
     * @param premium Fee amount to be repaid
     * @param initiator Original flash loan caller (this contract)
     * @param params Encoded parameters (pair, borrower, debtAmount)
     */
    function executeOperation(
        address asset,
        uint256 amount,
        uint256 premium,
        address initiator,
        bytes calldata params
    ) external override nonReentrant returns (bytes32) {
        require(msg.sender == address(flashLoanProvider), "Unauthorized flash loan callback");
        require(initiator == address(this), "Unauthorized initiator");

        (address pair, address borrower, uint256 debtAmount) = abi.decode(params, (address, address, uint256));

        IFraxLendPair fraxPair = IFraxLendPair(pair);
        uint256 totalRepayment = amount + premium;

        // Step 1: Repay the borrower's debt to the FraxLend pair
        IERC20(asset).safeApprove(pair, debtAmount);
        uint256 sharesRepaid = fraxPair.repayAsset(debtAmount, address(this));

        // Step 2: Execute liquidation to receive collateral
        address[] memory borrowers = new address[](1);
        borrowers[0] = borrower;
        
        uint256[] memory shares = new uint256[](1);
        shares[0] = sharesRepaid;

        // Liquidate (no swapper needed - we receive collateral directly)
        fraxPair.liquidate(borrowers, shares, address(0), "");

        // Step 3: Get collateral and convert to asset if needed
        address collateral = fraxPair.collateralContract();
        uint256 collateralBalance = IERC20(collateral).balanceOf(address(this));

        // If collateral != asset, swap it
        if (collateral != asset && collateralBalance > 0) {
            _swapCollateralToAsset(collateral, asset, collateralBalance, totalRepayment);
        }

        // Step 4: Repay flash loan + premium
        uint256 assetBalance = IERC20(asset).balanceOf(address(this));
        require(assetBalance >= totalRepayment, "Insufficient balance to repay flash loan");

        IERC20(asset).safeApprove(address(flashLoanProvider), totalRepayment);

        // Step 5: Transfer profit to owner
        uint256 profit = assetBalance - totalRepayment;
        if (profit > 0) {
            IERC20(asset).safeTransfer(owner(), profit);
            emit LiquidationExecuted(pair, borrower, debtAmount, collateralBalance, profit);
            emit ProfitTransferred(owner(), profit);
        }

        return keccak256("ERC3156FlashBorrower.onFlashLoan");
    }

    // ==================== Internal Functions ====================

    /**
     * @notice Swap collateral to asset token using Uniswap V3
     * @param _collateral Collateral token address
     * @param _asset Asset token address
     * @param _amount Amount to swap
     * @param _minAmountOut Minimum amount to receive (for flash loan repayment)
     */
    function _swapCollateralToAsset(
        address _collateral,
        address _asset,
        uint256 _amount,
        uint256 _minAmountOut
    ) internal {
        IERC20(_collateral).safeApprove(address(uniswapRouter), _amount);

        // This is a simplified swap - in production, you'd construct proper pool keys and fees
        // For now, we assume a direct pool exists
        try
            uniswapRouter.exactInputSingle(
                IUniswapV3Router.ExactInputSingleParams({
                    poolKey: bytes32(0), // This should be constructed from pool info
                    tokenIn: _collateral,
                    tokenOut: _asset,
                    fee: 3000, // 0.3% fee tier (adjust as needed)
                    recipient: address(this),
                    deadline: block.timestamp + 300,
                    amountIn: _amount,
                    amountOutMinimum: _minAmountOut,
                    sqrtPriceLimitX96: 0
                })
            )
        returns (uint256 amountOut) {
            require(amountOut >= _minAmountOut, "Swap slippage exceeded");
        } catch {
            revert("Swap failed - check pool liquidity and fee tier");
        }
    }

    // ==================== Admin Functions ====================

    /**
     * @notice Update the health factor threshold for liquidation targets
     * @param _newThreshold New threshold (in 1e18 format, e.g., 1.1e18 for 110%)
     */
    function setHealthFactorThreshold(uint256 _newThreshold) external onlyOwner {
        require(_newThreshold > 1e18, "Threshold must be > 100%");
        minHealthFactorThreshold = _newThreshold;
    }

    /**
     * @notice Update the minimum profitability threshold
     * @param _newThreshold New threshold in basis points (100 = 1%)
     */
    function setProfitabilityThreshold(uint256 _newThreshold) external onlyOwner {
        require(_newThreshold <= 10000, "Invalid basis points");
        profitabilityThreshold = _newThreshold;
    }

    /**
     * @notice Get list of monitored pairs
     */
    function getMonitoredPairs() external view returns (address[] memory) {
        return monitoredPairs;
    }

    /**
     * @notice Recover stuck tokens (emergency function)
     * @param _token Token address
     * @param _amount Amount to recover
     */
    function recoverToken(address _token, uint256 _amount) external onlyOwner {
        IERC20(_token).safeTransfer(owner(), _amount);
    }

    /**
     * @notice Receive ETH
     */
    receive() external payable {}
}
