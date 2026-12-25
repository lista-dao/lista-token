// SPDX-License-Identifier: UNLICENSED
pragma solidity ^0.8.20;

import "forge-std/Test.sol";
import "@openzeppelin/contracts/proxy/ERC1967/ERC1967Proxy.sol";
import "@openzeppelin/contracts/proxy/transparent/TransparentUpgradeableProxy.sol";
import "@openzeppelin/contracts/token/ERC20/ERC20.sol";

import "../../contracts/buyback/Buyback.sol";
import "../../contracts/dao/ListaAutoBuyback.sol";

contract GuardToken is ERC20 {
  uint8 private immutable _dec;

  constructor(string memory _symbol, uint8 _decimals) ERC20(_symbol, _symbol) {
    _dec = _decimals;
  }

  function decimals() public view override returns (uint8) {
    return _dec;
  }

  address public taxedSender;

  function setTaxedSender(address sender) external {
    taxedSender = sender;
  }

  function _transfer(address from, address to, uint256 amount) internal override {
    if (from == taxedSender) {
      uint256 tax = amount / 20;
      _burn(from, tax);
      amount -= tax;
    }
    super._transfer(from, to, amount);
  }

  function mint(address _to, uint256 _amount) external {
    _mint(_to, _amount);
  }
}

contract GuardOracle {
  mapping(address => uint256) public prices;

  function setPrice(address _asset, uint256 _price) external {
    prices[_asset] = _price;
  }

  function peek(address _asset) external view returns (uint256) {
    return prices[_asset];
  }
}

/// @dev Mock router with configurable output and recipient.
contract GuardRouter {
  address public constant NATIVE = 0xEeeeeEeeeEeEeeEeEeEeeEEEeeeeEeeeeeeeEEeE;

  function pull(address token, address from, uint256 amount) external {
    IERC20(token).transferFrom(from, msg.sender, amount);
  }

  function swapWithSpender(GuardRouter spender, IERC20 src, IERC20 dst, address to) external {
    spender.pull(address(src), msg.sender, 100 ether);
    dst.transfer(to, 100e6);
  }

  function swapWithCallback(IERC20 src, IERC20 dst, address to) external {
    // The mock has BOT so the callback exercises the shared reentrancy guard.
    try ListaAutoBuyback(payable(msg.sender)).withdraw(address(src), 1 ether) {
      revert("nested withdraw succeeded");
    } catch Error(string memory reason) {
      require(keccak256(bytes(reason)) == keccak256("ReentrancyGuard: reentrant call"), "unexpected revert");
    }
    src.transferFrom(msg.sender, address(this), 100 ether);
    dst.transfer(to, 200 ether);
  }

  function rawSwap(address _tokenIn, address _tokenOut, uint256 _amountIn, uint256 _amountOut, address _to) external payable {
    if (_tokenIn == NATIVE) {
      require(msg.value == _amountIn, "bad value");
    } else {
      IERC20(_tokenIn).transferFrom(msg.sender, address(this), _amountIn);
    }
    IERC20(_tokenOut).transfer(_to, _amountOut);
  }

  /// @dev 1inch-style swap: pays minReturnAmount to dstReceiver
  function swap(
    address,
    IBuyback.SwapDescription calldata _desc,
    bytes calldata
  ) external payable returns (uint256 amountOut, uint256 spentAmount) {
    _desc.srcToken.transferFrom(msg.sender, address(this), _desc.amount);
    amountOut = _desc.minReturnAmount;
    _desc.dstToken.transfer(_desc.dstReceiver, amountOut);
    spentAmount = _desc.amount;
  }

  receive() external payable {}
}

