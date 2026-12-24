import pkg from "hardhat";
const { ethers } = pkg;

/** Deploy VaultFeeLogic + VaultLogic + VaultSleeveLogic (linked) required before Vault implementation. */
export async function deployVaultLogicLibrary() {
  const VaultFeeLogic = await ethers.getContractFactory("VaultFeeLogic");
  const vaultFeeLogic = await VaultFeeLogic.deploy();
  await vaultFeeLogic.waitForDeployment();
  const vaultFeeLogicAddress = await vaultFeeLogic.getAddress();

  const VaultLogic = await ethers.getContractFactory("VaultLogic", {
    libraries: {
      VaultFeeLogic: vaultFeeLogicAddress,
    },
  });
  const vaultLogic = await VaultLogic.deploy();
  await vaultLogic.waitForDeployment();
  const vaultLogicAddress = await vaultLogic.getAddress();

  const VaultSleeveLogic = await ethers.getContractFactory("VaultSleeveLogic", {
    libraries: {
      VaultLogic: vaultLogicAddress,
      VaultFeeLogic: vaultFeeLogicAddress,
    },
  });
  const vaultSleeveLogic = await VaultSleeveLogic.deploy();
  await vaultSleeveLogic.waitForDeployment();
  const vaultSleeveLogicAddress = await vaultSleeveLogic.getAddress();

  return {
    vaultFeeLogic,
    vaultFeeLogicAddress,
    vaultLogic,
    vaultLogicAddress,
    vaultSleeveLogic,
    vaultSleeveLogicAddress,
  };
}

export async function getVaultSleeveModuleFactory(
  vaultLogicAddress: string,
  vaultSleeveLogicAddress: string,
  vaultFeeLogicAddress: string,
) {
  return ethers.getContractFactory("VaultSleeveModule", {
    libraries: {
      VaultLogic: vaultLogicAddress,
      VaultSleeveLogic: vaultSleeveLogicAddress,
      VaultFeeLogic: vaultFeeLogicAddress,
    },
  });
}

export async function getVaultImplementationFactory(vaultLogicAddress: string, vaultSleeveLogicAddress: string) {
  return ethers.getContractFactory("Vault", {
    libraries: {
      VaultLogic: vaultLogicAddress,
      VaultSleeveLogic: vaultSleeveLogicAddress,
    },
  });
}