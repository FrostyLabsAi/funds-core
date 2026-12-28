// SPDX-License-Identifier: GPL-3.0
pragma solidity 0.8.24;

import {SafeCast} from '@openzeppelin/contracts/utils/math/SafeCast.sol';
import {IERC20Metadata} from '@openzeppelin/contracts/token/ERC20/extensions/IERC20Metadata.sol';
import {IValueInterpreter} from '../../src/interfaces/IValueInterpreter.sol';
import {IConcentratedPool, ISlipstreamPool} from '../../src/interfaces/external/IConcentratedPool.sol';
import {ISlipstreamPoolFactory} from '../../src/interfaces/external/IPoolFactories.sol';
import {IValueInterpreterAdmin} from '../../src/interfaces/IValueInterpreterAdmin.sol';
import {AggregatorV3Interface} from '../../src/interfaces/AggregatorV3Interface.sol';
import {IB20Multiplier} from '../../src/interfaces/external/IB20Multiplier.sol';
import {VerantaPriceAdapter} from '../../src/pricing/VerantaPriceAdapter.sol';
import {B20VerantaPriceAdapter} from '../../src/pricing/B20VerantaPriceAdapter.sol';
import {B20PoolPriceAdapter} from '../../src/pricing/B20PoolPriceAdapter.sol';
import {PriceMarker} from '../../src/pricing/PriceMarker.sol';
import {Release} from '../release/Release.sol';

