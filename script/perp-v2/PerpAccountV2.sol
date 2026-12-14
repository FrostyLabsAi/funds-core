// SPDX-License-Identifier: GPL-3.0
pragma solidity 0.8.24;

import {VerantaPerpPositionV2Factory} from '../../src/positions/VerantaPerpPositionV2Factory.sol';
import {BaseMainnet} from '../release/BaseMainnet.sol';
import {Release} from '../release/Release.sol';

/// @title PerpAccountV2
/// @notice Adds the perp account V2 to the release (spec docs/superpowers/specs/2026-12-14-perp-account-v2-design.md §5): a
///         factory over the release's OWN perp config, so the fund still knows a V2 account as a perp account
///         (ComptrollerLib.closesNothing reads perpConfig()), registered under its own position type. Type 6 and the
///         accounts it opened are left as they are. Run by the FundFactory's owner.
library PerpAccountV2 {
	error TypeTaken(uint256 typeId, address typeFactory);

	/// @dev Refuses a type that is already registered: registerPositionType overwrites, and a fund would then open
	///      another kind of account under a number the terminal and the keeper read as this one.
	function deploy(Release.Deployed memory d) internal returns (VerantaPerpPositionV2Factory perpV2Factory) {
		address taken = d.factory.positionTypeFactories(BaseMainnet.VERANTA_PERP_V2_TYPE);
		if (taken != address(0)) revert TypeTaken(BaseMainnet.VERANTA_PERP_V2_TYPE, taken);
		perpV2Factory = new VerantaPerpPositionV2Factory(d.perpConfig);
		d.factory.registerPositionType(BaseMainnet.VERANTA_PERP_V2_TYPE, address(perpV2Factory));
	}
}
