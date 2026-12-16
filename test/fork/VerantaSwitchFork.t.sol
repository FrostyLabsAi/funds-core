// SPDX-License-Identifier: GPL-3.0
pragma solidity 0.8.24;

import {Test} from 'forge-std/Test.sol';
import {IERC20Metadata} from '@openzeppelin/contracts/token/ERC20/extensions/IERC20Metadata.sol';
import {ListNewAssets} from '../../script/listings/ListNewAssets.s.sol';
import {NewListings} from '../../script/listings/NewListings.sol';
import {Release} from '../../script/release/Release.sol';
import {B20LocalStandIns} from '../../script/release/B20LocalStandIn.sol';
import {IVerantaPriceStore} from '../../src/interfaces/IVerantaPriceStore.sol';
import {IB20Multiplier} from '../../src/interfaces/external/IB20Multiplier.sol';
import {IFrostyClmVault, IFrostyClmStrategy} from '../../src/interfaces/external/IFrostyClm.sol';
import {B20VerantaPriceAdapter} from '../../src/pricing/B20VerantaPriceAdapter.sol';
import {VerantaPriceAdapter} from '../../src/pricing/VerantaPriceAdapter.sol';

/// @notice The 2026-12-15 listings (deployments/listings-2026-12-15.json) on the live release, at a block before they were
///         sent: ORCLc moves off the registrar's pool price onto Veranta's pair 242 (founder 2026-12-15, so a vault can
///         sit on its Aero pool), and pair 242 gets its perp market for the vault's hedge. ListNewAssets' own steps run as
///         the registrar's owner. Coinbase stock tokens are stand-ins holding the real decimals and multiplier.
///         Run: BASE_MAINNET_RPC=<archive url> forge test --match-path test/fork/VerantaSwitchFork.t.sol -vv
contract VerantaSwitchForkTest is Test, ListNewAssets {
	uint256 internal constant FORK_BLOCK = 70_930_000;
	string internal constant LIST_PATH = 'deployments/listings-2026-12-15.json';
	/// @dev The registrar's and the perp config's owner.
	address internal constant DEPLOYER = 0xaE51f2EfE70e57b994BE8F7f97C4dC824c51802a;
	address internal constant ORCLC = 0xb200000000000000000000347AFbA223D7B6b63C;
	address internal constant USDC = 0x833589fCD6eDb6E08f4c7C32D4f71b54bdA02913;
	/// @dev SNOWc, on its own pool through B20PoolPriceAdapter (listed 2026-11-26): pool-priced, but not by the registrar.
	address internal constant SNOWC = 0xB2000000000000000000004AcDC9A922FCfBCc7f;
	/// @dev NVDAc, on its Chainlink feed.
	address internal constant NVDAC = 0xb20000000000000000000078ee7ce2fE4908108C;
	uint256 internal constant ORCL_PAIR = 242;

	bool internal forked;
	Release.Deployed internal d;
	string internal list;

	function setUp() public {
		string memory rpc = vm.envOr('BASE_MAINNET_RPC', string(''));
		if (bytes(rpc).length == 0) return;
		vm.createSelectFork(rpc, vm.envOr('BASE_FORK_BLOCK', FORK_BLOCK));
		forked = true;
		d = _read(vm.readFile(RELEASE_PATH));
		list = vm.readFile(LIST_PATH);
		B20LocalStandIns.standIn(_tokens(list, '.verantaSwitches'));
	}

	/// @dev The script's listing steps as the owner sends them. External, so a test can expect its revert.
	function listAsOwner() external {
		vm.startPrank(DEPLOYER);
		_list(d, list);
		vm.stopPrank();
	}

	/// @dev One switch as the owner, for a token the list doesn't hold.
	function switchAsOwner(address token) external {
		vm.startPrank(DEPLOYER);
		NewListings.verantaSwitch(d, token, ORCL_PAIR, 'X', 100e8);
		vm.stopPrank();
	}

	function test_orcl_isRegistrarPoolPricedBeforeTheSwitch() public {
		if (!forked) return;
		(address aggregator,,,) = d.valueInterpreter.getAssetInfo(ORCLC);
		assertTrue(aggregator != address(0), 'priced');
		assertEq(d.registrar.poolPricedAdapter(ORCLC), aggregator, 'the registrar\'s own pool adapter');
		(int256 min, int256 max) = d.valueInterpreter.answerBounds(ORCLC);
		assertEq(min, 0, 'no band');
		assertEq(max, 0, 'no band');
	}

	function test_switch_pricesOrclFromVerantaTimesTheMultiplierInsideABand() public {
		if (!forked) return;
		this.listAsOwner();
		uint256 price = vm.parseJsonUint(list, '.verantaSwitches[0].referencePrice');
		uint256 answer = price * IB20Multiplier(ORCLC).multiplier() / 1e18;

		(address aggregator, uint32 heartbeat, uint8 assetDecimals, uint8 rateDecimals) = d.valueInterpreter.getAssetInfo(ORCLC);
		B20VerantaPriceAdapter adapter = B20VerantaPriceAdapter(aggregator);
		assertEq(adapter.token(), ORCLC);
		assertEq(adapter.pairIndex(), ORCL_PAIR);
		assertEq(address(adapter.store()), address(d.verantaStore), 'the release\'s store');
		assertEq(adapter.maxPushAge(), 120);
		assertEq(adapter.maxFeedAge(), 5 days);
		assertEq(heartbeat, 120);
		assertEq(assetDecimals, 8);
		assertEq(rateDecimals, 8);
		assertEq(d.registrar.poolPricedAdapter(ORCLC), address(0), 'no longer pool-priced');
		(int256 min, int256 max) = d.valueInterpreter.answerBounds(ORCLC);
		assertEq(min, int256(answer / 3), 'band floor');
		assertEq(max, int256(answer * 3), 'band ceiling');

		_store(ORCL_PAIR, price);
		assertEq(d.valueInterpreter.calcUsdRate(ORCLC), answer * 1e10, 'priced at Veranta x multiplier');
		_store(ORCL_PAIR, price * 4);
		vm.expectRevert();
		d.valueInterpreter.calcUsdRate(ORCLC);
	}

	/// @dev The reason for the switch: ClmVaultPriceFeed accepts a USDC-ORCLc vault only once ORCLc isn't registrar
	///      pool-priced. The vault and strategy are mocked to answer what a funds-yield v2 pair would; the feed's own
	///      checks run on the live release.
	function test_switch_letsTheVaultFeedAcceptAnOrclVault() public {
		if (!forked) return;
		address vault = _mockVault(USDC, ORCLC);
		assertFalse(d.clmFeed.isSupportedAsset(vault), 'refused while pool-priced');
		this.listAsOwner();
		assertTrue(d.clmFeed.isSupportedAsset(vault), 'accepted on Veranta\'s price');
	}

	function test_perpMarket_mapsPair242ToAMarkerOnVerantasPrice() public {
		if (!forked) return;
		assertEq(d.perpConfig.pairAsset(ORCL_PAIR), address(0), 'unmapped before');
		this.listAsOwner();
		address marker = d.perpConfig.pairAsset(ORCL_PAIR);
		assertEq(IERC20Metadata(marker).symbol(), 'vmORCL');
		assertEq(IERC20Metadata(marker).totalSupply(), 0);
		(address aggregator, uint32 heartbeat,,) = d.valueInterpreter.getAssetInfo(marker);
		VerantaPriceAdapter adapter = VerantaPriceAdapter(aggregator);
		assertEq(adapter.pairIndex(), ORCL_PAIR);
		assertEq(address(adapter.store()), address(d.verantaStore), 'the release\'s store');
		assertEq(adapter.maxPushAge(), 600);
		assertEq(heartbeat, 5 days);
		_store(ORCL_PAIR, 107_23750000);
		assertEq(d.valueInterpreter.calcUsdRate(marker), 107_23750000 * 1e10);
	}

	function test_secondRun_changesNothing() public {
		if (!forked) return;
		this.listAsOwner();
		(address aggregator,,,) = d.valueInterpreter.getAssetInfo(ORCLC);
		address marker = d.perpConfig.pairAsset(ORCL_PAIR);
		vm.recordLogs();
		this.listAsOwner();
		assertEq(vm.getRecordedLogs().length, 0, 'no call that changes anything');
		(address aggregatorAfter,,,) = d.valueInterpreter.getAssetInfo(ORCLC);
		assertEq(aggregatorAfter, aggregator);
		assertEq(d.perpConfig.pairAsset(ORCL_PAIR), marker);
	}

	/// @dev The switch replaces only the registrar's own pool adapter: a stock on a Chainlink feed stops the run.
	function test_switch_refusesAStockOnAnotherFeed() public {
		if (!forked) return;
		(address aggregator,,,) = d.valueInterpreter.getAssetInfo(NVDAC);
		vm.expectRevert(abi.encodeWithSelector(NewListings.PricedAnotherWay.selector, NVDAC, aggregator));
		this.switchAsOwner(NVDAC);
	}

	/// @dev Nor a stock on its own pool through B20PoolPriceAdapter, which the registrar doesn't call pool-priced.
	function test_switch_refusesAB20PoolStock() public {
		if (!forked) return;
		(address aggregator,,,) = d.valueInterpreter.getAssetInfo(SNOWC);
		assertTrue(aggregator != address(0), 'SNOWc is priced');
		assertEq(d.registrar.poolPricedAdapter(SNOWC), address(0), 'not by the registrar');
		vm.expectRevert();
		this.switchAsOwner(SNOWC);
	}

	/// @dev A vault share whose strategy answers the release feed's checks: made by the funds-yield strategy factory the
	///      feed serves, pointing back at the vault, over `token0` and `token1`.
	function _mockVault(address token0, address token1) private returns (address vault) {
		vault = makeAddr('vault');
		address strategy = makeAddr('strategy');
		vm.etch(vault, hex'00');
		vm.etch(strategy, hex'00');
		vm.mockCall(vault, abi.encodeCall(IFrostyClmVault.strategy, ()), abi.encode(strategy));
		vm.mockCall(strategy, abi.encodeCall(IFrostyClmStrategy.factory, ()), abi.encode(d.clmFeed.strategyFactory()));
		vm.mockCall(strategy, abi.encodeCall(IFrostyClmStrategy.vault, ()), abi.encode(vault));
		vm.mockCall(strategy, abi.encodeCall(IFrostyClmStrategy.lpToken0, ()), abi.encode(token0));
		vm.mockCall(strategy, abi.encodeCall(IFrostyClmStrategy.lpToken1, ()), abi.encode(token1));
	}

	/// @dev A price for the pair as the store answers it after a push in this block: confirmed and last traded now.
	function _store(uint256 pairIndex, uint256 price) private {
		uint64 nowUs = uint64(block.timestamp * 1e6);
		vm.mockCall(
			address(d.verantaStore),
			abi.encodeCall(IVerantaPriceStore.latest, (pairIndex)),
			abi.encode(int64(uint64(price)), int16(-8), nowUs)
		);
		vm.mockCall(address(d.verantaStore), abi.encodeCall(IVerantaPriceStore.feedUpdatedUs, (pairIndex)), abi.encode(nowUs));
	}
}
