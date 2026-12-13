function summary = sarflow_confirm_impl(cfg)
%RUN_RANGE_2DSFT_CONFIRM 独立轨迹仅报告，不修改锁定参数。
if nargin==0,cfg=range_2dsft_config();end
directory_guard=setup_range_2dsft_paths(cfg); %#ok<NASGU>
cfg=sarflow_resolve_sequence(cfg);
record=sarflow_prepare_run(cfg);locked=sarflow_read_lock(cfg,record);
session=SarflowSearchSession(cfg);
metrics=table();
for k=1:height(locked)
    rows=sarflow_evaluate_candidate(cfg,record,locked(k,:),"confirm",session);
    if isempty(metrics),metrics=rows;else,metrics=[metrics;rows];end %#ok<AGROW>
end
summary=sarflow_rank_candidates(metrics);
% 输出按倍率组对齐的差异，不用确认排名重新选参数。
if sarflow_is_fixed(cfg),summary=sortrows(summary,"Q");
else,summary=sortrows(summary,["QHigh","QLow"]);end
for k=1:height(summary)
    idx=find(locked.ParameterKey==summary.ParameterKey(k));
    summary.SearchMeanSSIM(k)=locked.MeanSSIM(idx);
    summary.DeltaSSIM(k)=summary.MeanSSIM(k)-locked.MeanSSIM(idx);
    summary.SearchMeanPSNR(k)=locked.MeanPSNR(idx);
    summary.DeltaPSNR(k)=summary.MeanPSNR(k)-locked.MeanPSNR(idx);
end
summary=removevars(summary,'Rank');
p=sarflow_paths(cfg);
sarflow_atomic_save(fullfile(p.confirmation,"confirmation.mat"), ...
    struct("summary",summary,"metrics",metrics,"record",record,"locked",locked,"complete",true));
writetable(summary,fullfile(p.confirmation,"confirmation.csv"));
sarflow_atomic_save(fullfile(p.confirmation,"runtime.mat"),struct("runtime",session.snapshot()));
fprintf('独立确认完成；结果不参与选优，不构成恢复模型测试集。\n');
end
