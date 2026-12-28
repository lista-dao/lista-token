// SPDX-License-Identifier: MIT
pragma solidity ^0.8.10;

import { Script, console } from "forge-std/Script.sol";
import { TransparentUpgradeableProxy, ITransparentUpgradeableProxy } from "@openzeppelin/contracts/proxy/transparent/TransparentUpgradeableProxy.sol";
import { ProxyAdmin } from "@openzeppelin/contracts/proxy/transparent/ProxyAdmin.sol";
import { ListaRevenueDistributor } from "../../../contracts/dao/ListaRevenueDistributor.sol";

/**
 * @dev Replacement deployment of ListaRevenueDistributor on Ethereum (1) and Robinhood Chain (4663).
 *      TransparentUpgradeableProxy + a dedicated OZ v4.9.3 ProxyAdmin owned by the chain's 24h TimeLock.
 *      Reuses the implementation already live on each chain: no logic change.
 *
 * Dry run (no broadcast):
 *   source .env && forge script scripts/foundry/eth/deploy_listaRevenueDistributor.sol --fork-url $ETHEREUM_RPC
 *
 * Run (ETH mainnet):
 *   source .env && forge script scripts/foundry/eth/deploy_listaRevenueDistributor.sol \
 *     --rpc-url $ETHEREUM_RPC --broadcast --verify --etherscan-api-key $ETHERSCAN_API_KEY
 *
 * Run (Robinhood Chain):
 *   source .env && forge script scripts/foundry/eth/deploy_listaRevenueDistributor.sol \
 *     --rpc-url $ROBINHOOD_RPC --broadcast --verify
 */
contract ListaRevenueDistributorDeploy is Script {
  address constant MANAGER_SAFE = 0x8d388136d578dCD791D081c6042284CED6d9B0c6;
  bytes32 constant ADMIN_SLOT = 0xb53127684a568b3173ae13b9f8a6016e243e63b6e8ee1178d6a717850b5d6103;
  bytes32 constant IMPL_SLOT = 0x360894a13ba1a3210667c828492db98dca3e2076cc3735a920a3ca505d382bbc;

  function run() public {
    uint256 pk = vm.envUint("PRIVATE_KEY");
    address deployer = vm.addr(pk);
    console.log("Deployer:", deployer);

    address impl;
    address timelock;
    address marketFactory;
    address lista;
    address[] memory tokens;

    if (block.chainid == 1) {
      impl = 0x6Da6cD7871626203d1cB03E501F638cEC94B6990;
      timelock = 0xa18ae79AEDA3e711E0CD64cfe1Cd06402d400D61; // TimeLock_ETH_2
      marketFactory = 0xA2ff080D4c0b71B6c8796129DD4aCc0B09D7592c;
      lista = 0x11632069F202B06d5FF56AEB4aAbD0662dd1933b;
      tokens = new address[](4);
      tokens[0] = 0xA0b86991c6218b36c1d19D4a2e9Eb0cE3606eB48; // USDC
      tokens[1] = 0xdAC17F958D2ee523a2206206994597C13D831ec7; // USDT
      tokens[2] = 0xC02aaA39b223FE8D0A0e5C4F27eAD9083C756Cc2; // WETH
      tokens[3] = 0x8d0D000Ee44948FC98c9B98A4FA4921476f08B0d; // USD1
    } else if (block.chainid == 4663) {
      impl = 0x274Cf42caf813537A81708E5a26B7c5760eDB517;
      timelock = 0x28C7783e9F1DD7ec9ccb1939a78D0F3c3785DB41; // TimeLock_Admin_RH
      marketFactory = 0x40c34AceCFc302a1dC3C3592eCEA52e17A0818Fe;
      lista = 0x000000000000000000000000000000000000dEaD; // no LISTA on Robinhood; non-zero placeholder
      tokens = new address[](2);
      tokens[0] = 0x5fc5360D0400a0Fd4f2af552ADD042D716F1d168; // USDG
      tokens[1] = 0x0Bd7D308f8E1639FAb988df18A8011f41EAcAD73; // WETH
    } else {
      revert("unsupported chain");
    }
    require(impl.code.length > 0, "impl has no code");
    require(timelock.code.length > 0, "timelock has no code");
    require(marketFactory.code.length > 0, "marketFactory has no code");

    vm.startBroadcast(pk);

    ProxyAdmin proxyAdmin = new ProxyAdmin();
    TransparentUpgradeableProxy proxy = new TransparentUpgradeableProxy(
      impl,
      address(proxyAdmin), // OZ v4: must be a ProxyAdmin contract, never the TimeLock or Safe itself
      abi.encodeCall(
        ListaRevenueDistributor.initialize,
        (deployer, MANAGER_SAFE, lista, address(0), address(0), address(0), uint128(7e17))
      )
    );

    ListaRevenueDistributor d = ListaRevenueDistributor(address(proxy));
    d.addTokensToWhitelist(tokens);
    d.grantRole(d.EMERGENCY_WITHDRAWER(), MANAGER_SAFE);
    d.grantRole(d.DEFAULT_ADMIN_ROLE(), MANAGER_SAFE);
    // MarketFactory whitelists the loan token of each new market
    d.grantRole(d.DEFAULT_ADMIN_ROLE(), marketFactory);
    d.renounceRole(d.DEFAULT_ADMIN_ROLE(), deployer);
    proxyAdmin.transferOwnership(timelock);

    vm.stopBroadcast();

    require(address(uint160(uint256(vm.load(address(proxy), ADMIN_SLOT)))) == address(proxyAdmin), "admin slot");
    require(address(uint160(uint256(vm.load(address(proxy), IMPL_SLOT)))) == impl, "impl slot");
    require(proxyAdmin.owner() == timelock, "ProxyAdmin owner");
    require(proxyAdmin.getProxyImplementation(ITransparentUpgradeableProxy(address(proxy))) == impl, "impl via admin");
    require(!d.hasRole(d.DEFAULT_ADMIN_ROLE(), deployer), "deployer still admin");
    require(d.hasRole(d.DEFAULT_ADMIN_ROLE(), MANAGER_SAFE), "safe not admin");
    require(d.hasRole(d.DEFAULT_ADMIN_ROLE(), marketFactory), "marketFactory not admin");
    require(d.hasRole(d.MANAGER(), MANAGER_SAFE), "safe not manager");
    require(d.hasRole(d.EMERGENCY_WITHDRAWER(), MANAGER_SAFE), "safe not withdrawer");

    console.log("ProxyAdmin:", address(proxyAdmin));
    console.log("ListaRevenueDistributor proxy:", address(proxy));
  }
}
