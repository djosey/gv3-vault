import "@nomicfoundation/hardhat-toolbox";

/** Standalone vault silo — compiles audit-scope contracts plus __integration__ fixtures for tests. */
/** @type {import('hardhat/config').HardhatUserConfig} */
const config = {
  solidity: {
    compilers: [
      {
        version: "0.8.24",
        settings: {
          optimizer: { enabled: true, runs: 200 },
          evmVersion: "cancun",
          viaIR: true,
        },
      },
    ],
    overrides: {
      "contracts/VaultFactory.sol": {
        version: "0.8.24",
        settings: {
          optimizer: { enabled: true, runs: 1 },
          evmVersion: "cancun",
          viaIR: true,
          metadata: { bytecodeHash: "none" },
        },
      },
      "contracts/Vault.sol": {
        version: "0.8.24",
        settings: {
          optimizer: {
            enabled: true,
            runs: 1,
            details: { yul: true, yulDetails: { stackAllocation: true } },
          },
          evmVersion: "cancun",
          viaIR: true,
          metadata: { bytecodeHash: "none" },
          debug: { revertStrings: "strip" },
        },
      },
      "contracts/libraries/VaultLogic.sol": {
        version: "0.8.24",
        settings: {
          optimizer: {
            enabled: true,
            runs: 1,
            details: { yul: true, yulDetails: { stackAllocation: true } },
          },
          evmVersion: "cancun",
          viaIR: true,
          metadata: { bytecodeHash: "none" },
          debug: { revertStrings: "strip" },
        },
      },
      "contracts/libraries/VaultFeeLogic.sol": {
        version: "0.8.24",
        settings: {
          optimizer: { enabled: true, runs: 1 },
          evmVersion: "cancun",
          viaIR: true,
          metadata: { bytecodeHash: "none" },
          debug: { revertStrings: "strip" },
        },
      },
      "contracts/libraries/VaultSleeveLogic.sol": {
        version: "0.8.24",
        settings: {
          optimizer: { enabled: true, runs: 1 },
          evmVersion: "cancun",
          viaIR: true,
          metadata: { bytecodeHash: "none" },
          debug: { revertStrings: "strip" },
        },
      },
      "contracts/VaultSleeveModule.sol": {
        version: "0.8.24",
        settings: {
          optimizer: {
            enabled: true,
            runs: 1,
            details: { yul: true, yulDetails: { stackAllocation: true } },
          },
          evmVersion: "cancun",
          viaIR: true,
          metadata: { bytecodeHash: "none" },
          debug: { revertStrings: "strip" },
        },
      },
    },
  },
  paths: {
    sources: "./contracts",
    tests: "./test",
    cache: "./cache",
    artifacts: "./artifacts",
  },
  networks: {
    hardhat: {
      allowUnlimitedContractSize: true,
    },
  },
};

export default config;