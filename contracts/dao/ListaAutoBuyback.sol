// SPDX-License-Identifier: MIT
pragma solidity ^0.8.10;

import "@openzeppelin/contracts-upgradeable/proxy/utils/Initializable.sol";
import "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";
import "@openzeppelin/contracts-upgradeable/access/AccessControlUpgradeable.sol";
import "../buyback/library/RevertReasonParser.sol";
import "../buyback/library/BuybackPriceGuard.sol";

/**
  * @title ListaAutoBuyBack
  * @dev lista revenue auto buy back
  * @dev all tokens balance of ListaAutoBuyBack will be swapped to Lista Token using 1inch router
  * @dev result of swap will be sent to receiver address to distribute to users
  */
contract ListaAutoBuyback is Initializable, AccessControlUpgradeable {
    using SafeERC20 for IERC20;

    struct SwapDescription {
        address srcToken;
        address dstToken;
        address payable srcReceiver;
        address payable dstReceiver;
        uint256 amount;
        uint256 minReturnAmount;
        uint256 flags;
    }

    event BoughtBack(address indexed tokenIn, uint256 amountIn, uint256 amountOut);
    event BoughtBack(
        address indexed pair,
        address indexed tokenIn,
        address indexed tokenOut,
        uint256 amountIn,
        uint256 amountOut
    );

    event ReceiverChanged(address indexed receiver);
    event RouterChanged(address indexed router, bool added);
    event TokenWhitelistChanged(address indexed token, bool added);
    event AdminTransfer(address token, uint256 amount);
    event Paused(address account);
    event Unpaused(address account);
    event PriceGuardChanged(address indexed oracle, uint256 maxSlippageBps);
    event MaxDailyLossUsdChanged(uint256 usd8);
    event DailyLossAccrued(uint256 indexed day, uint256 loss, uint256 accum);
    event DailyLossReset(uint256 indexed day);

    bytes32 public constant BOT = keccak256("BOT");
    bytes32 public constant PAUSER = keccak256("PAUSER");

    // upper bound of maxSlippageBps (20%)
    uint256 public constant MAX_SLIPPAGE_BPS_CEILING = 2_000;
    // upper bound of maxDailyLossUsd, 8-decimal USD
    uint256 public constant MAX_DAILY_LOSS_USD = 10_000e8; // $10k

    bytes4 public constant SWAP_FUNCTION_SELECTOR = bytes4(keccak256("swap(address,(address,address,address,address,uint256,uint256,uint256),bytes)"));
    address public constant SWAP_NATIVE_TOKEN_ADDRESS = 0xEeeeeEeeeEeEeeEeEeEeeEEEeeeeEeeeeeeeEEeE;

    // the only swap output token; fixed in the implementation bytecode
    /// @custom:oz-upgrades-unsafe-allow state-variable-immutable
    address public immutable listaToken;

    // The offset of the dstReceiver in the call data
    // 4 bytes for the function selector + 32 bytes for executor + 32 bytes for srcToken +
    // 32 bytes for dstToken + 32 bytes for srcReceiver = 132 bytes offset
    // @dev see SWAP_FUNCTION_SELECTOR
    uint256 public constant SWAP_DST_RECEIVER_OFFSET = 132;
    // partial fill bit of the 1inch SwapDescription flags
    uint256 internal constant ONE_INCH_PARTIAL_FILL = 1;

    uint256 internal constant DAY = 1 days;

    address public defaultReceiver;

    mapping(address => bool) public routerWhitelist;

    mapping(uint256 => uint256) public dailyBought;

    mapping(address => bool) public tokenWhitelist;

    // Append the pause flag and reentrancy lock after the existing proxy storage fields.
    bool public paused;
    // 0 / 1 = not entered, 2 = entered
    uint256 private _reentrancyStatus;

    // price oracle used to derive the minimum swap output
    address public oracle;
    // tolerated shortfall of a swap's output against the oracle fair value, in bps
    uint256 public maxSlippageBps;
    // per-UTC-day cumulative loss cap against oracle value, 8-decimal USD
    uint256 public maxDailyLossUsd;
    // UTC day (block.timestamp / 1 days) the accumulator currently tracks
    uint256 public dailyLossDay;
    // cumulative loss (8-decimal USD) recorded so far for dailyLossDay
    uint256 public dailyLossAccum;

    modifier whenNotPaused() {
        require(!paused, "Pausable: paused");
        _;
    }

    modifier nonReentrant() {
        require(_reentrancyStatus != 2, "ReentrancyGuard: reentrant call");
        _reentrancyStatus = 2;
        _;
        _reentrancyStatus = 1;
    }

    /// @custom:oz-upgrades-unsafe-allow constructor
    /// @param _listaToken the only token buybacks may produce
    constructor(address _listaToken) {
        require(_listaToken.code.length > 0, "invalid LISTA");
        listaToken = _listaToken;
        _disableInitializers();
    }

    receive() external payable {}

    function initialize(
        address _admin,
        address _bot,
        address _initReceiver,
        address _initRouter
    ) public initializer {
        require(_admin != address(0), "admin is the zero address");
        require(_initReceiver != address(0), "receiver is the zero address");
        require(_initRouter != address(0), "router is the zero address");

        __AccessControl_init();
        _setupRole(DEFAULT_ADMIN_ROLE, _admin);
        _setupRole(BOT, _bot);

        defaultReceiver = _initReceiver;
        routerWhitelist[_initRouter] = true;
    }

    /**
     * @dev swap tokenIn for Lista using 1inch router, swap data are encoded by off-chain bot task using 1inch api
     * @param _tokenIn, token to swap
     * @param _amountIn, amount of tokenIn to swap
     * @param _1inchRouter, 1inch router contract address
     * @param _data, actual call data to _1inchRouterV5 from 1inch api
     */
    function buyback(address _tokenIn, uint256 _amountIn, address _1inchRouter, bytes calldata _data)
        external
        onlyRole(BOT)
        nonReentrant
        whenNotPaused
    {
        require(_amountIn > 0, "amountIn is zero");
        require(routerWhitelist[_1inchRouter], "router not whitelisted");
        require(_getFunctionSelector(_data) == SWAP_FUNCTION_SELECTOR, "invalid function selector of _data");
        require(tokenWhitelist[_tokenIn], "token in not whitelisted");
        (, SwapDescription memory swapDesc, ) = abi.decode(_data[4:], (address, SwapDescription, bytes));

        require(_tokenIn == swapDesc.srcToken, "Invalid swap input token");
        require(tokenWhitelist[swapDesc.dstToken], "token out not whitelisted");
        require(swapDesc.dstToken == listaToken, "Invalid swap output token");
        require(address(swapDesc.dstReceiver) == defaultReceiver, "Invalid receiver");
        require(swapDesc.amount == _amountIn, "Invalid swap input amount");
        require(_tokenIn != swapDesc.dstToken, "same token");
        require(swapDesc.minReturnAmount > 0, "zero min out");
        require(swapDesc.flags & ONE_INCH_PARTIAL_FILL == 0, "partial fill disabled");

        require(_extractDstReceiver(_data) == defaultReceiver, "invalid dst receiver of _data");
        uint256 beforeTokenIn = IERC20(_tokenIn).balanceOf(address(this));
        require(beforeTokenIn >= _amountIn, "insufficient balance");
        // Approves the 1inch router contract to spend the specified amount of _tokenIn
        IERC20(_tokenIn).forceApprove(_1inchRouter, _amountIn);

        // Calls the 1inch router contract to execute the trade, using the swap function call data provided in '_data'
        // receiver address should already be defined in data
        uint256 beforeReceiverOut = IERC20(swapDesc.dstToken).balanceOf(defaultReceiver);
        (bool success, bytes memory result) = _1inchRouter.call(_data);
        if (!success) {
            revert(RevertReasonParser.parse(result, "1inch call failed: "));
        }
        IERC20(_tokenIn).forceApprove(_1inchRouter, 0);

        // Measure output from the change in the receiver's balance.
        uint256 amountOut = IERC20(swapDesc.dstToken).balanceOf(defaultReceiver) - beforeReceiverOut;
        require(amountOut >= swapDesc.minReturnAmount, "insufficient output amount");
        uint256 spent = beforeTokenIn - IERC20(_tokenIn).balanceOf(address(this));
        require(spent <= _amountIn, "exceed amount in");
        _checkOracleMinOut(_tokenIn, swapDesc.dstToken, spent, amountOut);
        uint256 today = block.timestamp / DAY * DAY;
        dailyBought[today] = dailyBought[today] + amountOut;

        emit BoughtBack(_tokenIn, spent, amountOut);
    }

    /// @dev buy back tokens using router
    /// @param _router The address of the router.
    /// @param _tokenIn The address of the input token.
    /// @param _tokenOut The address of the output token.
    /// @param _amountIn The amount to sell.
    /// @param _amountOutMin The minimum amount to receive.
    /// @param _swapData The swap data.
    function buyback(
        address _router,
        address _tokenIn,
        address _tokenOut,
        uint256 _amountIn,
        uint256 _amountOutMin,
        bytes calldata _swapData
    ) external onlyRole(BOT) nonReentrant whenNotPaused {
        _buyback(_router, _router, _tokenIn, _tokenOut, _amountIn, _amountOutMin, _swapData);
    }

    /// @dev buy back tokens using router
    /// @param _router The address of the router.
    /// @param _spender The address of the spender (usually the router).
    /// @param _tokenIn The address of the input token.
    /// @param _tokenOut The address of the output token.
    /// @param _amountIn The amount to sell.
    /// @param _amountOutMin The minimum amount to receive.
    /// @param _swapData The swap data.
    function buyback(
        address _router,
        address _spender,
        address _tokenIn,
        address _tokenOut,
        uint256 _amountIn,
        uint256 _amountOutMin,
        bytes calldata _swapData
    ) external onlyRole(BOT) nonReentrant whenNotPaused {
        _buyback(_router, _spender, _tokenIn, _tokenOut, _amountIn, _amountOutMin, _swapData);
    }

    function _buyback(
        address _router,
        address _spender,
        address _tokenIn,
        address _tokenOut,
        uint256 _amountIn,
        uint256 _amountOutMin,
        bytes calldata _swapData
    ) private {
        require(tokenWhitelist[_tokenIn], "token not whitelisted");
        require(tokenWhitelist[_tokenOut], "token not whitelisted");
        require(routerWhitelist[_router], "router not whitelisted");
        require(routerWhitelist[_spender], "spender not whitelisted");
        require(_tokenOut == listaToken, "Invalid swap output token");
        require(_amountIn > 0, "zero amount in");
        require(_amountOutMin > 0, "zero min out");
        require(_tokenIn != _tokenOut, "same token");

        (uint256 actualAmountIn, uint256 actualAmountOut) =
            _swapAndMeasure(_router, _spender, _tokenIn, _tokenOut, _amountIn, _swapData);

        require(actualAmountIn <= _amountIn, "exceed amount in");
        require(actualAmountOut >= _amountOutMin, "not enough profit");
        _checkOracleMinOut(_tokenIn, _tokenOut, actualAmountIn, actualAmountOut);

        dailyBought[(block.timestamp / DAY) * DAY] += actualAmountOut;

        emit BoughtBack(_router, _tokenIn, _tokenOut, actualAmountIn, actualAmountOut);
    }

    /// @dev Forward only the new balance and count the receiver's net increase, including direct payments.
    function _swapAndMeasure(
        address _router,
        address _spender,
        address _tokenIn,
        address _tokenOut,
        uint256 _amountIn,
        bytes calldata _swapData
    ) private returns (uint256 actualAmountIn, uint256 actualAmountOut) {
        uint256 beforeTokenIn = _getTokenBalance(_tokenIn, address(this));
        uint256 beforeTokenOut = _getTokenBalance(_tokenOut, address(this));
        uint256 beforeReceiverOut = _getTokenBalance(_tokenOut, defaultReceiver);

        _callRouter(_router, _spender, _tokenIn, _amountIn, _swapData);

        actualAmountIn = beforeTokenIn - _getTokenBalance(_tokenIn, address(this));
        uint256 heldAmountOut = _getTokenBalance(_tokenOut, address(this)) - beforeTokenOut;
        if (heldAmountOut > 0) IERC20(_tokenOut).safeTransfer(defaultReceiver, heldAmountOut);
        actualAmountOut = _getTokenBalance(_tokenOut, defaultReceiver) - beforeReceiverOut;
    }

    function _callRouter(
        address _router,
        address _spender,
        address _tokenIn,
        uint256 _amountIn,
        bytes calldata _swapData
    ) private {
        bool isNativeTokenIn = (_tokenIn == SWAP_NATIVE_TOKEN_ADDRESS);
        if (!isNativeTokenIn) {
            IERC20(_tokenIn).forceApprove(_spender, _amountIn);
        }
        (bool success, ) = _router.call{value: isNativeTokenIn ? _amountIn : 0}(_swapData);
        require(success, "swap failed");
        if (!isNativeTokenIn) {
            IERC20(_tokenIn).forceApprove(_spender, 0);
        }
    }

    /// @dev Oracle loss guard on the amounts actually spent and received.
    ///      (1) per-swap cap: valueOut >= valueIn * (1 - maxSlippageBps);
    ///      (2) per-UTC-day cumulative loss cap (profit does not offset).
    ///      Both are skipped if either price lookup reverts.
    function _checkOracleMinOut(address _tokenIn, address _tokenOut, uint256 _amountIn, uint256 _amountOut) internal {
        require(_amountOut > 0, "zero amount out");
        require(_amountIn > 0, "zero amount in");
        (uint256 valueIn, uint256 valueOut) = BuybackPriceGuard.values(oracle, _tokenIn, _tokenOut, _amountIn, _amountOut);
        if (valueIn == 0) return;

        require(
            valueOut * BuybackPriceGuard.BPS >= valueIn * (BuybackPriceGuard.BPS - maxSlippageBps),
            "below oracle min out"
        );

        uint256 today = block.timestamp / 1 days;
        if (today != dailyLossDay) {
            dailyLossDay = today;
            dailyLossAccum = 0;
        }
        if (valueIn > valueOut) {
            uint256 loss = valueIn - valueOut;
            uint256 accum = dailyLossAccum + loss;
            require(accum <= maxDailyLossUsd, "daily loss exceeded");
            dailyLossAccum = accum;
            emit DailyLossAccrued(today, loss, accum);
        }
    }

    /// @dev set the per-UTC-day cumulative loss cap, 8-decimal USD; zero tolerates no loss
    function setMaxDailyLossUsd(uint256 _usd8) external onlyRole(DEFAULT_ADMIN_ROLE) {
        _setMaxDailyLossUsd(_usd8);
    }

    function _setMaxDailyLossUsd(uint256 _usd8) private {
        require(_usd8 <= MAX_DAILY_LOSS_USD, "Invalid daily loss cap");
        maxDailyLossUsd = _usd8;
        emit MaxDailyLossUsdChanged(_usd8);
    }

    /// @dev clear the daily loss accumulator so a false trip does not block buybacks until the next UTC day
    function resetDailyLoss() external onlyRole(DEFAULT_ADMIN_ROLE) {
        dailyLossDay = block.timestamp / 1 days;
        dailyLossAccum = 0;
        emit DailyLossReset(dailyLossDay);
    }

    /**
     * @dev set the oracle price guard parameters
     * @param _oracle price oracle address
     * @param _maxSlippageBps tolerated shortfall against the oracle fair value, in bps
     */
    function setPriceGuard(address _oracle, uint256 _maxSlippageBps)
        external
        onlyRole(DEFAULT_ADMIN_ROLE)
    {
        require(_oracle != address(0), "Invalid price oracle");
        require(_maxSlippageBps <= MAX_SLIPPAGE_BPS_CEILING, "Slippage too high");

        oracle = _oracle;
        maxSlippageBps = _maxSlippageBps;
        emit PriceGuardChanged(_oracle, _maxSlippageBps);
    }

    /// @dev pause buybacks
    function pause() external onlyRole(PAUSER) {
        require(!paused, "Pausable: paused");
        paused = true;
        emit Paused(msg.sender);
    }

    /// @dev resume buybacks
    function unpause() external onlyRole(DEFAULT_ADMIN_ROLE) {
        require(paused, "Pausable: not paused");
        paused = false;
        emit Unpaused(msg.sender);
    }

    function adminTransfer(address _token, uint256 _amount) external onlyRole(DEFAULT_ADMIN_ROLE) {
        if (_token == SWAP_NATIVE_TOKEN_ADDRESS) {
            (bool success, ) = payable(msg.sender).call{ value: _amount }("");
            require(success, "Withdraw failed");
        } else {
            IERC20(_token).safeTransfer(msg.sender, _amount);
        }
        emit AdminTransfer(_token, _amount);
    }

    /**
     * @dev allow bot to withdraw token to the defaultReceiver address
     * @param _token token address
     * @param _amount token amount
     */
    function withdraw(address _token, uint256 _amount) external onlyRole(BOT) nonReentrant whenNotPaused {
        require(tokenWhitelist[_token] || _token == SWAP_NATIVE_TOKEN_ADDRESS, "Token not whitelisted");
        require(_amount > 0, "Invalid amount");
        if (_token == SWAP_NATIVE_TOKEN_ADDRESS) {
            (bool success, ) = payable(defaultReceiver).call{ value: _amount }("");
            require(success, "Withdraw failed");
        } else {
            IERC20(_token).safeTransfer(defaultReceiver, _amount);
        }
    }

    function changeDefaultReceiver(address _receiver) external onlyRole(DEFAULT_ADMIN_ROLE) {
        require(_receiver != address(0), "_receiver is the zero address");
        require(_receiver != defaultReceiver, "_receiver is the same");

        defaultReceiver = _receiver;
        emit ReceiverChanged(defaultReceiver);
    }

    /// @dev sets the router whitelist.
    /// @param _router The address of the router.
    /// @param status The status of the router.
    function setRouterWhitelist(address _router, bool status) external onlyRole(DEFAULT_ADMIN_ROLE) {
        require(_router != address(0), "Invalid router address");
        require(routerWhitelist[_router] != status, "whitelist same status");
        routerWhitelist[_router] = status;
        emit RouterChanged(_router, status);
    }

    /// @dev sets the token whitelist.
    /// @param token The address of the token.
    /// @param status The status of the token.
    function setTokenWhitelist(address token, bool status) external onlyRole(DEFAULT_ADMIN_ROLE) {
        require(token != address(0), "Invalid token");
        require(tokenWhitelist[token] != status, "whitelist same status");
        tokenWhitelist[token] = status;
        emit TokenWhitelistChanged(token, status);
    }


    function _getFunctionSelector(bytes calldata _data) private pure returns (bytes4) {
        return bytes4(_data[0:4]);
    }

    // Function to extract dstReceiver from the raw call data
    function _extractDstReceiver(bytes calldata _data) private pure returns (address dstReceiver) {
        // Read the 32 bytes located at dstReceiverOffset and cast to address
        assembly {
            dstReceiver := calldataload(add(_data.offset, SWAP_DST_RECEIVER_OFFSET))
        }
    }

    function _getTokenBalance(address _token, address account) internal view returns (uint256) {
        if (_token == SWAP_NATIVE_TOKEN_ADDRESS) {
            return account.balance;
        } else {
            return IERC20(_token).balanceOf(account);
        }
    }
}
