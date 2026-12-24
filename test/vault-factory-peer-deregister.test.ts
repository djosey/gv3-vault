import { expect } from "chai";
import pkg from "hardhat";
import { deployVaultFactoryWithBeacon } from "../scripts/lib/deployVaultBeacon.ts";
import { defaultVaultParams, wireFactoryFeeDefaults } from "../scripts/test-helpers.ts";

const { ethers } = pkg;

async function deployPeerRegistryFixture() {
  const [deployer, stranger] = await ethers.getSigners();

  const MockERC20 = await ethers.getContractFactory("MockERC20");
  const token = await MockERC20.deploy("GV3 Test Token", "GV3T");
  await token.waitForDeployment();

  const UniverseRegistry = await ethers.getContractFactory("UniverseRegistry");
  const registry = await UniverseRegistry.deploy();
  await registry.waitForDeployment();
  const registryAddress = await registry.getAddress();

  const EpochController = await ethers.getContractFactory("EpochController");
  const homeController = await EpochController.deploy();
  await homeController.waitForDeployment();
  const peerController = await EpochController.deploy();
  await peerController.waitForDeployment();

  const RewardsPool = await ethers.getContractFactory("RewardsPool");
  const homePool = await RewardsPool.deploy(await token.getAddress(), await homeController.getAddress());
  await homePool.waitForDeployment();
  const peerPool = await RewardsPool.deploy(await token.getAddress(), await peerController.getAddress());
  await peerPool.waitForDeployment();

  const { vaultFactory: homeFactory } = await deployVaultFactoryWithBeacon(
    await homeController.getAddress(),
    await homePool.getAddress(),
    deployer.address,
    registryAddress,
  );
  const { vaultFactory: peerFactory } = await deployVaultFactoryWithBeacon(
    await peerController.getAddress(),
    await peerPool.getAddress(),
    deployer.address,
    registryAddress,
  );

  await wireFactoryFeeDefaults(homeFactory, deployer.address);
  await wireFactoryFeeDefaults(peerFactory, deployer.address);
  await homeController.setAuthorizedFactory(await homeFactory.getAddress());
  await peerController.setAuthorizedFactory(await peerFactory.getAddress());
  await registry.registerFactory(await homeFactory.getAddress(), true);
  await registry.registerFactory(await peerFactory.getAddress(), true);

  await registry.addUniverse(
    "peer",
    await peerController.getAddress(),
    await peerPool.getAddress(),
    await peerFactory.getAddress(),
    "packages/npm-oracle",
  );

  await (
    await homeFactory.createVault(
      await token.getAddress(),
      defaultVaultParams({ minDeposit: ethers.parseEther("1") }),
      "Peer Deregister Vault",
      "packages/npm-oracle",
      "",
    )
  ).wait();

  const vaultAddress = await homeFactory.vaults(0n);
  await homeFactory.approveVault(vaultAddress);

  return {
    deployer,
    stranger,
    homeController,
    peerController,
    homeFactory,
    peerFactory,
    registry,
    vaultAddress,
  };
}

describe("VaultFactory peer deregister symmetry", () => {
  it("deregisters on peer epoch controllers when the home factory removes a vault", async () => {
    const { homeController, peerController, homeFactory, vaultAddress } = await deployPeerRegistryFixture();

    expect(await homeController.isRegistered(vaultAddress)).to.equal(true);
    expect(await peerController.isRegistered(vaultAddress)).to.equal(true);

    await homeFactory.removeVault(vaultAddress);

    expect(await homeFactory.vaultStatus(vaultAddress)).to.equal(2);
    expect(await homeController.isRegistered(vaultAddress)).to.equal(false);
    expect(await peerController.isRegistered(vaultAddress)).to.equal(false);
  });

  it("reverts deregisterExternalVault when caller is not owner or authorized factory", async () => {
    const { stranger, peerFactory, vaultAddress } = await deployPeerRegistryFixture();

    await expect(peerFactory.connect(stranger).deregisterExternalVault(vaultAddress)).to.be.revertedWithCustomError(
      peerFactory,
      "NotAuthorized",
    );
  });

  it("no-ops deregisterExternalVault when the vault is not registered on the peer stack", async () => {
    const { peerFactory, peerController } = await deployPeerRegistryFixture();
    const unregistered = ethers.Wallet.createRandom().address;

    expect(await peerController.isRegistered(unregistered)).to.equal(false);
    await expect(peerFactory.deregisterExternalVault(unregistered)).to.not.be.reverted;
  });

  it("is idempotent when peer deregisterExternalVault is called twice", async () => {
    const { peerFactory, peerController, vaultAddress } = await deployPeerRegistryFixture();

    await peerFactory.deregisterExternalVault(vaultAddress);
    expect(await peerController.isRegistered(vaultAddress)).to.equal(false);
    await expect(peerFactory.deregisterExternalVault(vaultAddress)).to.not.be.reverted;
  });

  it("lets an authorized home factory call peer deregisterExternalVault directly", async () => {
    const { homeFactory, peerFactory, peerController, vaultAddress } = await deployPeerRegistryFixture();
    const homeFactoryAddress = await homeFactory.getAddress();

    await ethers.provider.send("hardhat_impersonateAccount", [homeFactoryAddress]);
    await ethers.provider.send("hardhat_setBalance", [
      homeFactoryAddress,
      ethers.toQuantity(ethers.parseEther("1")),
    ]);
    const factorySigner = await ethers.getSigner(homeFactoryAddress);
    await peerFactory.connect(factorySigner).deregisterExternalVault(vaultAddress);
    await ethers.provider.send("hardhat_stopImpersonatingAccount", [homeFactoryAddress]);

    expect(await peerController.isRegistered(vaultAddress)).to.equal(false);
  });

  it("skips peer deregister when the universe entry is disabled (manual cleanup required)", async () => {
    const { homeController, peerController, homeFactory, registry, vaultAddress } = await deployPeerRegistryFixture();

    await registry.setUniverseEnabled("peer", false);

    await homeFactory.removeVault(vaultAddress);

    expect(await homeController.isRegistered(vaultAddress)).to.equal(false);
    expect(await peerController.isRegistered(vaultAddress)).to.equal(true);
  });
});