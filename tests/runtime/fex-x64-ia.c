/* SPDX-License-Identifier: LGPL-2.1-or-later
 * Real GPU regression for the Neptune deferred-IA fast path. No swapchain.
 * The two triangles have identical positions. Only the requested vertex/index
 * range produces the expected RGBA, including the last legal IA slot. */
#define COBJMACROS
#include <windows.h>
#include <d3d11.h>
#include <d3dcompiler.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#define OK(call) do { HRESULT hr_=(call); if (hr_!=S_OK) {fprintf(stderr,"%s: 0x%08lx\n",#call,(ULONG)hr_);exit(1);} } while(0)
#define RES(x) ((ID3D11Resource*)(x))
#define DROP(x) IUnknown_Release((IUnknown*)(x))
enum { SIDE=4, HIGH=31 };
static const char shader[] =
    "struct Out { float4 p:SV_Position; float4 c:COLOR0; };"
    "Out vs(float2 p:POSITION, float4 c:COLOR0) { Out o; o.p=float4(p,0.5,1); o.c=c; return o; }"
    "float4 ps(Out i):SV_Target {return i.c;}";
static const float xy[][2]={{-1,-1},{-1,3},{3,-1},{-1,-1},{-1,3},{3,-1}};
static const UINT fixed[]={0xff0000ff,0xff0000ff,0xff0000ff,0xff00ff00,0xff00ff00,0xff00ff00};
static const UINT fresh[]={0xffff0000,0xffff0000,0xffff0000,0xffff00ff,0xffff00ff,0xffff00ff};
static const WORD first[]={0,1,2},second[]={3,4,5};
static const UINT later[]={3,4,5};
static UINT zero, pos_stride=8, color_stride=4,checked;
static ID3D11Device *dev;
static ID3D11DeviceContext *ctx;
static ID3D11Texture2D *rt,*staging;
static ID3D11RenderTargetView *view;
static ID3D11Buffer *pos,*rgb,*dyn,*ib,*idx;
static ID3D11VertexShader *vs;
static ID3D11PixelShader *ps;
static ID3D11InputLayout *il;
static ID3D11RasterizerState *rs;

