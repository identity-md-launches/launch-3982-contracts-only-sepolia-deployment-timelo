// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {Test} from "forge-std/Test.sol";
import {TimeLockMerkleDropH10} from "../../src/TimeLockMerkleDropH10.sol";

/// @notice Runs the real `TimeLockMerkleDropH10` runtime against a tree whose proofs we know.
/// @dev No proofs for the production root were supplied. Rather than test a look-alike contract, this
///      deploys the production contract and replaces only the 32 root bytes in its runtime. The hour,
///      window, owner, storage and every instruction are the ones that ship.
abstract contract DropFixture is Test {
    // Written out from the brief, not read from the contract under test.
    uint64 internal constant UNLOCK_AT = 1798686000;
    uint64 internal constant EXPIRES_AT = 1798772400;
    bytes32 internal constant PRODUCTION_ROOT = 0xf4ebe276429b348f4b2eb4e5d3b7d809c5155843057b693f377181bce875988e;

    /// @dev Seven entries, so the tree is unbalanced and proofs differ in length. The indices sit on
    ///      both sides of the bitmap's word boundary and at the far end of uint256.
    uint256 internal constant ENTRIES = 7;

    uint256[] internal indices;
    address[] internal accounts;
    bytes32[] internal leaves;
    bytes32 internal testRoot;

    function _buildTree() internal {
        indices = [uint256(0), 1, 7, 255, 256, 257, type(uint256).max];
        for (uint256 i; i < ENTRIES; ++i) {
            accounts.push(makeAddr(string.concat("claimant", vm.toString(i))));
            leaves.push(_leaf(indices[i], accounts[i]));
        }
        (testRoot,) = _climb(0);
    }

    function _deployWithTestRoot() internal returns (TimeLockMerkleDropH10 drop) {
        drop = new TimeLockMerkleDropH10();
        bytes memory code = address(drop).code;
        bytes32 to = testRoot;
        uint256 replaced;
        for (uint256 i; i + 32 <= code.length; ++i) {
            bytes32 word;
            assembly ("memory-safe") {
                word := mload(add(add(code, 32), i))
            }
            if (word == PRODUCTION_ROOT) {
                assembly ("memory-safe") {
                    mstore(add(add(code, 32), i), to)
                }
                ++replaced;
            }
        }
        require(replaced != 0, "fixture: production root not found in runtime");
        vm.etch(address(drop), code);
        require(drop.MERKLE_ROOT() == to, "fixture: root not replaced");
    }

    function _proof(uint256 entry) internal view returns (bytes32[] memory proof) {
        (, proof) = _climb(entry);
    }

    /// @dev Sorted-pair tree; an odd node is carried up unchanged.
    function _climb(uint256 position) private view returns (bytes32 root, bytes32[] memory proof) {
        bytes32[] memory level = leaves;
        bytes32[] memory path = new bytes32[](8);
        uint256 used;
        uint256 width = level.length;
        while (width > 1) {
            if (position ^ 1 < width) path[used++] = level[position ^ 1];
            uint256 next;
            for (uint256 i; i < width; i += 2) {
                level[next++] = i + 1 < width ? _pair(level[i], level[i + 1]) : level[i];
            }
            width = next;
            position /= 2;
        }
        root = level[0];
        proof = new bytes32[](used);
        for (uint256 i; i < used; ++i) {
            proof[i] = path[i];
        }
    }

    /// @dev OpenZeppelin's StandardMerkleTree leaf of (uint256 index, address account).
    function _leaf(uint256 index, address account) internal pure returns (bytes32) {
        return keccak256(bytes.concat(keccak256(abi.encode(index, account))));
    }

    function _pair(bytes32 a, bytes32 b) internal pure returns (bytes32) {
        return a < b ? keccak256(abi.encodePacked(a, b)) : keccak256(abi.encodePacked(b, a));
    }
}
