import hre from "hardhat";

async function main() {
  const signers = await hre.ethers.getSigners();
  const deployer = signers[0].address;
  console.log("admin: ", deployer);
  let bot, receiver, router;

  if (hre.network.name === "bsc") {
    bot = '0x44CA74923aA2036697a3fA7463CD0BA68AB7F677';
    receiver = '0x8d388136d578dCD791D081c6042284CED6d9B0c6';
    router = '0x111111125421cA6dc452d289314280a0f8842A65';
  } else if (hre.network.name === "bscTestnet") {
    bot = '0xeA71Ec772B5dd5aF1D15E31341d6705f9CB86232';
    receiver = '0xeA71Ec772B5dd5aF1D15E31341d6705f9CB86232';
    router = '0x111111125421cA6dc452d289314280a0f8842A65';
  } else if (hre.network.name === "bscLocal") {
    bot = '0xeA71Ec772B5dd5aF1D15E31341d6705f9CB86232';
    receiver = '0xeA71Ec772B5dd5aF1D15E31341d6705f9CB86232';
    router = '0x111111125421cA6dc452d289314280a0f8842A65';
  }

  // listaToken is an immutable set in the implementation constructor
  const listaToken = process.env.LISTA_TOKEN;
  if (!listaToken) throw new Error("LISTA_TOKEN is not set");

  const Contract = await hre.ethers.getContractFactory("ListaAutoBuyback");
  const contract = await hre.upgrades.deployProxy(
    Contract,
    [deployer, bot, receiver, router],
    { constructorArgs: [listaToken] }
  );
  await contract.waitForDeployment();
  const proxyAddress = await contract.getAddress();
  console.log("Proxy ListaAutoBuyback deployed to:", proxyAddress);
  console.log(
    "Impl ListaAutoBuyback deployed to:",
    await hre.upgrades.erc1967.getImplementationAddress(proxyAddress)
  );
}

main()
  .then(() => process.exit(0))
  .catch((error) => {
    console.error(error);
    process.exit(1);
  });
