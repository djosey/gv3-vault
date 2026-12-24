import { expect } from "chai";
import pkg from "hardhat";
import { deployCustodyVaultFactoryWithBeacon } from "../scripts/lib/deployVaultBeacon.ts";
import { defaultVaultParams, wireFactoryFeeDefaults } from "../scripts/test-helpers.ts";

const { ethers } = pkg;

async function deployFactoryVault() {
  const [deployer, user, newOwner] = await ethers.getSigners();

  const MockERC20 = await ethers.getContractFactory("MockERC20");
  const token = await MockERC20.deploy("GV3 Test Token", "GV3T");
  await token.waitForDeployment();

  const EpochController = await ethers.getContractFactory("EpochController");
  const epochController = await EpochController.deploy();
  await epochController.waitForDeployment();

  const RewardsPool = await ethers.getContractFactory("RewardsPool");
  const rewardsPool = await RewardsPool.deploy(await token.getAddress(), await epochController.getAddress());
  await rewardsPool.waitForDeployment();

  const UniverseRegistry = await ethers.getContractFactory("UniverseRegistry");
  const registry = await UniverseRegistry.deploy();
  await registry.waitForDeployment();

  const { vaultFactory } = await deployCustodyVaultFactoryWithBeacon(
    deployer.address,
    await registry.getAddress(),
  );
  await wireFactoryFeeDefaults(vaultFactory, deployer.address);
  await vaultFactory.attachGv3Modules(await epochController.getAddress(), await rewardsPool.getAddress());
  await epochController.setAuthorizedFactory(await vaultFactory.getAddress());
  await registry.registerFactory(await vaultFactory.getAddress(), true);

  await (await vaultFactory.createCustodyVault(
    await token.getAddress(),
    defaultVaultParams({ minDeposit: ethers.parseEther("1") }),
    "Owner Powers Vault",
    "packages/npm-oracle",
    "",
  )).wait();

  const vaultAddress = await vaultFactory.vaults(0n);
  await vaultFactory.approveVault(vaultAddress);
  const vault = await ethers.getContractAt("Vault", vaultAddress);

  return { deployer, user, newOwner, token, epochController, rewardsPool, registry, vaultFactory, vault, vaultAddress };
}

describe("Vault owner powers and factory wiring", () => {
  it("lets the factory owner transfer vault ownership", async () => {
    const { deployer, newOwner, vaultFactory, vault, vaultAddress } = await deployFactoryVault();

    expect(await vault.owner()).to.equal(deployer.address);
    await vaultFactory.transferVaultOwnership(vaultAddress, newOwner.address);
    expect(await vault.owner()).to.equal(newOwner.address);
  });

  it("refuses to reset the sleeve module after it is bound", async () => {
    const { vaultFactory, vault, vaultAddress } = await deployFactoryVault();
    const moduleAddress = await vaultFactory.vaultSleeveModule();

    const factoryAddress = await vaultFactory.getAddress();
    await ethers.provider.send("hardhat_impersonateAccount", [factoryAddress]);
    await ethers.provider.send("hardhat_setBalance", [
      factoryAddress,
      ethers.toQuantity(ethers.parseEther("1")),
    ]);
    const factorySigner = await ethers.getSigner(factoryAddress);
    const vaultFromFactory = await ethers.getContractAt("Vault", vaultAddress, factorySigner);

    await expect(vaultFromFactory.initSleeveModule(moduleAddress)).to.be.revertedWithCustomError(
      vault,
      "Vault__SleeveModuleAlreadySet",
    );
    await ethers.provider.send("hardhat_stopImpersonatingAccount", [factoryAddress]);
  });

  it("migrates a vault onto a registry universe sleeve", async () => {
    const { deployer, token, vaultFactory, registry, vault, vaultAddress } = await deployFactoryVault();

    const EpochController = await ethers.getContractFactory("EpochController");
    const foreignController = await EpochController.deploy();
    await foreignController.waitForDeployment();

    const RewardsPool = await ethers.getContractFactory("RewardsPool");
    const foreignPool = await RewardsPool.deploy(await token.getAddress(), await foreignController.getAddress());
    await foreignPool.waitForDeployment();

    await registry.addUniverse(
      "foreign",
      await foreignController.getAddress(),
      await foreignPool.getAddress(),
      await vaultFactory.getAddress(),
      "packages/npm-oracle",
    );

    await vaultFactory.connect(deployer).migrateVaultToUniverse(vaultAddress, "foreign");

    const wiringId = await vault.universeWiringId("foreign");
    const sleeve = await vault.universeSleeves(wiringId);
    expect(sleeve.epochController).to.equal(await foreignController.getAddress());
    expect(sleeve.rewardsPool).to.equal(await foreignPool.getAddress());
  });
});
