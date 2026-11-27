// SPDX-License-Identifier: GPL-3.0
pragma solidity 0.8.24;

import {IERC20Metadata} from '@openzeppelin/contracts/token/ERC20/extensions/IERC20Metadata.sol';
import {AggregatorV3Interface} from '../interfaces/AggregatorV3Interface.sol';
import {IValueInterpreter} from '../interfaces/IValueInterpreter.sol';
import {IConcentratedPool} from '../interfaces/external/IConcentratedPool.sol';
import {TickMath} from '../libraries/TickMath.sol';
import {PoolPriceMath} from '../libraries/PoolPriceMath.sol';

/// @title B20PoolPriceAdapter
/// @notice One Coinbase stock token (an official B20 token) priced from its own Aero or Slipstream pool, for a stock with
///         no Chainlink feed and no Veranta market (founder 2026-11-26: "official B20 tokens deployed by the Base team
///         don't need any rules", price them from the pool). The answer is the pool's 30-minute price and nothing else:
///         no liquidity floor, no ≈ $0 rule, no buy floor.
/// @dev Why not ConcentratedPoolPriceAdapter: it reads the liquidity active exactly where the price rests, and Coinbase's
///      market maker keeps its money in bands beside the price. On 2026-11-26 the GMEc/USDC pool held about $105k a side
///      and that adapter read $206, so it would have valued the stock at ≈ $0 (the registrar refused it at 23:24 UTC and
///      accepted the same pool at 23:38). Ten samples over three trading days: MCDc passed 10, KOc 6, ten others 0 to 2.
///      - Price: the median of five 6-minute slices' mean ticks, as ConcentratedPoolPriceAdapter (review 2026-11-01,
///        High 1): a push must hold in three slices, over 12 minutes, before it moves the answer. The token's own price
///        in its own pool, never the share 1:1 (hard rule 3).
///      - History: the pool must remember the whole window, or the answer reverts. A shorter history would shorten the
///        time a push must hold, and nothing downstream waits on this feed (see below). The pool writes at most one
///        observation a second, so a ring of over 1,800 slots (the listing grows it to 2,000) can't be churned under 30
///        minutes; a smaller ring can, which only ever makes this revert.
///      - What a fund does with it: listed through the registrar's `execute` → `addPrimitive`, so the registrar's
///        `poolPricedAdapter` is 0 and a fund treats the stock as feed-priced. MinPoolLiquidityPolicy doesn't check it
///        (the point). The long-tail rules don't apply either: instant exits are paid at this price, deposits don't wait
///        on the pool, and the performance fee counts it at value, not at the lower of value and cost. What the price can
///        be made to say: while it rests between the market maker's bands anyone can move it within that gap for dust;
///        past a band costs trading through it (about $105k a side on the 2026-11-26 pools) and holding it there over 12
///        minutes; with the bands pulled, the listing's answer band (a third to three times) is the only limit.
///      - Not for a managed-range vault's token: ClmVaultPriceFeed accepts any feed-priced token, and a vault priced
///        from the pool it sits in would follow its own trades.
///      The constructor never calls the token: B20 tokens are a Base precompile Foundry can't run.
contract B20PoolPriceAdapter is AggregatorV3Interface {
	uint32 public constant WINDOW = 30 minutes;
	uint256 private constant SLICES = 5;
	uint8 private constant ANSWER_DECIMALS = 18;
	/// @dev PoolPriceMath's limit, as the registrar's MAX_DECIMALS.
	uint8 private constant MAX_DECIMALS = 38;

	IValueInterpreter public immutable valueInterpreter;
	address public immutable pool;
	address public immutable token;
	address public immutable quoteAsset;
	bool public immutable tokenIsToken0;
	uint8 public immutable tokenDecimals;
	uint8 public immutable quoteDecimals;
	string public description;

	error ZeroArgument();
	error TokenNotInPool(address token);
	error UnsupportedDecimals(uint8 decimals);
	error PoolReadFailed();
	/// @notice The pool remembers less than the window (a new pool, or a ring that was churned before it grew).
	error ShortHistory(uint256 historySeconds);
	error NoPrice();

	constructor(IValueInterpreter valueInterpreter_, address pool_, address token_, uint8 tokenDecimals_, string memory description_) {
		if (address(valueInterpreter_) == address(0) || pool_ == address(0) || token_ == address(0)) revert ZeroArgument();
		address token0 = IConcentratedPool(pool_).token0();
		address token1 = IConcentratedPool(pool_).token1();
		bool isToken0 = token_ == token0;
		if (!isToken0 && token_ != token1) revert TokenNotInPool(token_);
		address quote = isToken0 ? token1 : token0;
		uint8 quoteDecimals_ = IERC20Metadata(quote).decimals();
		if (tokenDecimals_ > MAX_DECIMALS) revert UnsupportedDecimals(tokenDecimals_);
		if (quoteDecimals_ > MAX_DECIMALS) revert UnsupportedDecimals(quoteDecimals_);

		valueInterpreter = valueInterpreter_;
		pool = pool_;
		token = token_;
		quoteAsset = quote;
		tokenIsToken0 = isToken0;
		tokenDecimals = tokenDecimals_;
		quoteDecimals = quoteDecimals_;
		description = description_;
	}

	/// @inheritdoc AggregatorV3Interface
	function decimals() external pure returns (uint8) {
		return ANSWER_DECIMALS;
	}

	/// @notice USD per whole token (18 decimals) at the pool's 30-minute price, stamped with the read's own time: the pool
	///         trades around the clock, so the price is never a stored one.
	function latestRoundData()
		external
		view
		returns (uint80 roundId, int256 answer, uint256 startedAt, uint256 updatedAt, uint80 answeredInRound)
	{
		uint256 history = historySeconds();
		if (history < WINDOW) revert ShortHistory(history);

		uint256 sqrtP = TickMath.getSqrtRatioAtTick(_medianTick());
		uint256 price = PoolPriceMath.usdPerAssetAtSqrtP(
			sqrtP, tokenIsToken0, tokenDecimals, quoteDecimals, valueInterpreter.calcUsdRate(quoteAsset)
		);
		if (price == 0) revert NoPrice();

		answer = int256(price);
		roundId = uint80(block.timestamp);
		answeredInRound = roundId;
		startedAt = block.timestamp;
		updatedAt = block.timestamp;
	}

	/// @notice The age of the pool's oldest observation: the answer reads once this covers WINDOW.
	/// @dev Found the way Uniswap's oracle does: the slot after the newest, or slot 0 while that slot is reserved but
	///      unwritten (a ring that grew and hasn't wrapped yet).
	function historySeconds() public view returns (uint256) {
		(bool ok, bytes memory data) = pool.staticcall(abi.encodeWithSignature('slot0()'));
		if (!ok || data.length < 128) revert PoolReadFailed();
		(,, uint16 index, uint16 cardinality) = abi.decode(data, (uint160, int24, uint16, uint16));
		if (cardinality == 0) revert PoolReadFailed();

		(uint32 oldest,,, bool initialized) = IConcentratedPool(pool).observations((uint256(index) + 1) % cardinality);
		if (!initialized) (oldest,,,) = IConcentratedPool(pool).observations(0);
		return block.timestamp - oldest;
	}

	/// @dev The median of the five slices' arithmetic-mean ticks, each rounded toward −∞ (Uniswap OracleLibrary.consult).
	function _medianTick() private view returns (int24) {
		uint32 slice = WINDOW / uint32(SLICES);
		uint32[] memory secondsAgos = new uint32[](SLICES + 1);
		for (uint256 i; i <= SLICES; ++i) {
			secondsAgos[i] = WINDOW - slice * uint32(i);
		}
		(int56[] memory tickCumulatives,) = IConcentratedPool(pool).observe(secondsAgos);

		int256[] memory ticks = new int256[](SLICES);
		int56 sliceSigned = int56(uint56(slice));
		for (uint256 i; i < SLICES; ++i) {
			int56 delta = tickCumulatives[i + 1] - tickCumulatives[i];
			int256 mean = delta / sliceSigned;
			if (delta < 0 && delta % sliceSigned != 0) mean--;
			ticks[i] = mean;
		}
		// insertion sort: five entries
		for (uint256 i = 1; i < SLICES; ++i) {
			int256 v = ticks[i];
			uint256 j = i;
			while (j > 0 && ticks[j - 1] > v) {
				ticks[j] = ticks[j - 1];
				--j;
			}
			ticks[j] = v;
		}
		return int24(ticks[SLICES / 2]);
	}
}
