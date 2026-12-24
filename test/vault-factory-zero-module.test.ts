import { expect } from "chai";
import pkg from "hardhat";
import {
  deployCustodyVaultFactoryWithBeacon,
  deployVaultBeaconStack,
  getLinkedVaultFactoryFactory,
} from "../scripts/lib/deployVaultBeacon.ts";
import { defaultVaultParams, wireFactoryFeeDefaults } from "../scripts/test-helpers.ts";

const { ethers } = pkg;

describe("VaultFactory zero-module deploy", () => {
  it("deploys with zero controller and pool and creates an approved custody vault", async () => {
    const [deployer, user] = await ethers.getSigners();

    const MockERC20 = await ethers.getContractFactory("MockERC20");
    const token = await MockERC20.deploy("GV3 Test Token", "GV3T");
    await token.waitForDeployment();

    const { vaultFactory } = await deployCustodyVaultFactoryWithBeacon(deployer.address);
    await wireFactoryFeeDefaults(vaultFactory, deployer.address);

    expect(await vaultFactory.epochController()).to.equal(ethers.ZeroAddress);
    expect(await vaultFactory.rewardsPool()).to.equal(ethers.ZeroAddress);

    await (
      await vaultFactory.createCustodyVault(
        await token.getAddress(),
        defaultVaultParams({ minDeposit: ethers.parseEther("1") }),
        "Zero Module Vault",
        "packages/npm-oracle",
        "",
      )
    ).wait();

    const vaultAddress = await vaultFactory.vaults(0n);
    await vaultFactory.approveVault(vaultAddress);
    const vault = await ethers.getContractAt("Vault", vaultAddress);

    const depositAmount = ethers.parseEther("50");
    await token.mint(user.address, depositAmount);
    await token.connect(user).approve(vaultAddress, depositAmount);
    await vault.connect(user).deposit(depositAmount, user.address);
    const shares = await vault.balanceOf(user.address);
    await vault.connect(user).redeem(shares, user.address, user.address);
    expect(await token.balanceOf(user.address)).to.equal(depositAmount);
  });

  it("rejects a mixed controller/pool pair at construction", async () => {
    const [deployer] = await ethers.getSigners();
    const { vaultBeaconAddress, vaultSleeveModuleAddress } = await deployVaultBeaconStack(deployer.address);

    const gv3WiringId = ethers.keccak256(ethers.toUtf8Bytes("gv3"));
    const Gv3Wiring = await ethers.getContractFactory("Gv3VaultWiring");
    const gv3Wiring = await Gv3Wiring.deploy(gv3WiringId);
    await gv3Wiring.waitForDeployment();

    const EpochController = await ethers.getContractFactory("EpochController");
    const epochController = await EpochController.deploy();
    await epochController.waitForDeployment();

    const { VaultFactory } = await getLinkedVaultFactoryFactory();
    await expect(
      VaultFactory.deploy(
        await epochController.getAddress(),
        ethers.ZeroAddress,
        vaultBeaconAddress,
        await gv3Wiring.getAddress(),
        vaultSleeveModuleAddress,
        ethers.ZeroAddress,
      ),
    ).to.be.revertedWithCustomError(VaultFactory, "InvalidGv3Modules");
  });

  it("fails createVaultForUniverse and registerExternalVault until GV3 modules are attached", async () => {
    const [deployer, creator] = await ethers.getSigners();

    const MockERC20 = await ethers.getContractFactory("MockERC20");
    const token = await MockERC20.deploy("GV3 Test Token", "GV3T");
    await token.waitForDeployment();

    const { vaultFactory } = await deployCustodyVaultFactoryWithBeacon(deployer.address);
    await wireFactoryFeeDefaults(vaultFactory, deployer.address);

    const params = defaultVaultParams({ minDeposit: ethers.parseEther("1") });
    const tokenAddress = await token.getAddress();

    await expect(
      vaultFactory.connect(creator).createVaultForUniverse(
        tokenAddress,
        params,
        "Universe Vault",
        "packages/npm-oracle",
        "",
        "monthly",
      ),
    ).to.be.revertedWithCustomError(vaultFactory, "Gv3ModulesNotAttached");

    const probe = ethers.Wallet.createRandom().address;
    await expect(vaultFactory.registerExternalVault(probe)).to.be.revertedWithCustomError(
      vaultFactory,
      "Gv3ModulesNotAttached",
    );
  });

  it("fails integrated createVault until GV3 modules are attached", async () => {
    const [deployer, creator] = await ethers.getSigners();

    const MockERC20 = await ethers.getContractFactory("MockERC20");
    const token = await MockERC20.deploy("GV3 Test Token", "GV3T");
    await token.waitForDeployment();

    const EpochController = await ethers.getContractFactory("EpochController");
    const epochController = await EpochController.deploy();
    await epochController.waitForDeployment();

    const RewardsPool = await ethers.getContractFactory("RewardsPool");
    const rewardsPool = await RewardsPool.deploy(await token.getAddress(), await epochController.getAddress());
    await rewardsPool.waitForDeployment();

    const { vaultFactory } = await deployCustodyVaultFactoryWithBeacon(deployer.address);
    await wireFactoryFeeDefaults(vaultFactory, deployer.address);

    const params = defaultVaultParams({ minDeposit: ethers.parseEther("1") });
    await expect(
      vaultFactory.connect(creator).createVault(
        await token.getAddress(),
        params,
        "Integrated Vault",
        "packages/npm-oracle",
        "",
      ),
    ).to.be.revertedWithCustomError(vaultFactory, "Gv3ModulesNotAttached");

    await vaultFactory.attachGv3Modules(await epochController.getAddress(), await rewardsPool.getAddress());
    await epochController.setAuthorizedFactory(await vaultFactory.getAddress());

    await expect(
      vaultFactory.connect(creator).createVault(
        await token.getAddress(),
        params,
        "Integrated Vault",
        "packages/npm-oracle",
        "",
      ),
    ).to.not.be.reverted;
  });

  it("attaches GV3 modules only once", async () => {
    const [deployer] = await ethers.getSigners();

    const MockERC20 = await ethers.getContractFactory("MockERC20");
    const token = await MockERC20.deploy("GV3 Test Token", "GV3T");
    await token.waitForDeployment();

    const EpochController = await ethers.getContractFactory("EpochController");
    const epochController = await EpochController.deploy();
    await epochController.waitForDeployment();

    const RewardsPool = await ethers.getContractFactory("RewardsPool");
    const rewardsPool = await RewardsPool.deploy(await token.getAddress(), await epochController.getAddress());
    await rewardsPool.waitForDeployment();

    const { vaultFactory } = await deployCustodyVaultFactoryWithBeacon(deployer.address);

    await vaultFactory.attachGv3Modules(await epochController.getAddress(), await rewardsPool.getAddress());
    await expect(
      vaultFactory.attachGv3Modules(await epochController.getAddress(), await rewardsPool.getAddress()),
    ).to.be.revertedWithCustomError(vaultFactory, "Gv3ModulesAlreadyAttached");
    await expect(vaultFactory.attachGv3Modules(ethers.ZeroAddress, await rewardsPool.getAddress())).to.be.revertedWithCustomError(
      vaultFactory,
      "InvalidGv3Modules",
    );
  });

  it("fails closed on fee increases without a controller and allows bootstrap decreases", async () => {
    const [deployer] = await ethers.getSigners();
    const { vaultFactory } = await deployCustodyVaultFactoryWithBeacon(deployer.address);

    await expect(vaultFactory.scheduleInjectionFeeIncrease(0, 100)).to.be.revertedWithCustomError(
      vaultFactory,
      "FeeTimelockUnavailable",
    );

    await vaultFactory.setInjectionFeeLegs(50, 0, 500);
    expect(await vaultFactory.effectiveInjectionDaoBps()).to.equal(50);

    await vaultFactory.decreaseProtocolFee(0, 25);
    expect(await vaultFactory.effectiveInjectionDaoBps()).to.equal(25);
  });

  it("removes an approved custody vault without a home epoch controller", async () => {
    const [deployer] = await ethers.getSigners();

    const MockERC20 = await ethers.getContractFactory("MockERC20");
    const token = await MockERC20.deploy("GV3 Test Token", "GV3T");
    await token.waitForDeployment();

    const { vaultFactory } = await deployCustodyVaultFactoryWithBeacon(deployer.address);
    await wireFactoryFeeDefaults(vaultFactory, deployer.address);

    await (
      await vaultFactory.createCustodyVault(
        await token.getAddress(),
        defaultVaultParams({ minDeposit: ethers.parseEther("1") }),
        "Removable Custody Vault",
        "packages/npm-oracle",
        "",
      )
    ).wait();

    const vaultAddress = await vaultFactory.vaults(0n);
    await vaultFactory.approveVault(vaultAddress);
    await expect(vaultFactory.removeVault(vaultAddress)).to.not.be.reverted;
    expect(await vaultFactory.vaultStatus(vaultAddress)).to.equal(2);
  });
});