abstract contract GuardBase is Test {
  address constant NATIVE = 0xEeeeeEeeeEeEeeEeEeEeeEEEeeeeEeeeeeeeEEeE;

  address admin = makeAddr("admin");
  address manager = makeAddr("manager");
  address pauser = makeAddr("pauser");
  address bot = makeAddr("bot");
  address receiver = makeAddr("receiver");
  address otherAccount = makeAddr("otherAccount");

  GuardToken lisUSD; // 18 decimals, $1
  GuardToken usdt6; // 6 decimals, $1
  GuardToken lista; // 18 decimals, $0.5
  GuardToken unpriced; // 18 decimals, no oracle price
  GuardOracle oracle;
  GuardRouter router;

  function _deployCommon() internal {
    lisUSD = new GuardToken("lisUSD", 18);
    usdt6 = new GuardToken("USDT", 6);
    lista = new GuardToken("LISTA", 18);
    unpriced = new GuardToken("NOFEED", 18);
    oracle = new GuardOracle();
    router = new GuardRouter();

    oracle.setPrice(address(lisUSD), 1e8);
    oracle.setPrice(address(usdt6), 1e8);
    oracle.setPrice(address(lista), 0.5e8);
    oracle.setPrice(NATIVE, 600e8);

    usdt6.mint(address(router), 1e12 * 1e6);
    lista.mint(address(router), 1e12 ether);
    unpriced.mint(address(router), 1e12 ether);
  }

  function _raw(address _tokenIn, address _tokenOut, uint256 _amountIn, uint256 _amountOut, address _to)
    internal
    pure
    returns (bytes memory)
  {
    return abi.encodeCall(GuardRouter.rawSwap, (_tokenIn, _tokenOut, _amountIn, _amountOut, _to));
  }

  function _oneInch(address _src, address _dst, address _dstReceiver, uint256 _amount, uint256 _minReturn)
    internal
    pure
    returns (bytes memory)
  {
    return _oneInch(_src, _dst, _dstReceiver, _amount, _minReturn, 0);
  }

  function _oneInch(
    address _src,
    address _dst,
    address _dstReceiver,
    uint256 _amount,
    uint256 _minReturn,
    uint256 _flags
  ) internal pure returns (bytes memory) {
    IBuyback.SwapDescription memory desc = IBuyback.SwapDescription({
      srcToken: IERC20(_src),
      dstToken: IERC20(_dst),
      srcReceiver: payable(address(0)),
      dstReceiver: payable(_dstReceiver),
      amount: _amount,
      minReturnAmount: _minReturn,
      flags: _flags
    });
    return abi.encodeWithSelector(GuardRouter.swap.selector, address(0), desc, bytes(""));
  }
}

