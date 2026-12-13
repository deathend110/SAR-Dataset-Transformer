function Range_Com_tr_ta=Range_Compress(echo,fc,tnrn,gama,R0,c,Fs,Tp) %#ok<INUSD>
%RANGE_COMPRESS 沿距离维执行脉冲压缩；匹配滤波器仅做单次1D FFT后广播复用。
[nrn,~]=size(echo);
half_len=fix(Tp*Fs)/2;
idx=(-half_len+nrn/2+1):(half_len+nrn/2);
Hr_col=zeros(nrn,1);
Hr_col(idx)=exp(1i*pi*gama*(tnrn(idx)-2*R0/c).^2);
Hr_conj_f=conj(fftshift(fft(fftshift(Hr_col,1),[],1),1));
Comp_fr_ta=fftshift(fft(fftshift(echo,1),[],1),1).*Hr_conj_f;
Range_Com_tr_ta=fftshift(ifft(fftshift(Comp_fr_ta,1),[],1),1);
end