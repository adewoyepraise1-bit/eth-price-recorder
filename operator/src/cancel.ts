import {
  publicClient,
  getWalletClient,
  requireContractAddress,
  recorderAbi,
} from './chain.js';

/** Cancel the active recurring schedule. */
async function main() {
  const contract = requireContractAddress();
  const { walletClient } = getWalletClient();

  const activeId = (await publicClient.readContract({
    address: contract,
    abi: recorderAbi,
    functionName: 'activeScheduleId',
  })) as bigint;

  if (activeId === 0n) {
    console.log('No active schedule to cancel.');
    return;
  }

  const hash = await walletClient.writeContract({
    address: contract,
    abi: recorderAbi,
    functionName: 'cancelSchedule',
    args: [],
  });
  await publicClient.waitForTransactionReceipt({ hash });
  console.log(`Cancelled schedule ${activeId} (tx ${hash}).`);
}

main().catch((e) => {
  console.error(e.shortMessage || e.message || e);
  process.exit(1);
});
