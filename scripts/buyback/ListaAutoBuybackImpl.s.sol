// SPDX-License-Identifier: MIT
pragma solidity ^0.8.20;

import "forge-std/Script.sol";
import "@openzeppelin/contracts/proxy/ERC1967/ERC1967Proxy.sol";

import { ListaAutoBuyback } from "../../contracts/dao/ListaAutoBuyback.sol";

contract ListaAutoBuybackImplScript is Script {
  function setUp() public {}

  // LISTA on BSC mainnet
  address constant LISTA = 0xFceB31A79F71AC9CBDCF853519c1b12D379EdC46;

  function run() public {
    uint256 deployerPrivateKey = vm.envUint("DEPLOYER_PRIVATE_KEY");

    vm.startBroadcast(deployerPrivateKey);
    ListaAutoBuyback buyback = new ListaAutoBuyback(LISTA);
    vm.stopBroadcast();
    console.log("Buyback implementation address: %s", address(buyback));
  }
}
