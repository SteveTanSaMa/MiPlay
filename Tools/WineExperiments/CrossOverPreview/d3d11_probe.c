#include <windows.h>
#include <d3d11.h>
#include <stdio.h>
int main(void){
 ID3D11Device *dev=NULL; D3D_FEATURE_LEVEL level=0;
 HRESULT hr=D3D11CreateDevice(NULL,D3D_DRIVER_TYPE_HARDWARE,NULL,0,NULL,0,D3D11_SDK_VERSION,&dev,&level,NULL);
 printf("MiPlay AMD64 D3D11 hr=%08lx level=%x\n",(unsigned long)hr,level);
 fflush(stdout); Sleep(32000);
 if(dev)dev->lpVtbl->Release(dev);
 return FAILED(hr);
}
