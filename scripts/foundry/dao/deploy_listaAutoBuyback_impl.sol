pragma solidity ^0.8.10;

import { Script, console } from "forge-std/Script.sol";
import { ERC1967Proxy } from "@openzeppelin/contracts/proxy/ERC1967/ERC1967Proxy.sol";
import { ListaAutoBuyback } from "../../../contracts/dao/ListaAutoBuyback.sol";

contract ListaAutoBuybackDeploy is Script {
    // LISTA on BSC mainnet
    address constant LISTA = 0xFceB31A79F71AC9CBDCF853519c1b12D379EdC46;

    function run() public {
        uint256 deployerPrivateKey = vm.envUint("PRIVATE_KEY");
        address deployer = vm.addr(deployerPrivateKey);
        console.log("Deployer: ", deployer);
        vm.startBroadcast(deployerPrivateKey);

        // Deploy implementation
        ListaAutoBuyback impl = new ListaAutoBuyback(LISTA);
        console.log("Implementation: ", address(impl));

        vm.stopBroadcast();
    }
}
