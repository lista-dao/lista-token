// SPDX-License-Identifier: MIT
pragma solidity ^0.8.10;

import "@openzeppelin/contracts/token/ERC20/extensions/IERC20Metadata.sol";
import "@openzeppelin/contracts/utils/math/Math.sol";

import "../../dao/interfaces/OracleInterface.sol";

/**
 * @title BuybackPriceGuard
 * @dev Value buyback swaps from oracle prices and token units.
 */
library BuybackPriceGuard {
  uint256 internal constant BPS = 10_000;
  address internal constant NATIVE = 0xEeeeeEeeeEeEeeEeEeEeeEEEeeeeEeeeeeeeEEeE;

  /**
   * @dev Value both legs of a swap in the oracle quote currency (USD, at the oracle price scale).
   * @param oracle Price oracle whose `peek(asset)` values use a common quote currency and scale
   * @param tokenIn Swap input token (NATIVE sentinel for the native token)
   * @param tokenOut Swap output token (NATIVE sentinel for the native token)
   * @param amountIn Input amount actually spent
   * @param amountOut Output amount actually received
   * @return valueIn Value of `amountIn`, or zero if either price lookup reverts
   * @return valueOut Value of `amountOut`, or zero if either price lookup reverts
   */
  function values(
    address oracle,
    address tokenIn,
    address tokenOut,
    uint256 amountIn,
    uint256 amountOut
  ) internal view returns (uint256 valueIn, uint256 valueOut) {
    require(oracle != address(0), "price oracle not set");

    (uint256 priceIn, uint256 unitIn) = _priceAndUnit(oracle, tokenIn);
    (uint256 priceOut, uint256 unitOut) = _priceAndUnit(oracle, tokenOut);
    if (priceIn == 0 || priceOut == 0) return (0, 0);

    valueIn = Math.mulDiv(amountIn, priceIn, unitIn);
    valueOut = Math.mulDiv(amountOut, priceOut, unitOut);
    // a leg that rounds to zero would otherwise disable the guard
    require(valueIn > 0 && valueOut > 0, "zero oracle value");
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
