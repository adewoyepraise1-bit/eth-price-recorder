import { publicClient, teeRegistryAbi, TEE_SERVICE_REGISTRY, HTTP_CALL_CAPABILITY } from './chain.js';

/** List HTTP-capable TEE executors registered on Ritual Chain. */
async function main() {
  const services = (await publicClient.readContract({
    address: TEE_SERVICE_REGISTRY,
    abi: teeRegistryAbi,
    functionName: 'getServicesByCapability',
    args: [HTTP_CALL_CAPABILITY, true],
  })) as ReadonlyArray<{
    node: { teeAddress: `0x${string}`; capability: number };
    isValid: boolean;
  }>;

  const valid = services.filter((s) => s.isValid);
  console.log(`HTTP executors: ${services.length} total, ${valid.length} valid\n`);
  valid.slice(0, 10).forEach((s, i) => {
    console.log(`  [${i}] teeAddress=${s.node.teeAddress}`);
  });
  if (valid.length === 0) {
    console.error('\nNo valid HTTP executors — the agent cannot fetch prices right now.');
    process.exit(1);
  }
  console.log(`\nThe first valid executor will be used by \`npm run setup\`.`);
}

main().catch((e) => {
  console.error(e);
  process.exit(1);
});
