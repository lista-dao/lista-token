// SPDX-License-Identifier: UNLICENSED
pragma solidity ^0.8.10;

import "forge-std/Test.sol";
import "forge-std/console.sol";

import "@openzeppelin/contracts/proxy/transparent/ProxyAdmin.sol";
import "@openzeppelin/contracts/proxy/transparent/TransparentUpgradeableProxy.sol";
import "../contracts/dao/erc20LpProvider/ThenaERC20LpProvidableListaDistributor.sol";
import "../contracts/dao/erc20LpProvider/ERC20LpTokenProvider.sol";
import "../contracts/mock/MockERC20.sol";
import "../contracts/dao/interfaces/IDistributor.sol";
import "./interfaces/IThenaUniProxy.sol";
import "../contracts/dao/StakingVault.sol";
import "../contracts/dao/ThenaStaking.sol";
import "@openzeppelin/contracts/token/ERC20/IERC20.sol";

interface IThenaStaking {
    function activateEmergencyMode() external;
}

interface IClisBNB is IERC20 {
    function addMinter(address minter) external;
    function _minters(address minter) external returns (bool);
}

interface ISwapRouter {
    struct ExactInputSingleParams {
        address tokenIn;
        address tokenOut;
        address recipient;
        uint256 deadline;
        uint256 amountIn;
        uint256 amountOutMinimum;
        uint160 limitSqrtPrice;
    }
    function exactInputSingle(ExactInputSingleParams calldata params) external payable returns (uint256 amountOut);
}

contract ThenaStakingDistributorTest is Test {

    // LP token of distributor, token of provider
    IERC20 lpToken = IERC20(0x3685502Ea3EA4175FB5cBB5344F74D2138A96708);
    // LP token of Provider
    IClisBNB clisBNB = IClisBNB(0x4b30fcAA7945fE9fDEFD2895aae539ba102Ed6F6);
    address clisBNBOwner = 0x702115D6d3Bbb37F407aae4dEcf9d09980e28ebc;

    address owner = 0x8d388136d578dCD791D081c6042284CED6d9B0c6; // TimeLock
    address proxyAdminOwner = 0x07D274a68393E8b8a2CCf19A2ce4Ba3518735253;
    ProxyAdmin proxyAdmin = ProxyAdmin(0xBd8789025E91AF10487455B692419F82523D29Be);
    address user1 = address(0x1111);
    address user2 = address(0x2222);
    address thenaStakingPoolOwner = 0xb065E4F5D71a55a4e4FC2BD871B36E33053cabEB;

    IERC20 token0 = IERC20(0xB0b84D294e0C75A6abe60171b70edEb2EFd14A1B); // slisBNB
    IERC20 token1 = IERC20(0xbb4CdB9CBd36B01bD1cBaEBF2De08d9173bc095c); // wBNB
    IERC20 rewardToken = IERC20(0xF4C8E32EaDEC4BFe97E0F595AdD0f4450a863a11);
    address poolAddress = address(0x7Db93DC92ecA0c59c530A0c4bCD26a7bf363d5D1);

    IThenaUniProxy thenaUniProxy = IThenaUniProxy(0xF75c017E3b023a593505e281b565ED35Cc120efa);

    ThenaERC20LpProvidableListaDistributor slisBNBBNBThenaCorrelatedDistributor = ThenaERC20LpProvidableListaDistributor(0xFf5ed1E64aCA62c822B178FFa5C36B40c112Eb00);
    StakingVault stakingVault = StakingVault(0xF40D0d497966fe198765877484FFf08c2D2004ad);
    ThenaStaking thenaStaking = ThenaStaking(0xFA5B482882F9e025facCcE558c2F72c6c50AC719);

    ERC20LpTokenProvider tokenProvider;

    ISwapRouter thenaSwapRouter = ISwapRouter(0x327Dd3208f0bCF590A66110aCB6e5e6941A4EfA0);

    uint256 MAX_UINT256 = type(uint256).max;

    function setUp() public {
        vm.createSelectFork("bsc");

        deal(user1, 100 ether);
        deal(address(token0), user1, 10001 ether);
        deal(address(token1), user1, 10002 ether);

        deal(user2, 103 ether);
        deal(address(token0), user2, 10004 ether);
        deal(address(token1), user2, 10005 ether);

        // deploy token provider
        vm.startPrank(owner);
        ERC20LpTokenProvider tokenProviderImpl = new ERC20LpTokenProvider();
        TransparentUpgradeableProxy tokenProviderProxy = new TransparentUpgradeableProxy(
            address(tokenProviderImpl),
            address(proxyAdmin),
            abi.encodeWithSignature("initialize(address,address,address,address,address,address,address,uint128,uint128)",
                owner,
                owner,
                owner,
                address(clisBNB),
                address(lpToken),
                address(slisBNBBNBThenaCorrelatedDistributor),
                address(owner),
                0.93 ether,
                0.93 ether
            )
        );
        tokenProvider = ERC20LpTokenProvider(address(tokenProviderProxy));
        vm.stopPrank();

        // add token provider as clisBNB's minter
        if (!clisBNB._minters(address(tokenProvider))) {
            vm.prank(clisBNBOwner);
            clisBNB.addMinter(address(tokenProvider));
        }

        // upgrade distributor
        vm.startPrank(proxyAdminOwner);
        ITransparentUpgradeableProxy proxy = ITransparentUpgradeableProxy(address(slisBNBBNBThenaCorrelatedDistributor));
        ThenaERC20LpProvidableListaDistributor impl = new ThenaERC20LpProvidableListaDistributor();
        proxyAdmin.upgradeAndCall(proxy, address(impl), "");
        vm.stopPrank();

        vm.startPrank(owner);
        if (slisBNBBNBThenaCorrelatedDistributor.tokenProviderMode()) {
            slisBNBBNBThenaCorrelatedDistributor.setTokenProviderMode(false);
        }
        if (!slisBNBBNBThenaCorrelatedDistributor.hasRole(keccak256("TOKEN_PROVIDER"), address(tokenProvider))) {
            slisBNBBNBThenaCorrelatedDistributor.grantRole(keccak256("TOKEN_PROVIDER"), address(tokenProvider));
        }
        tokenProvider.setUserLpRate(0.8 ether);
        tokenProvider.setExchangeRate(0.9 ether);
        vm.stopPrank();
    }


    function test_emergencyWithdraw() public {
        // activate ThenaStakingPool's emergency mode
        vm.prank(thenaStakingPoolOwner);
        IThenaStaking(address(poolAddress)).activateEmergencyMode();

        (,,,,bool _active,) = thenaStaking.pools(address(lpToken));
        assertTrue(_active, "pool should be active");
        vm.startPrank(owner);
        // address lpToken_ = address(slisBNBBNBThenaCorrelatedDistributor);
        thenaStaking.emergencyWithdraw(address(lpToken));
        vm.stopPrank();

        assertTrue(thenaStaking.emergencyModeForLpToken(address(lpToken)), "emergency mode should be true");
    }

}
