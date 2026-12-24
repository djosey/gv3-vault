import { expect } from "chai";
import pkg from "hardhat";
import { deployVaultBeaconStack } from "../scripts/lib/deployVaultBeacon.ts";
import { getVaultImplementationFactory } from "../scripts/lib/deployVaultLibraries.ts";
import { defaultVaultParams } from "../scripts/test-helpers.ts";

const { ethers } = pkg;

describe("Vault custody mode", () => {
  it("deposits and redeems with no EpochController or RewardsPool", async () => {
    const [deployer, user] = await ethers.getSigners();

    const MockERC20 = await ethers.getContractFactory("MockERC20");
    const token = await MockERC20.deploy("GV3 Test Token", "GV3T");
    await token.waitForDeployment();

    const MockCustodyFactory = await ethers.getContractFactory("MockCustodyFactory");
    const factory = await MockCustodyFactory.deploy(deployer.address);
    await factory.waitForDeployment();

    const { vaultBeaconAddress, vaultSleeveModuleAddress, vaultLogicAddress, vaultSleeveLogicAddress } =
      await deployVaultBeaconStack(deployer.address);

    const vaultParams = defaultVaultParams({ minDeposit: ethers.parseEther("1") });
    const vaultIface = (await getVaultImplementationFactory(vaultLogicAddress, vaultSleeveLogicAddress)).interface;
    const initData = vaultIface.encodeFunctionData("initialize", [
      await token.getAddress(),
      ethers.ZeroAddress,
      ethers.ZeroAddress,
      vaultParams,
      "Custody Vault",
      "CUST",
      1n,
      await factory.getAddress(),
    ]);

    const BeaconProxy = await ethers.getContractFactory("BeaconProxy");
    const proxy = await BeaconProxy.deploy(vaultBeaconAddress, initData);
    await proxy.waitForDeployment();

    const vault = await ethers.getContractAt("Vault", await proxy.getAddress());
    await factory.bindSleeve(await vault.getAddress(), vaultSleeveModuleAddress);

    const depositAmount = ethers.parseEther("100");
    await token.mint(user.address, depositAmount);
    await token.connect(user).approve(await vault.getAddress(), depositAmount);
    await vault.connect(user).deposit(depositAmount, user.address);

    const shares = await vault.balanceOf(user.address);
    expect(shares).to.be.gt(0n);
    expect(await vault.maxRedeem(user.address)).to.equal(shares);

    const assetsBefore = await token.balanceOf(user.address);
    await vault.connect(user).redeem(shares, user.address, user.address);
    expect(await vault.balanceOf(user.address)).to.equal(0n);
    expect(await token.balanceOf(user.address)).to.equal(assetsBefore + depositAmount);
  });
});
