function report = run_range_2dsft_compare_geometry(varargin)
%RUN_RANGE_2DSFT_COMPARE_GEOMETRY 轻量几何对比入口；具体实现位于src/workflow。
if nargin == 0, cfg = range_2dsft_config(); else, cfg = varargin{1}; end
directory_guard = setup_range_2dsft_paths(cfg); %#ok<NASGU>
report = sarflow_compare_geometry(varargin{:});
end
