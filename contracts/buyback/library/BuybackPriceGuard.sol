// SPDX-License-Identifier: MIT
pragma solidity ^0.8.10;

import "@openzeppelin/contracts/token/ERC20/extensions/IERC20Metadata.sol";
import "@openzeppelin/contracts/utils/math/Math.sol";

import "../../dao/interfaces/OracleInterface.sol";

/**
 * @title BuybackPriceGuard
 * @dev Calculate minimum buyback output from oracle prices, token units and the configured slippage.
 */
library BuybackPriceGuard {
  uint256 internal constant BPS = 10_000;
  address internal constant NATIVE = 0xEeeeeEeeeEeEeeEeEeEeeEEEeeeeEeeeeeeeEEeE;

  /**
   * @dev Minimum acceptable output for swapping `amountIn` of `tokenIn` into `tokenOut`.
   * @param oracle Price oracle whose `peek(asset)` values use a common quote currency and scale
   * @param tokenIn Swap input token (NATIVE sentinel for the native token)
   * @param tokenOut Swap output token (NATIVE sentinel for the native token)
   * @param amountIn Input amount actually spent
   * @param maxSlippageBps Tolerated shortfall against the oracle fair value, in bps
   * @return The oracle minimum, or zero if either price lookup reverts.
   */
  function minAmountOut(
    address oracle,
    address tokenIn,
    address tokenOut,
    uint256 amountIn,
    uint256 maxSlippageBps
  ) internal view returns (uint256) {
    require(oracle != address(0), "price oracle not set");

    (uint256 priceIn, uint256 unitIn) = _priceAndUnit(oracle, tokenIn);
    (uint256 priceOut, uint256 unitOut) = _priceAndUnit(oracle, tokenOut);
    if (priceIn == 0 || priceOut == 0) return 0;

    // fairOut = amountIn * priceIn / unitIn * unitOut / priceOut
    uint256 fairOut = Math.mulDiv(amountIn, priceIn * unitOut, priceOut * unitIn);
    uint256 minimum = Math.mulDiv(fairOut, BPS - maxSlippageBps, BPS);
    require(minimum > 0, "zero oracle min out");
    return minimum;
  }

  function _priceAndUnit(address oracle, address token) private view returns (uint256 price, uint256 unit) {
    try OracleInterface(oracle).peek(token) returns (uint256 value) {
      price = value;
    } catch {
      return (0, 0);
    }
    require(price > 0, "invalid oracle price");
    unit = token == NATIVE ? 1 ether : 10 ** uint256(IERC20Metadata(token).decimals());
  }
}
