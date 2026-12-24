import { expect } from "chai";
import pkg from "hardhat";
import { deployCustodyVaultFactoryWithBeacon } from "../scripts/lib/deployVaultBeacon.ts";
import { defaultVaultParams, wireFactoryFeeDefaults } from "../scripts/test-helpers.ts";

const { ethers } = pkg;

async function deployCustodyVault() {
  const [deployer, user] = await ethers.getSigners();

  const MockERC20 = await ethers.getContractFactory("MockERC20");
  const token = await MockERC20.deploy("GV3 Test Token", "GV3T");
  await token.waitForDeployment();

  const { vaultFactory } = await deployCustodyVaultFactoryWithBeacon(deployer.address);
  await wireFactoryFeeDefaults(vaultFactory, deployer.address);

  const params = defaultVaultParams({ minDeposit: ethers.parseEther("1") });
  await (await vaultFactory.createCustodyVault(
    await token.getAddress(),
    params,
    "Rescue Vault",
    "packages/npm-oracle",
    "",
  )).wait();

  const vaultAddress = await vaultFactory.vaults(0n);
  await vaultFactory.approveVault(vaultAddress);
  const vault = await ethers.getContractAt("Vault", vaultAddress);

  const depositAmount = ethers.parseEther("100");
  await token.mint(user.address, depositAmount);
  await token.connect(user).approve(vaultAddress, depositAmount);
  await vault.connect(user).deposit(depositAmount, user.address);

  return { deployer, user, token, vault, vaultAddress };
}

describe("Vault foreign token rescue", () => {
  it("lets the owner recover a foreign ERC-20 without touching the vault asset", async () => {
    const { deployer, token, vault, vaultAddress } = await deployCustodyVault();
    const MockERC20 = await ethers.getContractFactory("MockERC20");
    const foreign = await MockERC20.deploy("Foreign Token", "FRN");
    await foreign.waitForDeployment();

    const foreignAmount = ethers.parseEther("7");
    await foreign.mint(vaultAddress, foreignAmount);

    const assetBefore = await token.balanceOf(vaultAddress);
    const assetsBefore = await vault.totalAssets();
    const deployerForeignBefore = await foreign.balanceOf(deployer.address);

    await vault.connect(deployer).rescueToken(
      await foreign.getAddress(),
      deployer.address,
      foreignAmount,
    );

    expect(await foreign.balanceOf(deployer.address)).to.equal(deployerForeignBefore + foreignAmount);
    expect(await foreign.balanceOf(vaultAddress)).to.equal(0n);
    expect(await token.balanceOf(vaultAddress)).to.equal(assetBefore);
    expect(await vault.totalAssets()).to.equal(assetsBefore);
  });

  it("refuses to rescue the vault asset", async () => {
    const { deployer, token, vault, vaultAddress } = await deployCustodyVault();
    const assetBefore = await token.balanceOf(vaultAddress);
    const assetsBefore = await vault.totalAssets();

    await expect(
      vault.connect(deployer).rescueToken(await token.getAddress(), deployer.address, ethers.parseEther("1")),
    ).to.be.revertedWithCustomError(vault, "Vault__CannotRescueAsset");

    expect(await token.balanceOf(vaultAddress)).to.equal(assetBefore);
    expect(await vault.totalAssets()).to.equal(assetsBefore);
  });
});