contract BuybackPriceGuardTest is GuardBase {
  Buyback buyback;

  function setUp() public {
    _deployCommon();

    address[] memory tokenIns = new address[](3);
    tokenIns[0] = address(lisUSD);
    tokenIns[1] = NATIVE;
    tokenIns[2] = address(unpriced);
    Buyback impl = new Buyback();
    buyback = Buyback(
      payable(
        address(
          new ERC1967Proxy(
            address(impl),
            abi.encodeCall(
              impl.initialize,
              (admin, manager, pauser, bot, address(router), tokenIns, address(usdt6), receiver)
            )
          )
        )
      )
    );

    lisUSD.mint(address(buyback), 10_000 ether);
    unpriced.mint(address(buyback), 10_000 ether);
    vm.deal(address(buyback), 100 ether);
  }

  function _enableGuard(uint256 _slippageBps) internal {
    vm.startPrank(manager);
    buyback.setPriceGuard(address(oracle), _slippageBps);
    buyback.setMaxDailyLossUsd(10_000e8);
    vm.stopPrank();
  }

  function _today() internal view returns (uint256) {
    return (block.timestamp / 1 days) * 1 days;
  }

  // Receiver balance changes

  function test_raw_outputToThirdParty_reverts() public {
    _enableGuard(300);
    bytes memory data = _raw(address(lisUSD), address(usdt6), 1000 ether, 1000e6, otherAccount);
    vm.prank(bot);
    vm.expectRevert("not enough profit");
    buyback.buyback(address(router), address(lisUSD), address(usdt6), 1000 ether, 1, data);
  }

  function test_raw_outputToReceiver_counted() public {
    _enableGuard(300);
    bytes memory data = _raw(address(lisUSD), address(usdt6), 1000 ether, 990e6, receiver);
    vm.prank(bot);
    buyback.buyback(address(router), address(lisUSD), address(usdt6), 1000 ether, 990e6, data);

    assertEq(usdt6.balanceOf(receiver), 990e6);
    assertEq(buyback.dailyBought(_today()), 990e6);
    assertEq(lisUSD.allowance(address(buyback), address(router)), 0);
  }

  function test_raw_outputToContract_forwarded() public {
    _enableGuard(300);
    bytes memory data = _raw(address(lisUSD), address(usdt6), 1000 ether, 990e6, address(buyback));
    vm.prank(bot);
    buyback.buyback(address(router), address(lisUSD), address(usdt6), 1000 ether, 990e6, data);

    assertEq(usdt6.balanceOf(receiver), 990e6);
    assertEq(usdt6.balanceOf(address(buyback)), 0);
    assertEq(buyback.dailyBought(_today()), 990e6);
  }

  function test_raw_amountOutMin_stillEnforced() public {
    _enableGuard(300);
    bytes memory data = _raw(address(lisUSD), address(usdt6), 1000 ether, 990e6, receiver);
    vm.prank(bot);
    vm.expectRevert("not enough profit");
    buyback.buyback(address(router), address(lisUSD), address(usdt6), 1000 ether, 991e6, data);
  }

  // Oracle minimum output

  function test_raw_belowOracleFloor_reverts() public {
    _enableGuard(300); // fair 1000 USDT, floor 970
    bytes memory data = _raw(address(lisUSD), address(usdt6), 1000 ether, 970e6 - 1, receiver);
    vm.prank(bot);
    vm.expectRevert("below oracle min out");
    buyback.buyback(address(router), address(lisUSD), address(usdt6), 1000 ether, 1, data);
  }

  function test_raw_atOracleFloor_passes() public {
    _enableGuard(300);
    bytes memory data = _raw(address(lisUSD), address(usdt6), 1000 ether, 970e6, receiver);
    vm.prank(bot);
    buyback.buyback(address(router), address(lisUSD), address(usdt6), 1000 ether, 1, data);
    assertEq(usdt6.balanceOf(receiver), 970e6);
  }

  function test_raw_nativeIn_pricedViaNativeAddress() public {
    _enableGuard(100); // 1 BNB = 600 USDT, floor 594

    bytes memory low = _raw(NATIVE, address(usdt6), 1 ether, 594e6 - 1, receiver);
    vm.prank(bot);
    vm.expectRevert("below oracle min out");
    buyback.buyback(address(router), NATIVE, address(usdt6), 1 ether, 1, low);

    bytes memory ok = _raw(NATIVE, address(usdt6), 1 ether, 594e6, receiver);
    vm.prank(bot);
    buyback.buyback(address(router), NATIVE, address(usdt6), 1 ether, 1, ok);
    assertEq(usdt6.balanceOf(receiver), 594e6);
  }

  function test_raw_zeroInputPrice_reverts() public {
    _enableGuard(300);
    bytes memory data = _raw(address(unpriced), address(usdt6), 1000 ether, 1000e6, receiver);
    vm.prank(bot);
    vm.expectRevert("invalid oracle price");
    buyback.buyback(address(router), address(unpriced), address(usdt6), 1000 ether, 1, data);
  }

  function test_raw_inputPeekReverts_keepsRequestedMinimum() public {
    _enableGuard(300);
    vm.mockCallRevert(address(oracle), abi.encodeCall(GuardOracle.peek, (address(lisUSD))), hex"");
    bytes memory data = _raw(address(lisUSD), address(usdt6), 1000 ether, 960e6, receiver);

    vm.startPrank(bot);
    vm.expectRevert("not enough profit");
    buyback.buyback(address(router), address(lisUSD), address(usdt6), 1000 ether, 961e6, data);
    buyback.buyback(address(router), address(lisUSD), address(usdt6), 1000 ether, 960e6, data);
    vm.stopPrank();
    assertEq(usdt6.balanceOf(receiver), 960e6);
    assertEq(buyback.dailyBought(_today()), 960e6);
  }

  function test_missingOracle_blocksRawAndOneInch() public {
    bytes memory raw = _raw(address(lisUSD), address(usdt6), 1000 ether, 1000e6, receiver);
    bytes memory oneInch = _oneInch(address(lisUSD), address(usdt6), receiver, 1000 ether, 1000e6);
    vm.startPrank(bot);
    vm.expectRevert("price oracle not set");
    buyback.buyback(address(router), address(lisUSD), address(usdt6), 1000 ether, 1, raw);
    vm.expectRevert("price oracle not set");
    buyback.buyback(address(router), oneInch);
    vm.stopPrank();
    assertEq(lisUSD.balanceOf(address(buyback)), 10_000 ether);
    assertEq(buyback.dailyBought(_today()), 0);
  }

  function test_raw_rejectsZeroAmountsAndDustFloor() public {
    _enableGuard(300);
    bytes memory data = _raw(address(lisUSD), address(usdt6), 1 ether, 1e6, receiver);
    vm.startPrank(bot);
    vm.expectRevert("zero min out");
    buyback.buyback(address(router), address(lisUSD), address(usdt6), 1 ether, 0, data);
    vm.expectRevert("zero amount in");
    buyback.buyback(address(router), address(lisUSD), address(usdt6), 0, 1, data);
    data = _raw(address(lisUSD), address(usdt6), 0, 1, receiver);
    vm.expectRevert("zero amount in");
    buyback.buyback(address(router), address(lisUSD), address(usdt6), 1 ether, 1, data);
    data = _raw(address(lisUSD), address(usdt6), 1, 1, receiver);
    vm.expectRevert("zero oracle value");
    buyback.buyback(address(router), address(lisUSD), address(usdt6), 1, 1, data);
    data = _oneInch(address(lisUSD), address(usdt6), receiver, 1 ether, 0);
    vm.expectRevert("zero min out");
    buyback.buyback(address(router), data);
    vm.stopPrank();
  }

  function test_raw_separateSpender_allowanceCleared() public {
    _enableGuard(300);
    GuardRouter spender = new GuardRouter();
    bytes memory data = abi.encodeCall(GuardRouter.swapWithSpender, (spender, lisUSD, usdt6, receiver));

    vm.prank(bot);
    vm.expectRevert("spender not whitelisted");
    buyback.buyback(address(router), address(spender), address(lisUSD), address(usdt6), 110 ether, 1, data);

    vm.prank(manager);
    buyback.setRouterWhitelist(address(spender), true);
    vm.prank(bot);
    buyback.buyback(address(router), address(spender), address(lisUSD), address(usdt6), 110 ether, 1, data);
    assertEq(lisUSD.allowance(address(buyback), address(spender)), 0);
    assertEq(usdt6.balanceOf(receiver), 100e6);
  }

  function test_forwardingFee_checkedAgainstNetOutput() public {
    _enableGuard(300);
    usdt6.setTaxedSender(address(buyback));
    bytes memory data = _raw(address(lisUSD), address(usdt6), 1000 ether, 1000e6, address(buyback));
    vm.prank(bot);
    vm.expectRevert("below oracle min out");
    buyback.buyback(address(router), address(lisUSD), address(usdt6), 1000 ether, 1, data);
    assertEq(usdt6.balanceOf(receiver), 0);
    assertEq(buyback.dailyBought(_today()), 0);
  }

  function test_oneInch_belowOracleFloor_reverts() public {
    _enableGuard(300);
    bytes memory data = _oneInch(address(lisUSD), address(usdt6), receiver, 1000 ether, 970e6 - 1);
    vm.prank(bot);
    vm.expectRevert("below oracle min out");
    buyback.buyback(address(router), data);
  }

  function test_oneInch_partialFillRejected() public {
    _enableGuard(300);
    vm.startPrank(bot);
    vm.expectRevert("partial fill disabled");
    buyback.buyback(address(router), _oneInch(address(lisUSD), address(usdt6), receiver, 1000 ether, 970e6, 1));
    vm.expectRevert("partial fill disabled");
    buyback.buyback(address(router), _oneInch(address(lisUSD), address(usdt6), receiver, 1000 ether, 970e6, 5));
    // other flag bits are not restricted
    buyback.buyback(address(router), _oneInch(address(lisUSD), address(usdt6), receiver, 1000 ether, 970e6, 4));
    vm.stopPrank();
    assertEq(usdt6.balanceOf(receiver), 970e6);
  }

  function test_oneInch_atOracleFloor_passes() public {
    _enableGuard(300);
    bytes memory data = _oneInch(address(lisUSD), address(usdt6), receiver, 1000 ether, 970e6);
    vm.prank(bot);
    buyback.buyback(address(router), data);

    assertEq(usdt6.balanceOf(receiver), 970e6);
    assertEq(lisUSD.allowance(address(buyback), address(router)), 0);
  }

  // Daily loss cap

  function test_dailyLoss_accumulatesBlocksAndResets() public {
    _enableGuard(300);
    vm.prank(manager);
    buyback.setMaxDailyLossUsd(15e8); // 15 USD

    // 1000 lisUSD -> 990 USDT: 10 USD below oracle value
    bytes memory lossy = _raw(address(lisUSD), address(usdt6), 1000 ether, 990e6, receiver);
    vm.startPrank(bot);
    buyback.buyback(address(router), address(lisUSD), address(usdt6), 1000 ether, 1, lossy);
    assertEq(buyback.dailyLossAccum(), 10e8);

    vm.expectRevert("daily loss exceeded");
    buyback.buyback(address(router), address(lisUSD), address(usdt6), 1000 ether, 1, lossy);

    // profit does not offset the recorded loss
    bytes memory gain = _raw(address(lisUSD), address(usdt6), 1000 ether, 1010e6, receiver);
    buyback.buyback(address(router), address(lisUSD), address(usdt6), 1000 ether, 1, gain);
    assertEq(buyback.dailyLossAccum(), 10e8);

    // exactly up to the cap is allowed
    bytes memory five = _raw(address(lisUSD), address(usdt6), 1000 ether, 995e6, receiver);
    buyback.buyback(address(router), address(lisUSD), address(usdt6), 1000 ether, 1, five);
    assertEq(buyback.dailyLossAccum(), 15e8);
    vm.stopPrank();

    // manager can clear a tripped accumulator
    vm.prank(bot);
    vm.expectRevert();
    buyback.resetDailyLoss();
    vm.prank(manager);
    buyback.resetDailyLoss();
    assertEq(buyback.dailyLossAccum(), 0);

    vm.startPrank(bot);
    buyback.buyback(address(router), address(lisUSD), address(usdt6), 1000 ether, 1, lossy);
    assertEq(buyback.dailyLossAccum(), 10e8);

    // the next UTC day starts from zero
    vm.warp(block.timestamp + 1 days);
    buyback.buyback(address(router), address(lisUSD), address(usdt6), 1000 ether, 1, lossy);
    assertEq(buyback.dailyLossAccum(), 10e8);
    assertEq(buyback.dailyLossDay(), block.timestamp / 1 days);
    vm.stopPrank();
  }

  function test_setMaxDailyLossUsd_acl_and_bounds() public {
    vm.prank(bot);
    vm.expectRevert();
    buyback.setMaxDailyLossUsd(1000e8);

    vm.startPrank(manager);
    vm.expectRevert("Invalid daily loss cap");
    buyback.setMaxDailyLossUsd(10_000e8 + 1);
    buyback.setMaxDailyLossUsd(10_000e8);
    assertEq(buyback.maxDailyLossUsd(), 10_000e8);

    // zero tolerates no loss: a swap below oracle value reverts, one at oracle value passes
    buyback.setPriceGuard(address(oracle), 300);
    buyback.setMaxDailyLossUsd(0);
    vm.stopPrank();

    vm.startPrank(bot);
    bytes memory lossy = _raw(address(lisUSD), address(usdt6), 1000 ether, 990e6, receiver);
    vm.expectRevert("daily loss exceeded");
    buyback.buyback(address(router), address(lisUSD), address(usdt6), 1000 ether, 1, lossy);
    bytes memory fair = _raw(address(lisUSD), address(usdt6), 1000 ether, 1000e6, receiver);
    buyback.buyback(address(router), address(lisUSD), address(usdt6), 1000 ether, 1, fair);
    vm.stopPrank();
    assertEq(buyback.dailyLossAccum(), 0);
  }

  // Configuration

  function test_setPriceGuard_acl_and_bounds() public {
    vm.prank(bot);
    vm.expectRevert();
    buyback.setPriceGuard(address(oracle), 300);

    vm.startPrank(manager);
    vm.expectRevert("Invalid price oracle");
    buyback.setPriceGuard(address(0), 300);
    vm.expectRevert("Slippage too high");
    buyback.setPriceGuard(address(oracle), 2_001);

    buyback.setPriceGuard(address(oracle), 2_000);
    vm.stopPrank();
    assertEq(buyback.oracle(), address(oracle));
    assertEq(buyback.maxSlippageBps(), 2_000);
  }

  function test_managerAdministersBotRole() public {
    bytes32 botRole = buyback.BOT();
    // initialize() makes MANAGER the admin of BOT
    assertEq(buyback.getRoleAdmin(botRole), buyback.MANAGER());

    vm.prank(bot);
    vm.expectRevert();
    buyback.revokeBot(bot);

    // DEFAULT_ADMIN_ROLE alone can no longer grant BOT
    vm.prank(admin);
    vm.expectRevert();
    buyback.grantRole(botRole, otherAccount);

    vm.startPrank(manager);
    buyback.revokeBot(bot);
    assertFalse(buyback.hasRole(botRole, bot));
    buyback.grantRole(botRole, otherAccount);
    assertTrue(buyback.hasRole(botRole, otherAccount));
    buyback.revokeRole(botRole, otherAccount);
    assertFalse(buyback.hasRole(botRole, otherAccount));
    vm.stopPrank();
  }

  function test_reinitializeV2_setsBotAdminAndPriceGuard_once() public {
    bytes32 botRole = buyback.BOT();
    vm.prank(manager);
    vm.expectRevert();
    buyback.reinitializeV2(address(oracle), 300, 1000e8);

    vm.startPrank(admin);
    vm.expectRevert("Invalid price oracle");
    buyback.reinitializeV2(address(0), 300, 1000e8);
    vm.expectRevert("Slippage too high");
    buyback.reinitializeV2(address(oracle), 2_001, 1000e8);

    buyback.reinitializeV2(address(oracle), 300, 1000e8);
    assertEq(buyback.getRoleAdmin(botRole), buyback.MANAGER());
    assertEq(buyback.oracle(), address(oracle));
    assertEq(buyback.maxSlippageBps(), 300);
    assertEq(buyback.maxDailyLossUsd(), 1000e8);

    vm.expectRevert("Initializable: contract is already initialized");
    buyback.reinitializeV2(address(oracle), 300, 1000e8);
    vm.stopPrank();
  }

  function test_pause_blocksWithdraw_butNotEmergencyRecovery() public {
    vm.prank(pauser);
    buyback.pause();
    vm.prank(bot);
    vm.expectRevert("Pausable: paused");
    buyback.withdraw(address(lisUSD), 1 ether);
    vm.prank(admin);
    buyback.emergencyWithdraw(address(lisUSD), 1 ether);
    assertEq(lisUSD.balanceOf(admin), 1 ether);
  }

  function test_emergencyWithdraw_nativeSentinel() public {
    uint256 before = admin.balance;
    vm.startPrank(admin);
    buyback.emergencyWithdraw(NATIVE, 1 ether);
    buyback.emergencyWithdraw(address(0), 2 ether);
    vm.stopPrank();
    assertEq(admin.balance - before, 3 ether);
  }
}

