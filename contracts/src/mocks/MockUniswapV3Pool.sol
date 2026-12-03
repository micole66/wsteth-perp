// SPDX-License-Identifier: MIT
pragma solidity 0.8.24;

/// @notice Returns tick cumulatives for a constant tick. Used to test the Uniswap V3 sanity check / fallback.
contract MockUniswapV3Pool {
    address public immutable token0;
    address public immutable token1;
    int24 public tick;
    bool public shouldRevert;

    constructor(address token0_, address token1_, int24 tick_) {
        token0 = token0_;
        token1 = token1_;
        tick = tick_;
    }

    function setTick(int24 tick_) external {
        tick = tick_;
    }

    function setShouldRevert(bool v) external {
        shouldRevert = v;
    }

    function observe(uint32[] calldata secondsAgos)
        external
        view
        returns (int56[] memory tickCumulatives, uint160[] memory secondsPerLiquidity)
    {
        require(!shouldRevert, "OLD");
        tickCumulatives = new int56[](secondsAgos.length);
        secondsPerLiquidity = new uint160[](secondsAgos.length);
        for (uint256 i = 0; i < secondsAgos.length; ++i) {
            tickCumulatives[i] = int56(tick) * int56(int256(block.timestamp - secondsAgos[i]));
        }
    }
}
