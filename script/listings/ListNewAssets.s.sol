// SPDX-License-Identifier: GPL-3.0
pragma solidity 0.8.24;

import {console2} from 'forge-std/Script.sol';
import {ReleaseSteps} from '../release/ReleaseSteps.sol';
import {Release} from '../release/Release.sol';
import {B20LocalStandIns} from '../release/B20LocalStandIn.sol';
import {NewListings} from './NewListings.sol';

/// @notice Lists new assets on the release (deployments/base-mainnet-release.json), from a list in deployments/
///         (listings-<date>.json): Coinbase stocks on a Chainlink feed, Coinbase stocks on Veranta's price, Veranta perp
///         markets, pool-priced tokens, and Coinbase stocks on their own pool's price with no liquidity rule
///         (`.b20PoolStocks`: grow each pool's history first with `.ops-scratch/list-new-assets.sh history`; a stock whose
///         pool isn't ready waits, and the rest of the list goes through). `vaults()` then lists every CLM vault of deployments/base-mainnet-clm-v2.json, and of
///         base-mainnet-clm-partner.json (Kaly's) when it is there, that the VI doesn't price yet (copy funds-yield's files
///         over them first). Both skip what is already listed, so either can
///         be run again.
///         Coinbase stock tokens are a Base precompile Foundry can't run: the local run puts a stand-in at each
///         (B20LocalStandIn) and the recorded calls run against the real tokens, so the broadcast skips forge's on-chain
///         simulation, as ListRelease does. The deployer sends one transaction at a time (--slow).
///         Check (nothing sent):
///           LISTINGS=deployments/listings-<date>.json forge script script/listings/ListNewAssets.s.sol --rpc-url base \
///             --sender <deployer>
///         Send: add --account frosty-main --broadcast --skip-simulation --gas-estimate-multiplier 200 --slow
///         Vaults: the same two commands with --sig 'vaults()'
contract ListNewAssets is ReleaseSteps {
	string public constant CLM_VAULTS_PATH = 'deployments/base-mainnet-clm-v2.json';
	/// @dev Kaly's vaults (funds-yield ClmPoolDeployerPartner, 2026-12-07): listed the same way, when the file is there.
	string public constant KALY_CLM_VAULTS_PATH = 'deployments/base-mainnet-clm-partner.json';

	function run() external {
		require(block.chainid == 8453, 'Base mainnet only');
		Release.Deployed memory d = _read(vm.readFile(RELEASE_PATH));
		string memory list = vm.readFile(vm.envString('LISTINGS'));
		B20LocalStandIns.standIn(_tokens(list, '.chainlinkStocks'));
		B20LocalStandIns.standIn(_tokens(list, '.verantaStocks'));
		B20LocalStandIns.standIn(_tokens(list, '.poolPriced'));
		B20LocalStandIns.standIn(_officialB20(list));

		vm.startBroadcast();
		_list(d, list);
		vm.stopBroadcast();
	}

	function vaults() external {
		require(block.chainid == 8453, 'Base mainnet only');
		Release.Deployed memory d = _read(vm.readFile(RELEASE_PATH));
		address[] memory all = _clmVaults();
		uint256 listed;
		vm.startBroadcast();
		for (uint256 i; i < all.length; ++i) {
			if (!NewListings.clmVault(d, all[i])) continue;
			console2.log('vault listed', all[i]);
			++listed;
		}
		vm.stopBroadcast();
		console2.log('vaults listed', listed, 'of', all.length);
	}

	/// @dev Every entry of the list, in the order a dependency needs: feeds first, pools last.
	function _list(Release.Deployed memory d, string memory list) internal {
		for (uint256 i; _has(list, '.chainlinkStocks', i); ++i) {
			string memory at = _at('.chainlinkStocks', i);
			bool listed = NewListings.chainlinkStock(
				d, vm.parseJsonAddress(list, string.concat(at, '.token')), vm.parseJsonAddress(list, string.concat(at, '.feed'))
			);
			_log(vm.parseJsonString(list, string.concat(at, '.symbol')), 'its Chainlink feed', listed);
		}
		for (uint256 i; _has(list, '.verantaStocks', i); ++i) {
			string memory at = _at('.verantaStocks', i);
			string memory symbol = vm.parseJsonString(list, string.concat(at, '.symbol'));
			bool listed = NewListings.verantaStock(
				d,
				vm.parseJsonAddress(list, string.concat(at, '.token')),
				vm.parseJsonUint(list, string.concat(at, '.pair')),
				symbol,
				vm.parseJsonUint(list, string.concat(at, '.referencePrice'))
			);
			_log(symbol, 'Veranta\'s price', listed);
		}
		for (uint256 i; _has(list, '.perpMarkets', i); ++i) {
			string memory at = _at('.perpMarkets', i);
			string memory base = vm.parseJsonString(list, string.concat(at, '.base'));
			uint256 pairIndex = vm.parseJsonUint(list, string.concat(at, '.pair'));
			console2.log(string.concat(base, ' perp: pair'), pairIndex, 'marker', NewListings.perpMarket(d, pairIndex, base));
		}
		for (uint256 i; _has(list, '.poolPriced', i); ++i) {
			string memory at = _at('.poolPriced', i);
			bool listed = NewListings.poolPriced(
				d, vm.parseJsonAddress(list, string.concat(at, '.token')), vm.parseJsonAddress(list, string.concat(at, '.pool'))
			);
			_log(vm.parseJsonString(list, string.concat(at, '.symbol')), 'its pool', listed);
		}
		for (uint256 i; _has(list, '.b20PoolStocks', i); ++i) {
			string memory at = _at('.b20PoolStocks', i);
			string memory symbol = vm.parseJsonString(list, string.concat(at, '.symbol'));
			address pool = vm.parseJsonAddress(list, string.concat(at, '.pool'));
			(bool listed, uint256 price) = NewListings.b20PoolStock(d, vm.parseJsonAddress(list, string.concat(at, '.token')), pool, symbol);
			if (price == 0) {
				(uint256 age, uint16 slots) = NewListings.history(pool);
				console2.log(string.concat(symbol, ': WAITING on its pool\'s history; seconds covered, slots reserved:'), age, slots);
				continue;
			}
			_log(symbol, 'its pool\'s price (no liquidity rule)', listed);
			// 18 decimals → cents, for the eye: this is the price the answer band is centred on
			console2.log('   pool price in USD cents', price / 1e16);
		}
	}

	/// @dev The `.b20PoolStocks` tokens, each an official Coinbase B20 token (the 0xef precompile marker) before any
	///      stand-in replaces its code: the no-rule pool price is for those alone.
	function _officialB20(string memory list) internal view returns (address[] memory tokens) {
		tokens = _tokens(list, '.b20PoolStocks');
		for (uint256 i; i < tokens.length; ++i) {
			require(B20LocalStandIns.isB20(tokens[i]), 'b20PoolStocks: not an official B20 token');
		}
	}

	/// @dev Every vault of the CLM record, which keys them by symbol.
	function _clmVaults() internal view returns (address[] memory all) {
		address[] memory frosty = _bookVaults(CLM_VAULTS_PATH);
		address[] memory kaly = vm.exists(KALY_CLM_VAULTS_PATH) ? _bookVaults(KALY_CLM_VAULTS_PATH) : new address[](0);
		all = new address[](frosty.length + kaly.length);
		for (uint256 i; i < frosty.length; ++i) all[i] = frosty[i];
		for (uint256 i; i < kaly.length; ++i) all[frosty.length + i] = kaly[i];
	}

	/// @dev A funds-yield book's vaults (`vaults` keyed by symbol).
	function _bookVaults(string memory path) internal view returns (address[] memory vaults) {
		string memory record = vm.readFile(path);
		string[] memory symbols = vm.parseJsonKeys(record, '.vaults');
		vaults = new address[](symbols.length);
		for (uint256 i; i < symbols.length; ++i) {
			vaults[i] = vm.parseJsonAddress(record, string.concat('.vaults["', symbols[i], '"].vault'));
		}
	}

	/// @dev A section's tokens. Read one entry at a time: a `[*]` path over a single entry parses as one value, not a list.
	function _tokens(string memory list, string memory section) internal view returns (address[] memory tokens) {
		uint256 count;
		while (_has(list, section, count)) ++count;
		tokens = new address[](count);
		for (uint256 i; i < count; ++i) {
			tokens[i] = vm.parseJsonAddress(list, string.concat(_at(section, i), '.token'));
		}
	}

	function _has(string memory list, string memory section, uint256 i) private view returns (bool) {
		return vm.keyExistsJson(list, _at(section, i));
	}

	function _at(string memory section, uint256 i) private pure returns (string memory) {
		return string.concat(section, '[', vm.toString(i), ']');
	}

	function _log(string memory symbol, string memory how, bool listed) private pure {
		console2.log(string.concat(symbol, listed ? ': listed on ' : ': already listed on ', how));
	}
}
