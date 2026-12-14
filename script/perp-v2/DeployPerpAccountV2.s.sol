// SPDX-License-Identifier: GPL-3.0
pragma solidity 0.8.24;

import {console2} from 'forge-std/Script.sol';
import {FundFactory} from '../../src/core/FundFactory.sol';
import {VerantaPerpPositionV2Factory} from '../../src/positions/VerantaPerpPositionV2Factory.sol';
import {BaseMainnet} from '../release/BaseMainnet.sol';
import {Release} from '../release/Release.sol';
import {ReleaseSteps} from '../release/ReleaseSteps.sol';
import {PerpAccountV2} from './PerpAccountV2.sol';

/// @notice Deploys the perp account V2's factory over the release's perp config and registers it as position type 8
///         (PerpAccountV2), then writes deployments/base-mainnet-perp-account-v2.json, which the terminal's sync reads
///         (frosty-terminal indexer/mainnet-deployments.ts, key perpV2Factory). Two transactions from the FundFactory's
///         owner. Nothing changes for a fund until its manager opens a V2 account.
///         Check (nothing sent):
///           forge script script/perp-v2/DeployPerpAccountV2.s.sol --rpc-url base --sender <deployer>
///         Send: add --account frosty-main --broadcast --slow
contract DeployPerpAccountV2 is ReleaseSteps {
	string public constant OUT_PATH = 'deployments/base-mainnet-perp-account-v2.json';

	function run() external {
		require(block.chainid == 8453, 'Base mainnet only');
		string memory release = vm.readFile(RELEASE_PATH);
		Release.Deployed memory d = _read(release);
		// _read loads what a listing needs; the fund factory, which holds the position types, is read here
		d.factory = FundFactory(vm.parseJsonAddress(release, '.factory'));

		vm.startBroadcast();
		VerantaPerpPositionV2Factory perpV2Factory = PerpAccountV2.deploy(d);
		vm.stopBroadcast();

		string memory k = 'perp-account-v2';
		vm.serializeUint(k, 'chainId', block.chainid);
		vm.serializeUint(k, 'startBlock', block.number);
		vm.serializeUint(k, 'perpV2TypeId', BaseMainnet.VERANTA_PERP_V2_TYPE);
		vm.serializeAddress(k, 'perpConfig', address(d.perpConfig));
		vm.writeJson(vm.serializeAddress(k, 'perpV2Factory', address(perpV2Factory)), OUT_PATH);
		console2.log('perp account V2 factory', address(perpV2Factory));
		console2.log('registered as position type', BaseMainnet.VERANTA_PERP_V2_TYPE);
	}
}
