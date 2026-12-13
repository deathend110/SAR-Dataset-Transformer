function echo_RCMC_tr_ta=RCMC(Range_Com_tr_ta,lambda,fnrn,fnan,R0,c,v)
%RCMC 距离徙动校正；同一成像参数下缓存恒定相位因子HR，避免逐帧重算。
persistent cached_scalars cached_fnrn cached_fnan cached_HR
[nrn,nan]=size(Range_Com_tr_ta);
scalars=[nrn,nan,lambda,R0,c,v];
if isempty(cached_HR) || ~isequal(cached_scalars,scalars) || ...
        ~isequal(cached_fnrn,fnrn) || ~isequal(cached_fnan,fnan)
    rc_row=(lambda^2*R0/(8*v*v))*(fnan(:).').^2;
    cached_HR=exp((1i*4*pi/c)*(fnrn(:)*rc_row));
    cached_scalars=scalars;
    cached_fnrn=fnrn;
    cached_fnan=fnan;
end
Range_Com_fr_ta=fftshift(fft(fftshift(Range_Com_tr_ta,1),[],1),1);
TD=fftshift(fft(fftshift(Range_Com_fr_ta,2),[],2),2);
TD_RC=TD.*cached_HR;
TD_fr_ta=fftshift(ifft(fftshift(TD_RC,2),[],2),2);
echo_RCMC_tr_ta=fftshift(ifft(fftshift(TD_fr_ta,1),[],1),1);
end