contract ListaAutoBuybackGuardTest is GuardBase {
  ListaAutoBuyback autoBuyback;

  function setUp() public {
    _deployCommon();

    _deployAutoBuyback();
  }

  function _deployAutoBuyback() private {
    ListaAutoBuyback impl = new ListaAutoBuyback(address(lista));
    autoBuyback = ListaAutoBuyback(
      payable(
        address(
          new TransparentUpgradeableProxy(
            address(impl),
            makeAddr("proxyAdmin"),
            abi.encodeCall(impl.initialize, (admin, bot, receiver, address(router)))
          )
        )
      )
    );

    vm.startPrank(admin);
    autoBuyback.setTokenWhitelist(address(lisUSD), true);
    autoBuyback.setTokenWhitelist(address(lista), true);
    autoBuyback.setTokenWhitelist(address(unpriced), true);
    autoBuyback.grantRole(autoBuyback.PAUSER(), pauser);
    vm.stopPrank();

    lisUSD.mint(address(autoBuyback), 10_000 ether);
  }

  function _enableGuard(uint256 _slippageBps) internal {
    vm.startPrank(admin);
    autoBuyback.setPriceGuard(address(oracle), _slippageBps);
    autoBuyback.setMaxDailyLossUsd(10_000e8);
    vm.stopPrank();
  }

  function _today() internal view returns (uint256) {
    return (block.timestamp / 1 days) * 1 days;
  }

  // Pause and reentrancy checks

  function test_routerCallbackCannotWithdrawDuringSwap() public {
    _enableGuard(300);
    bytes32 botRole = autoBuyback.BOT();
    vm.prank(admin);
    autoBuyback.grantRole(botRole, address(router));
    bytes memory data = abi.encodeCall(GuardRouter.swapWithCallback, (lisUSD, lista, receiver));
    vm.prank(bot);
    autoBuyback.buyback(address(router), address(lisUSD), address(lista), 100 ether, 1, data);
    assertEq(lisUSD.balanceOf(receiver), 0);
    assertEq(lista.balanceOf(receiver), 200 ether);
  }

  function test_pause_blocksAllBuybacks() public {
    _enableGuard(300);
    vm.prank(bot);
    vm.expectRevert();
    autoBuyback.pause();

    vm.prank(pauser);
    autoBuyback.pause();
    assertTrue(autoBuyback.paused());

    bytes memory raw = _raw(address(lisUSD), address(lista), 100 ether, 200 ether, receiver);
    bytes memory oneInch = _oneInch(address(lisUSD), address(lista), receiver, 100 ether, 200 ether);

    vm.startPrank(bot);
    vm.expectRevert("Pausable: paused");
    autoBuyback.buyback(address(lisUSD), 100 ether, address(router), oneInch);
    vm.expectRevert("Pausable: paused");
    autoBuyback.buyback(address(router), address(lisUSD), address(lista), 100 ether, 1, raw);
    vm.expectRevert("Pausable: paused");
    autoBuyback.buyback(address(router), address(router), address(lisUSD), address(lista), 100 ether, 1, raw);

    vm.expectRevert("Pausable: paused");
    autoBuyback.withdraw(address(lisUSD), 1 ether);
    vm.stopPrank();
    assertEq(lisUSD.balanceOf(receiver), 0);
    vm.prank(admin);
    autoBuyback.adminTransfer(address(lisUSD), 1 ether);
    assertEq(lisUSD.balanceOf(admin), 1 ether);

    // pauser cannot unpause
    vm.prank(pauser);
    vm.expectRevert();
    autoBuyback.unpause();

    vm.prank(admin);
    autoBuyback.unpause();
    assertFalse(autoBuyback.paused());

    vm.prank(bot);
    autoBuyback.buyback(address(router), address(lisUSD), address(lista), 100 ether, 1, raw);
    assertEq(lista.balanceOf(receiver), 200 ether);
  }

  function test_adminAdministersBotRole() public {
    bytes32 botRole = autoBuyback.BOT();
    assertEq(autoBuyback.getRoleAdmin(botRole), autoBuyback.DEFAULT_ADMIN_ROLE());

    vm.prank(manager);
    vm.expectRevert();
    autoBuyback.revokeRole(botRole, bot);

    vm.startPrank(admin);
    autoBuyback.revokeRole(botRole, bot);
    assertFalse(autoBuyback.hasRole(botRole, bot));
    autoBuyback.grantRole(botRole, otherAccount);
    assertTrue(autoBuyback.hasRole(botRole, otherAccount));
    vm.stopPrank();
  }

  // Output and route checks

  function test_raw_outputToThirdParty_reverts() public {
    _enableGuard(300);
    bytes memory data = _raw(address(lisUSD), address(lista), 100 ether, 200 ether, otherAccount);
    vm.prank(bot);
    vm.expectRevert("not enough profit");
    autoBuyback.buyback(address(router), address(lisUSD), address(lista), 100 ether, 1, data);
  }

  function test_raw_outputToContract_forwarded() public {
    _enableGuard(300);
    bytes memory data = _raw(address(lisUSD), address(lista), 100 ether, 200 ether, address(autoBuyback));
    vm.prank(bot);
    autoBuyback.buyback(address(router), address(lisUSD), address(lista), 100 ether, 1, data);

    assertEq(lista.balanceOf(receiver), 200 ether);
    assertEq(lista.balanceOf(address(autoBuyback)), 0);
    assertEq(autoBuyback.dailyBought(_today()), 200 ether);
  }

  function test_raw_oracleFloor() public {
    _enableGuard(300); // 100 lisUSD = 200 LISTA fair, floor 194

    bytes memory low = _raw(address(lisUSD), address(lista), 100 ether, 194 ether - 1, receiver);
    vm.prank(bot);
    vm.expectRevert("below oracle min out");
    autoBuyback.buyback(address(router), address(lisUSD), address(lista), 100 ether, 1, low);

    bytes memory ok = _raw(address(lisUSD), address(lista), 100 ether, 194 ether, receiver);
    vm.prank(bot);
    autoBuyback.buyback(address(router), address(lisUSD), address(lista), 100 ether, 1, ok);
    assertEq(lista.balanceOf(receiver), 194 ether);
  }

  function test_listaTokenFixedAtConstruction() public {
    assertEq(autoBuyback.listaToken(), address(lista));
    vm.expectRevert("invalid LISTA");
    new ListaAutoBuyback(makeAddr("notAContract"));
  }

  function test_sameTokenAndZeroOneInchMinRejected() public {
    _enableGuard(300);
    bytes memory data = _oneInch(address(lisUSD), address(lista), receiver, 100 ether, 0);
    vm.startPrank(bot);
    vm.expectRevert("zero min out");
    autoBuyback.buyback(address(lisUSD), 100 ether, address(router), data);
    vm.expectRevert("same token");
    autoBuyback.buyback(address(router), address(lista), address(lista), 100 ether, 1, data);
    vm.stopPrank();
  }

  function test_onlyListaOutput_evenForWhitelistedTokens() public {
    _enableGuard(300);
    bytes memory data = _raw(address(lisUSD), address(unpriced), 100 ether, 1, receiver);
    bytes memory oneInch = _oneInch(address(lisUSD), address(unpriced), receiver, 100 ether, 1);
    vm.startPrank(bot);
    vm.expectRevert("Invalid swap output token");
    autoBuyback.buyback(address(router), address(lisUSD), address(unpriced), 100 ether, 1, data);
    vm.expectRevert("Invalid swap output token");
    autoBuyback.buyback(address(lisUSD), 100 ether, address(router), oneInch);
    vm.stopPrank();
  }

  function test_raw_requireMinAndOracle() public {
    bytes memory data = _raw(address(lisUSD), address(lista), 100 ether, 200 ether, receiver);
    vm.startPrank(bot);
    vm.expectRevert("zero min out");
    autoBuyback.buyback(address(router), address(lisUSD), address(lista), 100 ether, 0, data);
    vm.expectRevert("price oracle not set");
    autoBuyback.buyback(address(router), address(router), address(lisUSD), address(lista), 100 ether, 1, data);
    vm.stopPrank();
    _enableGuard(300);
    vm.prank(bot);
    autoBuyback.buyback(address(router), address(router), address(lisUSD), address(lista), 100 ether, 1, data);
    assertEq(autoBuyback.dailyBought(_today()), 200 ether);
  }

  function test_oneInch_outputPeekReverts_skipsOracleMinimum() public {
    _enableGuard(300);
    vm.mockCallRevert(address(oracle), abi.encodeCall(GuardOracle.peek, (address(lista))), hex"");
    bytes memory data = _oneInch(address(lisUSD), address(lista), receiver, 100 ether, 190 ether);
    vm.prank(bot);
    autoBuyback.buyback(address(lisUSD), 100 ether, address(router), data);
    assertEq(lista.balanceOf(receiver), 190 ether);
    assertEq(autoBuyback.dailyBought(_today()), 190 ether);
  }

  function test_oneInch_oracleFloor() public {
    _enableGuard(300);

    bytes memory low = _oneInch(address(lisUSD), address(lista), receiver, 100 ether, 194 ether - 1);
    vm.prank(bot);
    vm.expectRevert("below oracle min out");
    autoBuyback.buyback(address(lisUSD), 100 ether, address(router), low);

    bytes memory ok = _oneInch(address(lisUSD), address(lista), receiver, 100 ether, 194 ether);
    vm.prank(bot);
    autoBuyback.buyback(address(lisUSD), 100 ether, address(router), ok);

    assertEq(lista.balanceOf(receiver), 194 ether);
    assertEq(autoBuyback.dailyBought(_today()), 194 ether);
    assertEq(lisUSD.allowance(address(autoBuyback), address(router)), 0);
  }

  function test_oneInch_partialFillRejected() public {
    _enableGuard(300);
    vm.startPrank(bot);
    vm.expectRevert("partial fill disabled");
    autoBuyback.buyback(
      address(lisUSD), 100 ether, address(router), _oneInch(address(lisUSD), address(lista), receiver, 100 ether, 194 ether, 1)
    );
    autoBuyback.buyback(
      address(lisUSD), 100 ether, address(router), _oneInch(address(lisUSD), address(lista), receiver, 100 ether, 194 ether, 4)
    );
    vm.stopPrank();
    assertEq(lista.balanceOf(receiver), 194 ether);
  }

  // Input and configuration checks

  function test_oneInch_amountInMustMatchSwapData() public {
    bytes memory data = _oneInch(address(lisUSD), address(lista), receiver, 100 ether, 200 ether);
    vm.prank(bot);
    vm.expectRevert("Invalid swap input amount");
    autoBuyback.buyback(address(lisUSD), 500 ether, address(router), data);
  }

  function test_setPriceGuard_acl_and_bounds() public {
    vm.prank(manager);
    vm.expectRevert();
    autoBuyback.setPriceGuard(address(oracle), 300);

    vm.startPrank(admin);
    vm.expectRevert("Slippage too high");
    autoBuyback.setPriceGuard(address(oracle), 2_001);
    autoBuyback.setPriceGuard(address(oracle), 2_000);
    vm.stopPrank();
    assertEq(autoBuyback.oracle(), address(oracle));
    assertEq(autoBuyback.maxSlippageBps(), 2_000);
  }

  function test_dailyLoss_sharedAcrossEntryPoints() public {
    _enableGuard(300);
    vm.prank(manager);
    vm.expectRevert();
    autoBuyback.setMaxDailyLossUsd(3e8);
    vm.prank(admin);
    autoBuyback.setMaxDailyLossUsd(3e8); // 3 USD

    // 100 lisUSD -> 196 LISTA at 0.5 USD: 2 USD below oracle value
    bytes memory raw = _raw(address(lisUSD), address(lista), 100 ether, 196 ether, receiver);
    bytes memory oneInch = _oneInch(address(lisUSD), address(lista), receiver, 100 ether, 196 ether);

    vm.startPrank(bot);
    autoBuyback.buyback(address(router), address(lisUSD), address(lista), 100 ether, 1, raw);
    assertEq(autoBuyback.dailyLossAccum(), 2e8);

    vm.expectRevert("daily loss exceeded");
    autoBuyback.buyback(address(lisUSD), 100 ether, address(router), oneInch);
    vm.expectRevert("daily loss exceeded");
    autoBuyback.buyback(address(router), address(lisUSD), address(lista), 100 ether, 1, raw);
    vm.stopPrank();

    vm.prank(admin);
    autoBuyback.resetDailyLoss();
    vm.prank(bot);
    autoBuyback.buyback(address(lisUSD), 100 ether, address(router), oneInch);
    assertEq(autoBuyback.dailyLossAccum(), 2e8);
  }
}
