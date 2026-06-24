// SPDX-License-Identifier: MIT
pragma solidity ^0.8.20;

import {Script, console} from "forge-std/Script.sol";
import {ETHPriceRecorder} from "../src/ETHPriceRecorder.sol";

/// @notice Deploys ETHPriceRecorder wired to the Ritual Scheduler system contract.
contract DeployScript is Script {
    address constant SCHEDULER = 0x56e776BAE2DD60664b69Bd5F865F1180ffB7D58B;

    function run() external {
        uint256 pk = vm.envUint("PRIVATE_KEY");

        vm.startBroadcast(pk);
        ETHPriceRecorder recorder = new ETHPriceRecorder(SCHEDULER);
        vm.stopBroadcast();

        console.log("ETHPriceRecorder deployed to:", address(recorder));
        console.log("Owner:", recorder.owner());
        console.log("Scheduler:", address(recorder.scheduler()));
    }
}
