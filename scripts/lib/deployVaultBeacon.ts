import pkg from "hardhat";
const { ethers } = pkg;
import {
  deployVaultLogicLibrary,
  getVaultImplementationFactory,
  getVaultSleeveModuleFactory,
} from "./deployVaultLibraries.ts";

export async function deployVaultBeaconStack(beaconOwner?: string) {
  const [deployer] = await ethers.getSigners();
  const owner = beaconOwner ?? deployer.address;

  const { vaultLogicAddress, vaultSleeveLogicAddress, vaultFeeLogicAddress } = await deployVaultLogicLibrary();
  const VaultSleeveModule = await getVaultSleeveModuleFactory(
    vaultLogicAddress,
    vaultSleeveLogicAddress,
    vaultFeeLogicAddress,
  );
  const vaultSleeveModule = await VaultSleeveModule.deploy();
  await vaultSleeveModule.waitForDeployment();
  const vaultSleeveModuleAddress = await vaultSleeveModule.getAddress();

  const VaultImpl = await getVaultImplementationFactory(vaultLogicAddress, vaultSleeveLogicAddress);
  const vaultImplementation = await VaultImpl.deploy();
  await vaultImplementation.waitForDeployment();
  const vaultImplementationAddress = await vaultImplementation.getAddress();

  const VaultBeacon = await ethers.getContractFactory("VaultBeacon");
  const vaultBeacon = await VaultBeacon.deploy(vaultImplementationAddress, owner);
  await vaultBeacon.waitForDeployment();
  const vaultBeaconAddress = await vaultBeacon.getAddress();

  return {
    vaultImplementation,
    vaultBeacon,
    vaultImplementationAddress,
    vaultBeaconAddress,
    vaultLogicAddress,
    vaultSleeveLogicAddress,
    vaultSleeveModuleAddress,
  };
}

export async function deployCustodyVaultFactoryWithBeacon(
  beaconOwner?: string,
  universeRegistryAddress?: string,
) {
  return deployVaultFactoryWithBeacon(
    ethers.ZeroAddress,
    ethers.ZeroAddress,
    beaconOwner,
    universeRegistryAddress,
  );
}

export async function deployVaultFactoryRegistryOpsLibrary() {
  const Lib = await ethers.getContractFactory("VaultFactoryRegistryOps");
  const lib = await Lib.deploy();
  await lib.waitForDeployment();
  return lib;
}

export async function getLinkedVaultFactoryFactory() {
  const lib = await deployVaultFactoryRegistryOpsLibrary();
  const libAddress = await lib.getAddress();
  const VaultFactory = await ethers.getContractFactory("VaultFactory", {
    libraries: {
      VaultFactoryRegistryOps: libAddress,
    },
  });
  return { VaultFactory, vaultFactoryRegistryOps: lib, vaultFactoryRegistryOpsAddress: libAddress };
}

export async function deployVaultFactoryWithBeacon(
  epochControllerAddress: string,
  rewardsPoolAddress: string,
  beaconOwner?: string,
  universeRegistryAddress?: string,
) {
  const {
    vaultBeacon,
    vaultBeaconAddress,
    vaultImplementationAddress,
    vaultLogicAddress,
    vaultSleeveLogicAddress,
    vaultSleeveModuleAddress,
  } = await deployVaultBeaconStack(beaconOwner);

  const gv3WiringId = ethers.keccak256(ethers.toUtf8Bytes("gv3"));
  const Gv3Wiring = await ethers.getContractFactory("Gv3VaultWiring");
  const gv3Wiring = await Gv3Wiring.deploy(gv3WiringId);
  await gv3Wiring.waitForDeployment();
  const gv3WiringAddress = await gv3Wiring.getAddress();

  const { VaultFactory } = await getLinkedVaultFactoryFactory();
  const vaultFactory = await VaultFactory.deploy(
    epochControllerAddress,
    rewardsPoolAddress,
    vaultBeaconAddress,
    gv3WiringAddress,
    vaultSleeveModuleAddress,
    universeRegistryAddress ?? ethers.ZeroAddress,
  );
  await vaultFactory.waitForDeployment();

  return {
    vaultFactory,
    vaultBeacon,
    gv3Wiring,
    vaultImplementationAddress,
    vaultBeaconAddress,
    gv3WiringAddress,
    vaultLogicAddress,
    vaultSleeveLogicAddress,
    vaultSleeveModuleAddress,
  };
}