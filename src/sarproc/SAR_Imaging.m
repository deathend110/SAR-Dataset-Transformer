function SAR_image=SAR_Imaging(echo_RCMC_tr_ta,lambda,Fs,R0,c,v,tnan,Ta,PRF)
%SAR_IMAGING 方位向匹配滤波成像；同一成像参数下缓存方位滤波器频谱Ha_fa。
persistent cached_scalars cached_tnan cached_Ha_fa
[nrn,nan]=size(echo_RCMC_tr_ta);
scalars=[nrn,nan,lambda,Fs,R0,c,v,Ta,PRF];
if isempty(cached_Ha_fa) || ~isequal(cached_scalars,scalars) || ~isequal(cached_tnan,tnan)
    deltaR=c/2/Fs;
    Rscal=((-nrn/2:nrn/2-1).'*deltaR);
    kar=-2*v*v./lambda./(Rscal+R0);
    Ha=zeros(nrn,nan);
    half_len=fix(Ta*PRF)/2;
    az_idx=(-half_len+nan/2+1):(half_len+nan/2);
    Ha(:,az_idx)=exp(-1i*pi*kar*(tnan(az_idx)).^2);
    cached_Ha_fa=fftshift(fft(fftshift(Ha,2),[],2),2);
    cached_scalars=scalars;
    cached_tnan=tnan;
end
RD_tr_fa=fftshift(fft(fftshift(echo_RCMC_tr_ta,2),[],2),2).*cached_Ha_fa;
SAR_image=fftshift(ifft(fftshift(RD_tr_fa,2),[],2),2);
end