static ID3D11Buffer *make(UINT flags,UINT bytes,const void *p) {
    D3D11_BUFFER_DESC d={.ByteWidth=bytes,.BindFlags=flags,.Usage=p?D3D11_USAGE_IMMUTABLE:D3D11_USAGE_DYNAMIC,.CPUAccessFlags=p?0:D3D11_CPU_ACCESS_WRITE};
    D3D11_SUBRESOURCE_DATA init={.pSysMem=p}; ID3D11Buffer *result=NULL;
    OK(ID3D11Device_CreateBuffer(dev,&d,p?&init:NULL,&result));return result;
}
static void upload(ID3D11Buffer *buf,D3D11_MAP mode,const void *p,UINT offset,UINT bytes) {
    D3D11_MAPPED_SUBRESOURCE map={0};
    OK(ID3D11DeviceContext_Map(ctx,RES(buf),0,mode,0,&map));
    if (!map.pData || map.RowPitch<offset+bytes) exit(2);
    memcpy((BYTE*)map.pData+offset,p,bytes);
    ID3D11DeviceContext_Unmap(ctx,RES(buf),0);
}
static void color_bind(ID3D11Buffer *buf) {
    ID3D11DeviceContext_IASetVertexBuffers(ctx,HIGH,1,&buf,&color_stride,&zero);
}
static void pipeline(void) {
    const D3D11_VIEWPORT vp={0,0,SIDE,SIDE,0,1};
    ID3D11DeviceContext_OMSetRenderTargets(ctx,1,&view,NULL);
    ID3D11DeviceContext_RSSetViewports(ctx,1,&vp);
    ID3D11DeviceContext_RSSetState(ctx,rs);
    ID3D11DeviceContext_IASetInputLayout(ctx,il);
    ID3D11DeviceContext_IASetPrimitiveTopology(ctx,D3D11_PRIMITIVE_TOPOLOGY_TRIANGLELIST);
    ID3D11DeviceContext_IASetVertexBuffers(ctx,0,1,&pos,&pos_stride,&zero);
    ID3D11DeviceContext_VSSetShader(ctx,vs,NULL,0);
    ID3D11DeviceContext_PSSetShader(ctx,ps,NULL,0);
}
enum draw { DIRECT, INST, INDEXED, INDEXED_INST };
static void verify(const char *label, enum draw draw, UINT start, INT base, UINT expected) {
    const float clear[4]={0,0,0,0};
    ID3D11DeviceContext_ClearRenderTargetView(ctx,view,clear);
    switch(draw) {
    case DIRECT: ID3D11DeviceContext_Draw(ctx,3,start);break;
    case INST: ID3D11DeviceContext_DrawInstanced(ctx,3,2,start,0);break;
    case INDEXED: ID3D11DeviceContext_DrawIndexed(ctx,3,start,base);break;
    case INDEXED_INST: ID3D11DeviceContext_DrawIndexedInstanced(ctx,3,2,start,base,0);break;
    }
    ID3D11DeviceContext_CopyResource(ctx,RES(staging),RES(rt));
    D3D11_MAPPED_SUBRESOURCE map={0};
    OK(ID3D11DeviceContext_Map(ctx,RES(staging),0,D3D11_MAP_READ,0,&map));
    if (!map.pData || map.RowPitch<SIDE*4) exit(3);
    for (UINT y=0;y<SIDE;y++) for (UINT x=0;x<SIDE;x++) {
        UINT got; memcpy(&got,(BYTE*)map.pData+y*map.RowPitch+x*4,4);
        if (got!=expected) { fprintf(stderr,"ia: %s x=%u y=%u got=%08x expected=%08x\n",label,x,y,got,expected); exit(4); }
        ++checked;
    }
    ID3D11DeviceContext_Unmap(ctx,RES(staging),0);
    printf("ia: %s expected=%08x pixels=16 ok\n",label,expected);
}
int main(void) {
    setvbuf(stdout,NULL,_IONBF,0);
    const D3D_FEATURE_LEVEL level=D3D_FEATURE_LEVEL_11_0;
    OK(D3D11CreateDevice(NULL,D3D_DRIVER_TYPE_HARDWARE,NULL,0,&level,1,D3D11_SDK_VERSION,&dev,NULL,&ctx));
    ID3DBlob *vcode=NULL,*pcode=NULL;
    OK(D3DCompile(shader,sizeof(shader)-1,"ia",NULL,NULL,"vs","vs_4_0",0,0,&vcode,NULL));
    OK(D3DCompile(shader,sizeof(shader)-1,"ia",NULL,NULL,"ps","ps_4_0",0,0,&pcode,NULL));
    OK(ID3D11Device_CreateVertexShader(dev,ID3D10Blob_GetBufferPointer(vcode),ID3D10Blob_GetBufferSize(vcode),NULL,&vs));
    OK(ID3D11Device_CreatePixelShader(dev,ID3D10Blob_GetBufferPointer(pcode),ID3D10Blob_GetBufferSize(pcode),NULL,&ps));
    D3D11_INPUT_ELEMENT_DESC layout[]={{"POSITION",0,DXGI_FORMAT_R32G32_FLOAT,0,0,D3D11_INPUT_PER_VERTEX_DATA,0},
                                      {"COLOR",0,DXGI_FORMAT_R8G8B8A8_UNORM,HIGH,0,D3D11_INPUT_PER_VERTEX_DATA,0}};
    OK(ID3D11Device_CreateInputLayout(dev,layout,2,ID3D10Blob_GetBufferPointer(vcode),ID3D10Blob_GetBufferSize(vcode),&il));
    D3D11_TEXTURE2D_DESC td={.Width=SIDE,.Height=SIDE,.MipLevels=1,.ArraySize=1,.SampleDesc={1,0},.Format=DXGI_FORMAT_R8G8B8A8_UNORM,.BindFlags=D3D11_BIND_RENDER_TARGET};
    OK(ID3D11Device_CreateTexture2D(dev,&td,NULL,&rt));
    OK(ID3D11Device_CreateRenderTargetView(dev,RES(rt),NULL,&view));
    td.Usage=D3D11_USAGE_STAGING;td.BindFlags=0;td.CPUAccessFlags=D3D11_CPU_ACCESS_READ;
    OK(ID3D11Device_CreateTexture2D(dev,&td,NULL,&staging));
    D3D11_RASTERIZER_DESC rd={.FillMode=D3D11_FILL_SOLID,.CullMode=D3D11_CULL_NONE,.DepthClipEnable=TRUE};
    OK(ID3D11Device_CreateRasterizerState(dev,&rd,&rs));
    pos=make(D3D11_BIND_VERTEX_BUFFER,sizeof(xy),xy);
    rgb=make(D3D11_BIND_VERTEX_BUFFER,sizeof(fixed),fixed);
    dyn=make(D3D11_BIND_VERTEX_BUFFER,sizeof(fresh),NULL);
    idx=make(D3D11_BIND_INDEX_BUFFER,sizeof(second),second);
    ib=make(D3D11_BIND_INDEX_BUFFER,24,NULL);
    pipeline();color_bind(rgb);verify("immutable",DIRECT,0,0,fixed[0]);
    color_bind(dyn); /* Bound BEFORE Map, and a lower slot is re-bound separately. */
    ID3D11DeviceContext_IASetVertexBuffers(ctx,0,1,&pos,&pos_stride,&zero);
    upload(dyn,D3D11_MAP_WRITE_DISCARD,fresh,0,12);
    verify("first-discard-after-bind-slot31",DIRECT,0,0,fresh[0]);
    upload(dyn,D3D11_MAP_WRITE_NO_OVERWRITE,fresh+3,12,12);
    verify("append-no-overwrite",DIRECT,3,0,fresh[3]);
    upload(dyn,D3D11_MAP_WRITE_DISCARD,fixed,0,sizeof(fixed));
    ID3D11DeviceContext_IASetIndexBuffer(ctx,idx,DXGI_FORMAT_R16_UINT,0);
    verify("static-index-needs-full-vb",INDEXED,0,0,fixed[3]);
    color_bind(NULL);color_bind(rgb);
    ID3D11DeviceContext_IASetIndexBuffer(ctx,ib,DXGI_FORMAT_R16_UINT,0);
    upload(ib,D3D11_MAP_WRITE_DISCARD,first,0,sizeof(first));
    verify("dynamic-index-static-vertices",INDEXED,0,0,fixed[0]);
    upload(ib,D3D11_MAP_WRITE_NO_OVERWRITE,second,sizeof(first),sizeof(second));
    verify("index-offset-append",INDEXED,3,0,fixed[3]);
    upload(dyn,D3D11_MAP_WRITE_DISCARD,fresh,0,sizeof(fresh));
    color_bind(dyn);verify("rebind-after-map",INDEXED,0,3,fresh[3]);
    upload(ib,D3D11_MAP_WRITE_DISCARD,later,0,sizeof(later));
    ID3D11DeviceContext_IASetIndexBuffer(ctx,ib,DXGI_FORMAT_R32_UINT,0);
    verify("r32-negative-base",INDEXED,0,-3,fresh[0]);
    upload(dyn,D3D11_MAP_WRITE_DISCARD,fixed,0,sizeof(fixed));
    verify("full-indexed-instanced",INDEXED_INST,0,0,fixed[3]);
    ID3D11DeviceContext_ClearState(ctx);pipeline();color_bind(rgb);
    verify("clear-static",DIRECT,3,0,fixed[3]);
    color_bind(dyn);upload(dyn,D3D11_MAP_WRITE_DISCARD,fresh,0,sizeof(fresh));
    verify("full-instanced-after-clear",INST,0,0,fresh[0]);
    color_bind(NULL);DROP(dyn);dyn=make(D3D11_BIND_VERTEX_BUFFER,sizeof(fresh),NULL);
    color_bind(dyn);upload(dyn,D3D11_MAP_WRITE_DISCARD,fixed,0,sizeof(fixed));
    verify("new-buffer",DIRECT,0,0,fixed[0]);
    OK(ID3D11Device_GetDeviceRemovedReason(dev));
    ID3D11DeviceContext_ClearState(ctx);
    DROP(dyn);DROP(rgb);DROP(pos);DROP(ib);DROP(idx);DROP(vs);DROP(ps);DROP(vcode);DROP(pcode);DROP(il);DROP(rs);DROP(view);DROP(staging);DROP(rt);DROP(ctx);DROP(dev);
    printf("ia: %u checked RGBA pixels\n",checked);return checked==192?0:5;
}
