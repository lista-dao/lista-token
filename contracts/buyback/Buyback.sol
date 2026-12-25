// SPDX-License-Identifier: MIT
pragma solidity ^0.8.20;

import "@openzeppelin/contracts-upgradeable/access/AccessControlUpgradeable.sol";
import "@openzeppelin/contracts-upgradeable/security/PausableUpgradeable.sol";
import "@openzeppelin/contracts-upgradeable/security/ReentrancyGuardUpgradeable.sol";
import "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";
import "@openzeppelin/contracts-upgradeable/proxy/utils/UUPSUpgradeable.sol";

import "./library/RevertReasonParser.sol";
import "./library/BuybackPriceGuard.sol";
import "./interfaces/IBuyback.sol";

contract Buyback is
  IBuyback,
  Initializable,
  AccessControlUpgradeable,
  PausableUpgradeable,
  ReentrancyGuardUpgradeable,
  UUPSUpgradeable
{
  using SafeERC20 for IERC20;
  // manager role
  bytes32 public constant MANAGER = keccak256("MANAGER");
  // pause role
  bytes32 public constant PAUSER = keccak256("PAUSER");
  // bot role
  bytes32 public constant BOT = keccak256("BOT");

  uint256 internal constant DAY = 1 days;
  // partial fill bit of the 1inch SwapDescription flags
  uint256 internal constant ONE_INCH_PARTIAL_FILL = 1;

  bytes4 public constant SWAP_FUNCTION_SELECTOR =
    bytes4(keccak256("swap(address,(address,address,address,address,uint256,uint256,uint256),bytes)"));

  address public constant SWAP_NATIVE_TOKEN_ADDRESS = 0xEeeeeEeeeEeEeeEeEeEeeEEEeeeeEeeeeeeeEEeE;

  // upper bound of maxSlippageBps (20%)
  uint256 public constant MAX_SLIPPAGE_BPS_CEILING = 2_000;
  // upper bound of maxDailyLossUsd, 8-decimal USD
  uint256 public constant MAX_DAILY_LOSS_USD = 10_000e8; // $10k

  /* ============ State Variables ============ */
  // swap router whitelist
  mapping(address => bool) public routerWhitelist;
  // swap input token whitelist
  mapping(address => bool) public tokenInWhitelist;
  // swap output token
  address public tokenOut;
  // buyback receiver address
  address public receiver;
  // daily Bought
  mapping(uint256 => uint256) public dailyBought;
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

  /* ============ Events ============ */
  event BoughtBack(address indexed tokenIn, address indexed tokenOut, uint256 amountIn, uint256 amountOut);
  event BoughtBack(
    address indexed pair,
    address indexed tokenIn,
    address indexed tokenOut,
    uint256 amountIn,
    uint256 amountOut
  );
  event BoughtBack(
    address indexed pair,
    address spender,
    address indexed tokenIn,
    address indexed tokenOut,
    uint256 amountIn,
    uint256 amountOut
  );
  event ReceiverChanged(address indexed receiver);
  event RouterChanged(address indexed router, bool added);
  event TokenInChanged(address indexed token, bool added);
  event EmergencyWithdraw(address token, uint256 amount);
  event PriceGuardChanged(address indexed oracle, uint256 maxSlippageBps);
  event MaxDailyLossUsdChanged(uint256 usd8);
  event DailyLossAccrued(uint256 indexed day, uint256 loss, uint256 accum);
  event DailyLossReset(uint256 indexed day);

  /// @custom:oz-upgrades-unsafe-allow constructor
  constructor() {
    _disableInitializers();
  }

  /**
   * @dev initialize the contract
   * @param _admin - Address of the admin
   * @param _manager - Address of the manager
   * @param _pauser - Address of the pauser
   * @param _bot - Address of the bot
   * @param _1InchRouter - Address of swap 1Inch router
   * @param _tokenIns - Array of the swap input tokens
   * @param _tokenOut - Address of the swap output token
   * @param _receiver - Address of the receiver
   */
  function initialize(
    address _admin,
    address _manager,
    address _pauser,
    address _bot,
    address _1InchRouter,
    address[] memory _tokenIns,
    address _tokenOut,
    address _receiver
  ) external initializer {
    require(_admin != address(0), "Invalid admin address");
    require(_manager != address(0), "Invalid manager address");
    require(_pauser != address(0), "Invalid pauser address");
    require(_bot != address(0), "Invalid bot address");
    require(_1InchRouter != address(0), "Invalid 1Inch router address");
    // check swap in tokens
    for (uint256 i = 0; i < _tokenIns.length; ++i) {
      require(_tokenIns[i] != address(0), "Invalid swap input token address");
      tokenInWhitelist[_tokenIns[i]] = true;
    }
    require(_tokenOut != address(0), "Invalid swap output token address");
    require(_receiver != address(0), "Invalid receiver address");

    __Pausable_init();
    __ReentrancyGuard_init();
    _grantRole(DEFAULT_ADMIN_ROLE, _admin);
    _grantRole(MANAGER, _manager);
    _grantRole(PAUSER, _pauser);
    _grantRole(BOT, _bot);
    _setRoleAdmin(BOT, MANAGER);

    routerWhitelist[_1InchRouter] = true;
    tokenOut = _tokenOut;
    receiver = _receiver;
  }

  /**
   * @dev Configure the state added in this release on an already-initialized proxy. Meant to be
   *      the call data of upgradeToAndCall so the upgrade and its configuration are atomic.
   * @param _oracle - Address of the price oracle
   * @param _maxSlippageBps - Tolerated shortfall against the oracle fair value, in bps
   * @param _maxDailyLossUsd - Per-UTC-day cumulative loss cap, 8-decimal USD
   */
  function reinitializeV2(
    address _oracle,
    uint256 _maxSlippageBps,
    uint256 _maxDailyLossUsd
  ) external onlyRole(DEFAULT_ADMIN_ROLE) reinitializer(2) {
    _setRoleAdmin(BOT, MANAGER);
    _setPriceGuard(_oracle, _maxSlippageBps);
    _setMaxDailyLossUsd(_maxDailyLossUsd);
  }

  // /* ============ External Functions ============ */

  /**
   * @dev buyback
   * @param _1inchRouter - 1inch router
   * @param _data - 1inch swap data
   */
  function buyback(
    address _1inchRouter,
    bytes calldata _data
  ) external override onlyRole(BOT) nonReentrant whenNotPaused {
    require(routerWhitelist[_1inchRouter], "router not whitelisted");
    require(bytes4(_data[0:4]) == SWAP_FUNCTION_SELECTOR, "Invalid 1Inch function selector");

    (, SwapDescription memory swapDesc, ) = abi.decode(_data[4:], (address, SwapDescription, bytes));
    require(tokenInWhitelist[address(swapDesc.srcToken)], "Invalid swap input token");
    require(address(swapDesc.dstToken) == tokenOut, "Invalid swap output token");
    require(address(swapDesc.dstReceiver) == receiver, "Invalid receiver");
    require(swapDesc.amount > 0, "Invalid swap input amount");
    require(address(swapDesc.srcToken) != tokenOut, "same token");
    require(swapDesc.minReturnAmount > 0, "zero min out");
    require(swapDesc.flags & ONE_INCH_PARTIAL_FILL == 0, "partial fill disabled");

    bool isNativeSrcToken = address(swapDesc.srcToken) == SWAP_NATIVE_TOKEN_ADDRESS;
    uint256 srcTokenBalance = _getTokenBalance(address(swapDesc.srcToken), address(this));
    require(srcTokenBalance >= swapDesc.amount, "Insufficient balance of swap input token");

    if (!isNativeSrcToken) {
      swapDesc.srcToken.forceApprove(_1inchRouter, swapDesc.amount);
    }
    uint256 beforeBalance = swapDesc.dstToken.balanceOf(receiver);
    (bool success, bytes memory result) = _1inchRouter.call{ value: isNativeSrcToken ? swapDesc.amount : 0 }(_data);
    if (!success) {
      revert(RevertReasonParser.parse(result, "1inch call failed: "));
    }
    if (!isNativeSrcToken) {
      swapDesc.srcToken.forceApprove(_1inchRouter, 0);
    }
    uint256 afterBalance = swapDesc.dstToken.balanceOf(receiver);
    uint256 diff = afterBalance - beforeBalance;
    (uint256 amountOut, ) = abi.decode(result, (uint256, uint256));
    require(amountOut == diff && amountOut >= swapDesc.minReturnAmount, "Invalid swap output amount");
    uint256 spent = srcTokenBalance - _getTokenBalance(address(swapDesc.srcToken), address(this));
    require(spent <= swapDesc.amount, "exceed amount in");
    _checkOracleMinOut(address(swapDesc.srcToken), tokenOut, spent, amountOut);

    uint256 today = (block.timestamp / DAY) * DAY;
    dailyBought[today] = dailyBought[today] + amountOut;

    emit BoughtBack(address(swapDesc.srcToken), address(swapDesc.dstToken), spent, amountOut);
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
  /// @param _spender The address of the spender.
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
    require(tokenInWhitelist[_tokenIn], "token not whitelisted");
    require(tokenOut == _tokenOut, "token not whitelisted");
    require(routerWhitelist[_router], "router not whitelisted");
    require(routerWhitelist[_spender], "spender not whitelisted");
    require(_amountIn > 0, "zero amount in");
    require(_amountOutMin > 0, "zero min out");
    require(_tokenIn != _tokenOut, "same token");

    (uint256 actualAmountIn, uint256 actualAmountOut) =
      _swapAndMeasure(_router, _spender, _tokenIn, _tokenOut, _amountIn, _swapData);

    require(actualAmountIn <= _amountIn, "exceed amount in");
    require(actualAmountOut >= _amountOutMin, "not enough profit");
    _checkOracleMinOut(_tokenIn, _tokenOut, actualAmountIn, actualAmountOut);

    dailyBought[(block.timestamp / DAY) * DAY] += actualAmountOut;

    emit BoughtBack(_router, _spender, _tokenIn, _tokenOut, actualAmountIn, actualAmountOut);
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
    uint256 beforeReceiverOut = _getTokenBalance(_tokenOut, receiver);

    _callRouter(_router, _spender, _tokenIn, _amountIn, _swapData);

    actualAmountIn = beforeTokenIn - _getTokenBalance(_tokenIn, address(this));
    uint256 heldAmountOut = _getTokenBalance(_tokenOut, address(this)) - beforeTokenOut;
    if (heldAmountOut > 0) IERC20(_tokenOut).safeTransfer(receiver, heldAmountOut);
    actualAmountOut = _getTokenBalance(_tokenOut, receiver) - beforeReceiverOut;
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
    (bool success, ) = _router.call{ value: isNativeTokenIn ? _amountIn : 0 }(_swapData);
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
  function setMaxDailyLossUsd(uint256 _usd8) external onlyRole(MANAGER) {
    _setMaxDailyLossUsd(_usd8);
  }

  function _setMaxDailyLossUsd(uint256 _usd8) private {
    require(_usd8 <= MAX_DAILY_LOSS_USD, "Invalid daily loss cap");
    maxDailyLossUsd = _usd8;
    emit MaxDailyLossUsdChanged(_usd8);
  }

  /// @dev clear the daily loss accumulator so a false trip does not block buybacks until the next UTC day
  function resetDailyLoss() external onlyRole(MANAGER) {
    dailyLossDay = block.timestamp / 1 days;
    dailyLossAccum = 0;
    emit DailyLossReset(dailyLossDay);
  }

  /**
   * @dev set the oracle price guard parameters
   * @param _oracle - Address of the price oracle
   * @param _maxSlippageBps - Tolerated shortfall against the oracle fair value, in bps
   */
  function setPriceGuard(address _oracle, uint256 _maxSlippageBps) external onlyRole(MANAGER) {
    _setPriceGuard(_oracle, _maxSlippageBps);
  }

  function _setPriceGuard(address _oracle, uint256 _maxSlippageBps) private {
    require(_oracle != address(0), "Invalid price oracle");
    require(_maxSlippageBps <= MAX_SLIPPAGE_BPS_CEILING, "Slippage too high");

    oracle = _oracle;
    maxSlippageBps = _maxSlippageBps;
    emit PriceGuardChanged(_oracle, _maxSlippageBps);
  }

  /// @dev Revoke BOT without changing its role admin.
  function revokeBot(address account) external onlyRole(MANAGER) {
    _revokeRole(BOT, account);
  }

  /**
   * @dev change receiver
   * @param _receiver - Address of the receiver
   */
  function changeReceiver(address _receiver) external onlyRole(MANAGER) {
    require(_receiver != address(0), "Invalid receiver");
    require(_receiver != receiver, "Receiver is the same");

    receiver = _receiver;
    emit ReceiverChanged(_receiver);
  }

  /// @dev sets the router whitelist.
  /// @param _router The address of the router.
  /// @param status The status of the router.
  function setRouterWhitelist(address _router, bool status) external onlyRole(MANAGER) {
    require(_router != address(0), "Invalid router address");
    require(routerWhitelist[_router] != status, "whitelist same status");
    routerWhitelist[_router] = status;
    emit RouterChanged(_router, status);
  }

  /**
   * @dev add token to swap input token whitelist
   * @param _tokenIn - Address of the swap input token
   */
  function addTokenInWhitelist(address _tokenIn) external onlyRole(MANAGER) {
    require(_tokenIn != address(0), "Invalid token");
    require(!tokenInWhitelist[_tokenIn], "Already whitelisted");

    tokenInWhitelist[_tokenIn] = true;
    emit TokenInChanged(_tokenIn, true);
  }

  /**
   * @dev remove token from swap input token whitelist
   * @param _tokenIn - Address of the swap input token
   */
  function removeTokenInWhitelist(address _tokenIn) external onlyRole(MANAGER) {
    require(tokenInWhitelist[_tokenIn], "Token is not in whitelist");

    delete tokenInWhitelist[_tokenIn];
    emit TokenInChanged(_tokenIn, false);
  }

  /**
   * @dev allows admin to withdraw tokens for emergency or recover any other mistaken tokens.
   * @param _token token address (address(0) or SWAP_NATIVE_TOKEN_ADDRESS for the native token)
   * @param _amount token amount
   */
  function emergencyWithdraw(address _token, uint256 _amount) external onlyRole(DEFAULT_ADMIN_ROLE) {
    if (_token == address(0) || _token == SWAP_NATIVE_TOKEN_ADDRESS) {
      (bool success, ) = payable(msg.sender).call{ value: _amount }("");
      require(success, "Withdraw failed");
    } else {
      IERC20(_token).safeTransfer(msg.sender, _amount);
    }
    emit EmergencyWithdraw(_token, _amount);
  }

  /**
   * @dev allows bot to withdraw tokens to the receiver address
   * @param _token token address
   * @param _amount token amount
   */
  function withdraw(address _token, uint256 _amount) external onlyRole(BOT) nonReentrant whenNotPaused {
    require(
      tokenInWhitelist[_token] || _token == SWAP_NATIVE_TOKEN_ADDRESS || _token == tokenOut,
      "Token not whitelisted"
    );
    require(_amount > 0, "Invalid amount");
    if (_token == SWAP_NATIVE_TOKEN_ADDRESS) {
      (bool success, ) = payable(receiver).call{ value: _amount }("");
      require(success, "Withdraw failed");
    } else {
      IERC20(_token).safeTransfer(receiver, _amount);
    }
  }

  /**
   * @dev pause the contract
   */
  function pause() external onlyRole(PAUSER) {
    _pause();
  }

  /**
   * @dev unpause the contract
   */
  function unpause() external onlyRole(MANAGER) {
    _unpause();
  }

  receive() external payable {}

  // /* ============ Internal Functions ============ */

  function _authorizeUpgrade(address newImplementation) internal override onlyRole(DEFAULT_ADMIN_ROLE) {}

  function _getTokenBalance(address _token, address account) internal view returns (uint256) {
    if (_token == SWAP_NATIVE_TOKEN_ADDRESS) {
      return account.balance;
    } else {
      return IERC20(_token).balanceOf(account);
    }
  }
}
