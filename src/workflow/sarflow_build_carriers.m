function [first, second] = sarflow_build_carriers(acquisition, grid, other_grid, S60)
%SARFLOW_BUILD_CARRIERS 构造秩-1可分离载波；固定模式仅构造一份。
if isfield(acquisition,'single')
    first=build_2dsft_carrier(grid,acquisition.single.threshold,S60,"separable");
    second=[];
else
    first=build_2dsft_carrier(grid,acquisition.H.threshold,S60,"separable");
    second=build_2dsft_carrier(other_grid,acquisition.L.threshold,S60,"separable");
end
end
