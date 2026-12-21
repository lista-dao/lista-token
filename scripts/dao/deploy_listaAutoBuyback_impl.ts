import { deployDirect } from "../tasks";
import hre from "hardhat";

async function main() {
  const listaToken = process.env.LISTA_TOKEN;
  if (!listaToken) throw new Error("LISTA_TOKEN is not set");
  await deployDirect(hre, "ListaAutoBuyback", listaToken);
}

main()
  .then(() => process.exit(0))
  .catch((error) => {
    console.error(error);
    process.exit(1);
  });
