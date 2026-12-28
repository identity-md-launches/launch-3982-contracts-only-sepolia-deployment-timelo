// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {Script} from "forge-std/Script.sol";
import {TimeLockMerkleDropH10} from "../src/TimeLockMerkleDropH10.sol";

/// @notice Reviewable deployment recipe. The IMD launch deploys from the built bytecode through its
///         factory; this script exists for local rehearsal (`forge script script/Deploy.s.sol`).
contract DeployTimeLockMerkleDropH10 is Script {
    function deploy() public returns (TimeLockMerkleDropH10 drop) {
        drop = new TimeLockMerkleDropH10();
    }

    function run() external returns (TimeLockMerkleDropH10 drop) {
        vm.startBroadcast();
        drop = deploy();
        vm.stopBroadcast();
    }
}
