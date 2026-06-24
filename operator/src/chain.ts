import { readFileSync } from 'node:fs';
import { fileURLToPath } from 'node:url';
import { dirname, resolve } from 'node:path';
import {
  createPublicClient,
  createWalletClient,
  defineChain,
  http,
  type Address,
  type Hex,
} from 'viem';
import { privateKeyToAccount } from 'viem/accounts';
import 'dotenv/config';

// ---------------------------------------------------------------------------
// Chain & clients
// ---------------------------------------------------------------------------

export const RITUAL_RPC_URL =
  process.env.RITUAL_RPC_URL || 'https://rpc.ritualfoundation.org';

export const ritualChain = defineChain({
  id: 1979,
  name: 'Ritual',
  nativeCurrency: { name: 'RITUAL', symbol: 'RITUAL', decimals: 18 },
  rpcUrls: { default: { http: [RITUAL_RPC_URL] } },
  blockExplorers: {
    default: { name: 'Ritual Explorer', url: 'https://explorer.ritualfoundation.org' },
  },
});

export const publicClient = createPublicClient({ chain: ritualChain, transport: http() });

/** Wallet client — requires PRIVATE_KEY. Throws a clear error if missing. */
export function getWalletClient() {
  const pk = process.env.PRIVATE_KEY as Hex | undefined;
  if (!pk || !/^0x[0-9a-fA-F]{64}$/.test(pk)) {
    throw new Error(
      'PRIVATE_KEY missing or malformed in .env (expected 0x + 64 hex chars). ' +
        'It must be the key for the deployer/owner wallet.',
    );
  }
  const account = privateKeyToAccount(pk);
  const walletClient = createWalletClient({ account, chain: ritualChain, transport: http() });
  return { account, walletClient };
}

// ---------------------------------------------------------------------------
// Addresses
// ---------------------------------------------------------------------------

export const SCHEDULER = '0x56e776BAE2DD60664b69Bd5F865F1180ffB7D58B' as const;
export const RITUAL_WALLET = '0x532F0dF0896F353d8C3DD8cc134e8129DA2a3948' as const;
export const TEE_SERVICE_REGISTRY = '0x9644e8562cE0Fe12b4deeC4163c064A8862Bf47F' as const;
export const HTTP_PRECOMPILE = '0x0000000000000000000000000000000000000801' as const;
export const HTTP_CALL_CAPABILITY = 0;

export const CONTRACT_ADDRESS = (process.env.CONTRACT_ADDRESS ?? '') as Address;

export function requireContractAddress(): Address {
  if (!/^0x[0-9a-fA-F]{40}$/.test(CONTRACT_ADDRESS)) {
    throw new Error(
      'CONTRACT_ADDRESS not set in .env. Deploy the contract first (see README), ' +
        'then put the deployed address in .env.',
    );
  }
  return CONTRACT_ADDRESS;
}

// ---------------------------------------------------------------------------
// ABIs
// ---------------------------------------------------------------------------

const __dirname = dirname(fileURLToPath(import.meta.url));

/** Load the compiled ETHPriceRecorder ABI from the Foundry artifact (single source of truth). */
function loadRecorderAbi() {
  const artifactPath = resolve(
    __dirname,
    '../../contracts/out/ETHPriceRecorder.sol/ETHPriceRecorder.json',
  );
  try {
    const json = JSON.parse(readFileSync(artifactPath, 'utf8'));
    return json.abi;
  } catch {
    throw new Error(
      `Could not read contract ABI at ${artifactPath}. ` +
        'Run `npm run build:contracts` (or `forge build` in ../contracts) first.',
    );
  }
}

export const recorderAbi = loadRecorderAbi();

export const ritualWalletAbi = [
  {
    inputs: [{ name: 'lockDuration', type: 'uint256' }],
    name: 'deposit',
    outputs: [],
    stateMutability: 'payable',
    type: 'function',
  },
  {
    inputs: [{ name: 'user', type: 'address' }],
    name: 'balanceOf',
    outputs: [{ type: 'uint256' }],
    stateMutability: 'view',
    type: 'function',
  },
] as const;

export const teeRegistryAbi = [
  {
    inputs: [
      { name: 'capability', type: 'uint8' },
      { name: 'checkValidity', type: 'bool' },
    ],
    name: 'getServicesByCapability',
    outputs: [
      {
        type: 'tuple[]',
        components: [
          {
            name: 'node',
            type: 'tuple',
            components: [
              { name: 'paymentAddress', type: 'address' },
              { name: 'teeAddress', type: 'address' },
              { name: 'teeType', type: 'uint8' },
              { name: 'publicKey', type: 'bytes' },
              { name: 'endpoint', type: 'string' },
              { name: 'certPubKeyHash', type: 'bytes32' },
              { name: 'capability', type: 'uint8' },
            ],
          },
          { name: 'isValid', type: 'bool' },
          { name: 'workloadId', type: 'bytes32' },
        ],
      },
    ],
    stateMutability: 'view',
    type: 'function',
  },
] as const;

// ---------------------------------------------------------------------------
// Shared helpers
// ---------------------------------------------------------------------------

/** Query the registry and return the first valid HTTP executor's teeAddress. */
export async function findHttpExecutor(): Promise<{ teeAddress: Address; publicKey: Hex }> {
  const services = (await publicClient.readContract({
    address: TEE_SERVICE_REGISTRY,
    abi: teeRegistryAbi,
    functionName: 'getServicesByCapability',
    args: [HTTP_CALL_CAPABILITY, true],
  })) as ReadonlyArray<{
    node: { teeAddress: Address; publicKey: Hex };
    isValid: boolean;
  }>;

  const valid = services.filter((s) => s.isValid);
  if (valid.length === 0) {
    throw new Error('No valid HTTP executors registered on this network.');
  }
  return { teeAddress: valid[0].node.teeAddress, publicKey: valid[0].node.publicKey };
}

/** Format an E8-scaled price as a human string, e.g. 345678000000 -> "3456.78". */
export function formatE8(priceE8: bigint): string {
  const whole = priceE8 / 100_000_000n;
  const frac = (priceE8 % 100_000_000n).toString().padStart(8, '0').replace(/0+$/, '');
  return frac.length ? `${whole}.${frac}` : `${whole}`;
}