/// @title NewListings
/// @notice Lists assets on the release after its launch, each the way the release already lists that kind (the values
///         below are read off the live release: NVDAc, MUc and the WDC marker on 2026-11-19). Run by the registrar's
///         owner; every ValueInterpreter call goes through the registrar, which owns it.
/// @dev Every step skips what is already done, so a run that stopped half way can be run again. A step never
///      overwrites: an asset the VI already prices another way stops the run (`register` is open to anyone, so a
///      token can be pool-priced by someone else before its feed is listed here; the owner settles that by hand).
///      The exceptions are `verantaSwitch`, which replaces the registrar's own pool price and nothing else, and
///      `b20PoolSwitch`, which replaces the stock's own Veranta price and nothing else.
library NewListings {
	/// @dev A feed on a market that closes for the weekend: Chainlink's Coinbase stock feeds and Veranta's stock pairs.
	uint32 internal constant CLOSING_MARKET_HEARTBEAT = 5 days;
	/// @dev A Coinbase stock on Veranta's price: stored at most this long ago (B20VerantaPriceAdapter.maxPushAge and the
	///      VI heartbeat), because a v6 fund pays exits at it.
	uint32 internal constant STOCK_PUSH_AGE = 120;
	/// @dev A perp marker's stored price: the perp readers' 10 minutes.
	uint32 internal constant MARKER_PUSH_AGE = 600;
	/// @dev The answer band of a newly listed stock: a third to three times its price at listing.
	int256 internal constant BAND = 3;
	/// @dev A Coinbase stock on its own pool's price: the registrar's HEARTBEAT for a pool price, which is stamped at the read.
	uint32 internal constant POOL_HEARTBEAT = 1 hours;
	/// @dev The price history such a pool must have reserved before it is listed. A pool writes at most one observation
	///      a second, so over 1,800 slots can't be churned inside B20PoolPriceAdapter's 30-minute window; the registrar's
	///      450 can (7.5 minutes). Anyone may grow a pool's history (increaseObservationCardinalityNext, about 22k gas a
	///      slot): `.ops-scratch/list-new-assets.sh history` sends those as plain transactions, because a forge script
	///      loads every grown slot from the RPC first (five minutes for 1,100 slots, measured 2026-11-26).
	uint16 internal constant B20_HISTORY_SLOTS = 2000;

	error PricedAnotherWay(address asset, address aggregator);
	error NoPrice(address asset);
	error PairAlreadyMapped(uint256 pairIndex, address asset);
	error UnknownVenue(address factory);
	error NotCanonicalPool(address pool);
	error QuoteNotAllowed(address quote);
	error PoolReadFailed(address pool);

	/// @notice A Coinbase stock on its own Chainlink feed, with an answer band around the feed's current answer.
	function chainlinkStock(Release.Deployed memory d, address token, address feed) internal returns (bool listed) {
		(address aggregator,,,) = d.valueInterpreter.getAssetInfo(token);
		if (aggregator == address(0)) {
			_execute(d, abi.encodeCall(IValueInterpreterAdmin.addPrimitive, (token, feed, CLOSING_MARKET_HEARTBEAT)));
			listed = true;
		} else if (aggregator != feed) {
			revert PricedAnotherWay(token, aggregator);
		}
		(, int256 answer,,,) = AggregatorV3Interface(feed).latestRoundData();
		_band(d, token, answer);
	}

	/// @notice A Coinbase stock with no Chainlink feed, on Veranta's price for its pair times the token's multiplier.
	/// @param referencePrice the share's USD price now, 8 decimals (Veranta's feed): the band's centre, since the store
	///        holds no price for a pair nobody has traded yet.
	function verantaStock(Release.Deployed memory d, address token, uint256 pairIndex, string memory symbol, uint256 referencePrice)
		internal
		returns (bool listed)
	{
		(address aggregator,,,) = d.valueInterpreter.getAssetInfo(token);
		if (aggregator == address(0)) {
			B20VerantaPriceAdapter adapter = new B20VerantaPriceAdapter(
				d.verantaStore,
				pairIndex,
				token,
				STOCK_PUSH_AGE,
				CLOSING_MARKET_HEARTBEAT,
				string.concat(symbol, ' / USD (Veranta x multiplier)')
			);
			_execute(d, abi.encodeCall(IValueInterpreterAdmin.addPrimitive, (token, address(adapter), STOCK_PUSH_AGE)));
			listed = true;
		} else if (!_isStockAdapter(d, aggregator, token, pairIndex)) {
			revert PricedAnotherWay(token, aggregator);
		}
		_band(d, token, SafeCast.toInt256(referencePrice * IB20Multiplier(token).multiplier() / 1e18));
	}

	/// @notice A Coinbase stock the registrar prices from its own pool, moved onto Veranta's price for its pair, as
	///         verantaStock lists one (founder 2026-12-15, ORCLc: a vault on its pool). ClmVaultPriceFeed refuses a vault
	///         on a token the registrar calls pool-priced, and the registrar calls it that only while the VI still reads
	///         its own adapter (PoolPriceRegistrar._poolPricedAdapter), so the new feed clears it. Only the registrar's
	///         pool adapter is replaced: any other feed stops the run. A fund then treats the stock as Veranta-priced: none
	///         of the long-tail rules, a price stored within STOCK_PUSH_AGE, and exits wait while its market is closed.
	/// @param referencePrice as for verantaStock, the band's centre. The old band (if any) was in the pool adapter's
	///        18 decimals, not Veranta's 8, so the band is set to this one whatever was there.
	function verantaSwitch(Release.Deployed memory d, address token, uint256 pairIndex, string memory symbol, uint256 referencePrice)
		internal
		returns (bool switched)
	{
		(address aggregator,,,) = d.valueInterpreter.getAssetInfo(token);
		if (aggregator != address(0) && d.registrar.poolPricedAdapter(token) == aggregator) {
			B20VerantaPriceAdapter adapter = new B20VerantaPriceAdapter(
				d.verantaStore,
				pairIndex,
				token,
				STOCK_PUSH_AGE,
				CLOSING_MARKET_HEARTBEAT,
				string.concat(symbol, ' / USD (Veranta x multiplier)')
			);
			_execute(d, abi.encodeCall(IValueInterpreterAdmin.addPrimitive, (token, address(adapter), STOCK_PUSH_AGE)));
			switched = true;
		} else if (aggregator == address(0) || !_isStockAdapter(d, aggregator, token, pairIndex)) {
			revert PricedAnotherWay(token, aggregator);
		}
		_resetBand(d, token, SafeCast.toInt256(referencePrice * IB20Multiplier(token).multiplier() / 1e18));
	}

	/// @notice A Veranta perp market: a supply-less marker priced from the pair, mapped to it on the perp config.
	function perpMarket(Release.Deployed memory d, uint256 pairIndex, string memory base) internal returns (address marker) {
		address mapped = d.perpConfig.pairAsset(pairIndex);
		if (mapped != address(0)) {
			if (!d.valueInterpreter.isSupportedAsset(mapped)) revert PairAlreadyMapped(pairIndex, mapped);
			return mapped;
		}
		marker = address(new PriceMarker(string.concat('Veranta ', base, '/USD'), string.concat('vm', base)));
		VerantaPriceAdapter adapter = new VerantaPriceAdapter(
			d.verantaStore, pairIndex, MARKER_PUSH_AGE, CLOSING_MARKET_HEARTBEAT, string.concat(base, '/USD (Veranta)')
		);
		_execute(d, abi.encodeCall(IValueInterpreterAdmin.addPrimitive, (marker, address(adapter), CLOSING_MARKET_HEARTBEAT)));
		d.perpConfig.setPairAsset(pairIndex, marker);
	}

	/// @notice A token priced from its own pool, as anyone may register it (the registrar's own $25k and quote checks).
	function poolPriced(Release.Deployed memory d, address token, address pool) internal returns (bool listed) {
		(address aggregator,,,) = d.valueInterpreter.getAssetInfo(token);
		if (aggregator == address(0)) {
			d.registrar.register(token, pool);
			return true;
		}
		if (d.registrar.poolPricedAdapter(token) != aggregator) revert PricedAnotherWay(token, aggregator);
	}

	/// @notice The age of a pool's oldest observation and the slots it has reserved (B20PoolPriceAdapter.historySeconds).
	function history(address pool) internal view returns (uint256 age, uint16 slots) {
		(uint16 index, uint16 cardinality, uint16 next) = _ring(pool);
		(uint32 oldest,,, bool initialized) = IConcentratedPool(pool).observations((uint256(index) + 1) % cardinality);
		if (!initialized) (oldest,,,) = IConcentratedPool(pool).observations(0);
		return (block.timestamp - oldest, next);
	}

	/// @notice A Coinbase stock with no Chainlink feed and no Veranta market, on its own Aero or Slipstream pool's
	///         30-minute price with no liquidity rule (founder 2026-11-26; B20PoolPriceAdapter says what that gives up).
	///         The pool must be a known factory's own, against an approved quote token, with B20_HISTORY_SLOTS of history
	///         reserved and the window covered: until then the stock waits and nothing is sent for it.
	/// @return listed whether this run lists it; `price` is the adapter's answer (18 decimals), 0 while it waits.
	function b20PoolStock(Release.Deployed memory d, address token, address pool, string memory symbol)
		internal
		returns (bool listed, uint256 price)
	{
		(address aggregator,,,) = d.valueInterpreter.getAssetInfo(token);
		if (aggregator == address(0)) {
			_checkPool(d, token, pool);
			(uint256 age, uint16 slots) = history(pool);
			if (slots < B20_HISTORY_SLOTS || age < 30 minutes) return (false, 0);
			B20PoolPriceAdapter adapter = new B20PoolPriceAdapter(
				IValueInterpreter(address(d.valueInterpreter)),
				pool,
				token,
				IERC20Metadata(token).decimals(),
				string.concat(symbol, ' / USD (pool)')
			);
			_execute(d, abi.encodeCall(IValueInterpreterAdmin.addPrimitive, (token, address(adapter), POOL_HEARTBEAT)));
			aggregator = address(adapter);
			listed = true;
		} else if (!_isPoolAdapter(aggregator, token, pool)) {
			revert PricedAnotherWay(token, aggregator);
		}
		(, int256 answer,,,) = AggregatorV3Interface(aggregator).latestRoundData();
		_band(d, token, answer);
		price = SafeCast.toUint256(answer);
	}

	/// @notice A Coinbase stock on Veranta's price, moved onto its own pool's 30-minute price, as b20PoolStock lists one
	///         (founder 2026-12-28: Veranta's feed answered 500 that day, and 16 stocks, the vaults on them and every fund
	///         holding either could not be valued; a pool doesn't go offline, and nobody can rug an official stock). Only
	///         the stock's own Veranta adapter for `pairIndex` is replaced: any other feed stops the run. A fund then stores
	///         no price for it, and its exits no longer wait while its market is closed. The pool needs the same history as
	///         b20PoolStock's: until then the stock waits, still on Veranta's price.
	/// @return switched whether this run moves it; `price` is the adapter's answer (18 decimals), 0 while it waits.
	function b20PoolSwitch(Release.Deployed memory d, address token, address pool, uint256 pairIndex, string memory symbol)
		internal
		returns (bool switched, uint256 price)
	{
		(address aggregator,,,) = d.valueInterpreter.getAssetInfo(token);
		if (aggregator == address(0)) revert PricedAnotherWay(token, aggregator);
		// asked first: the pool adapter answers token() too, and _isStockAdapter then reads a pairIndex() it doesn't have
		if (!_isPoolAdapter(aggregator, token, pool)) {
			if (!_isStockAdapter(d, aggregator, token, pairIndex)) revert PricedAnotherWay(token, aggregator);
			_checkPool(d, token, pool);
			(uint256 age, uint16 slots) = history(pool);
			if (slots < B20_HISTORY_SLOTS || age < 30 minutes) return (false, 0);
			B20PoolPriceAdapter adapter = new B20PoolPriceAdapter(
				IValueInterpreter(address(d.valueInterpreter)),
				pool,
				token,
				IERC20Metadata(token).decimals(),
				string.concat(symbol, ' / USD (pool)')
			);
			_execute(d, abi.encodeCall(IValueInterpreterAdmin.addPrimitive, (token, address(adapter), POOL_HEARTBEAT)));
			aggregator = address(adapter);
			switched = true;
		}
		(, int256 answer,,,) = AggregatorV3Interface(aggregator).latestRoundData();
		// Veranta's band is in 8 decimals and this answer in 18: left there, every read would revert. Told by its size, so a run
		// that stopped between the two transactions is finished by the next one, and a band already in 18 decimals stays
		(, int256 max) = d.valueInterpreter.answerBounds(token);
		if (max < answer / 1e6) _resetBand(d, token, answer);
		price = SafeCast.toUint256(answer);
	}

	/// @notice A FrostyFi CLM vault share on the release's vault feed. Its two tokens must be feed-priced already.
	function clmVault(Release.Deployed memory d, address vault) internal returns (bool listed) {
		if (d.valueInterpreter.isSupportedAsset(vault)) return false;
		_execute(d, abi.encodeCall(IValueInterpreterAdmin.addDerivative, (vault, address(d.clmFeed))));
		return true;
	}

	/// @dev The band around `answer`, set once: a second run leaves a band alone, whatever the price did since.
	function _band(Release.Deployed memory d, address asset, int256 answer) private {
		(int256 min, int256 max) = d.valueInterpreter.answerBounds(asset);
		if (min != 0 || max != 0) return;
		if (answer <= 0) revert NoPrice(asset);
		_execute(d, abi.encodeCall(IValueInterpreterAdmin.setAnswerBounds, (asset, answer / BAND, answer * BAND)));
	}

	/// @dev The band around `answer` whatever band was there before; left alone when it already is that band, so a second
	///      run sends nothing.
	function _resetBand(Release.Deployed memory d, address asset, int256 answer) private {
		if (answer <= 0) revert NoPrice(asset);
		(int256 min, int256 max) = d.valueInterpreter.answerBounds(asset);
		if (min == answer / BAND && max == answer * BAND) return;
		_execute(d, abi.encodeCall(IValueInterpreterAdmin.setAnswerBounds, (asset, answer / BAND, answer * BAND)));
	}

	function _isStockAdapter(Release.Deployed memory d, address aggregator, address token, uint256 pairIndex)
		private
		view
		returns (bool)
	{
		try B20VerantaPriceAdapter(aggregator).token() returns (address adapterToken) {
			B20VerantaPriceAdapter adapter = B20VerantaPriceAdapter(aggregator);
			return adapterToken == token && adapter.pairIndex() == pairIndex && address(adapter.store()) == address(d.verantaStore);
		} catch {
			return false;
		}
	}

	/// @dev The registrar's own checks on a concentrated pool: one of its factories made it, and the other side is an
	///      approved quote token.
	function _checkPool(Release.Deployed memory d, address token, address pool) private view {
		address factory = IConcentratedPool(pool).factory();
		if (
			factory != d.registrar.aeroFactory() && factory != d.registrar.slipstreamFactory1()
				&& factory != d.registrar.slipstreamFactory2() && factory != d.registrar.slipstreamFactory3()
		) revert UnknownVenue(factory);
		address token0 = IConcentratedPool(pool).token0();
		address token1 = IConcentratedPool(pool).token1();
		if (ISlipstreamPoolFactory(factory).getPool(token0, token1, ISlipstreamPool(pool).tickSpacing()) != pool) {
			revert NotCanonicalPool(pool);
		}
		address quote = token == token0 ? token1 : token0;
		if (!d.registrar.isQuote(quote)) revert QuoteNotAllowed(quote);
	}

	function _isPoolAdapter(address aggregator, address token, address pool) private view returns (bool) {
		try B20PoolPriceAdapter(aggregator).pool() returns (address adapterPool) {
			return adapterPool == pool && B20PoolPriceAdapter(aggregator).token() == token;
		} catch {
			return false;
		}
	}

	/// @dev slot0's observation index, cardinality and reserved cardinality (v3 and Slipstream agree on these four words).
	function _ring(address pool) private view returns (uint16 index, uint16 cardinality, uint16 next) {
		(bool ok, bytes memory data) = pool.staticcall(abi.encodeWithSignature('slot0()'));
		if (!ok || data.length < 160) revert PoolReadFailed(pool);
		(,, index, cardinality, next) = abi.decode(data, (uint160, int24, uint16, uint16, uint16));
		if (cardinality == 0) revert PoolReadFailed(pool);
	}

	function _execute(Release.Deployed memory d, bytes memory call) private {
		d.registrar.execute(call);
	}
}
