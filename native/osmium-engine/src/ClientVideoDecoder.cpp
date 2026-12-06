#include "ClientVideoDecoder.h"
#include "GpuAdapterHelper.h"

#include <d3dcompiler.h>
#include <algorithm>
#include <cstring>
#include <mutex>

#pragma comment(lib, "d3d11.lib")
#pragma comment(lib, "dxgi.lib")
#pragma comment(lib, "d2d1.lib")
#pragma comment(lib, "dwrite.lib")
#pragma comment(lib, "d3dcompiler.lib")

namespace osmium
{
    using Microsoft::WRL::ComPtr;

    namespace
    {
        MIDL_INTERFACE("63aad0b8-7c24-40ff-85a8-640d944cc325")
            ISwapChainPanelNativeWinUI3 : public IUnknown
        {
        public:
            virtual HRESULT STDMETHODCALLTYPE SetSwapChain(IDXGISwapChain* swapChain) = 0;
        };

        const char* kQuadVsSource = R"(
struct VSOut {
    float4 pos : SV_POSITION;
    float2 uv  : TEXCOORD0;
};
VSOut main(uint vid : SV_VertexID) {
    VSOut o;
    float2 pos[4] = {
        float2(-1.0,  1.0),
        float2( 1.0,  1.0),
        float2(-1.0, -1.0),
        float2( 1.0, -1.0)
    };
    float2 uv[4] = {
        float2(0.0, 0.0),
        float2(1.0, 0.0),
        float2(0.0, 1.0),
        float2(1.0, 1.0)
    };
    o.pos = float4(pos[vid], 0.0, 1.0);
    o.uv = uv[vid];
    return o;
}
)";

        const char* kQuadPsSource = R"(
cbuffer CbQuad : register(b0) {
    uint quadMode;
    float sdrRefNits;
    float2 pad;
};
Texture2D tex0 : register(t0);
SamplerState samp0 : register(s0);

float3 SrgbToLinear(float3 s) {
    s = saturate(s);
    float3 lo = s / 12.92;
    float3 hi = pow((s + 0.055) / 1.055, 2.4);
    return lerp(lo, hi, step(0.04045, s));
}

float3 LinearToSrgb(float3 c) {
    c = saturate(c);
    float3 lo = c * 12.92;
    float3 hi = 1.055 * pow(max(c, 1e-6), 1.0 / 2.4) - 0.055;
    return lerp(lo, hi, step(0.0031308, c));
}

float3 PqToNits(float3 pq) {
    const float m1 = 0.1593017578125;
    const float m2 = 78.84375;
    const float c1 = 0.8359375;
    const float c2 = 18.8515625;
    const float c3 = 18.6875;
    float3 clamped = saturate(pq);
    float3 p = pow(max(clamped, 1e-12), 1.0 / m2);
    float3 num = max(p - c1, 0.0);
    float3 den = max(c2 - c3 * p, 1e-6);
    float3 nits = 10000.0 * pow(max(num / den, 1e-12), 1.0 / m1);
    return lerp(0.0, nits, step(1e-6, clamped));
}

float3 NitsToPq(float3 nits) {
    const float m1 = 0.1593017578125;
    const float m2 = 78.84375;
    const float c1 = 0.8359375;
    const float c2 = 18.8515625;
    const float c3 = 18.6875;
    float3 L = saturate(nits / 10000.0);
    float3 Lm1 = pow(max(L, 1e-12), m1);
    float3 num = c1 + c2 * Lm1;
    float3 den = 1.0 + c3 * Lm1;
    float3 pq = pow(saturate(num / den), m2);
    return lerp(0.0, pq, step(1e-9, L));
}

float3 RollOffHighlights(float3 lin) {
    lin = max(lin, 0.0);
    const float knee = 0.85;
    float peak = max(lin.r, max(lin.g, lin.b));
    if (peak <= knee) {
        return lin;
    }
    float over = peak - knee;
    float newPeak = knee + (1.0 - knee) * (over / (over + 0.45));
    return saturate(lin * (newPeak / max(peak, 1e-6)));
}

float4 main(float4 pos : SV_POSITION, float2 uv : TEXCOORD0) : SV_TARGET {
    float3 raw = tex0.Sample(samp0, uv).rgb;
    if (quadMode == 1) {
        return float4(saturate(raw), 1.0);
    }
    if (quadMode == 2) {
        float refNits = max(sdrRefNits, 80.0);
        float3 bt2020 = PqToNits(raw) / refNits;
        float3 lin709;
        lin709.r = dot(bt2020, float3( 1.660491, -0.587641, -0.072850));
        lin709.g = dot(bt2020, float3(-0.124550,  1.132900, -0.008349));
        lin709.b = dot(bt2020, float3(-0.018151, -0.100579,  1.118730));
        return float4(LinearToSrgb(RollOffHighlights(max(lin709, 0.0))), 1.0);
    }
    if (quadMode == 3) {
        float3 lin709 = SrgbToLinear(raw) * max(sdrRefNits, 80.0);
        float3 lin2020;
        lin2020.r = dot(lin709, float3(0.6274040, 0.3292830, 0.0433130));
        lin2020.g = dot(lin709, float3(0.0690970, 0.9195400, 0.0113620));
        lin2020.b = dot(lin709, float3(0.0163916, 0.0880132, 0.8955950));
        return float4(NitsToPq(max(lin2020, 0.0)), 1.0);
    }
    return float4(raw, 1.0);
}
)";

        const char* kEnhancePsSource = R"(
cbuffer CbEnhance : register(b0) {
    uint quadMode;
    float sdrRefNits;
    float texelW;
    float texelH;
    float upscaleEnable;
    float sharpenStrength;
    float clarityBoost;
    float denoiseStrength;
    float interpFactor;
    float hasPrevFrame;
    float dstScaleX;
    float dstScaleY;
};
Texture2D texCurr : register(t0);
Texture2D texPrev : register(t1);
SamplerState samp0 : register(s0);

float3 SrgbToLinearE(float3 s) {
    s = saturate(s);
    float3 lo = s / 12.92;
    float3 hi = pow((s + 0.055) / 1.055, 2.4);
    return lerp(lo, hi, step(0.04045, s));
}

float3 LinearToSrgbE(float3 c) {
    c = saturate(c);
    float3 lo = c * 12.92;
    float3 hi = 1.055 * pow(max(c, 1e-6), 1.0 / 2.4) - 0.055;
    return lerp(lo, hi, step(0.0031308, c));
}

float3 PqToNitsE(float3 pq) {
    const float m1 = 0.1593017578125;
    const float m2 = 78.84375;
    const float c1 = 0.8359375;
    const float c2 = 18.8515625;
    const float c3 = 18.6875;
    float3 clamped = saturate(pq);
    float3 p = pow(max(clamped, 1e-12), 1.0 / m2);
    float3 num = max(p - c1, 0.0);
    float3 den = max(c2 - c3 * p, 1e-6);
    float3 nits = 10000.0 * pow(max(num / den, 1e-12), 1.0 / m1);
    return lerp(0.0, nits, step(1e-6, clamped));
}

float3 NitsToPqE(float3 nits) {
    const float m1 = 0.1593017578125;
    const float m2 = 78.84375;
    const float c1 = 0.8359375;
    const float c2 = 18.8515625;
    const float c3 = 18.6875;
    float3 L = saturate(nits / 10000.0);
    float3 Lm1 = pow(max(L, 1e-12), m1);
    float3 num = c1 + c2 * Lm1;
    float3 den = 1.0 + c3 * Lm1;
    float3 pq = pow(saturate(num / den), m2);
    return lerp(0.0, pq, step(1e-9, L));
}

float3 RollOffHighlightsE(float3 lin) {
    lin = max(lin, 0.0);
    const float knee = 0.85;
    float peak = max(lin.r, max(lin.g, lin.b));
    if (peak <= knee) return lin;
    float over = peak - knee;
    float newPeak = knee + (1.0 - knee) * (over / (over + 0.45));
    return saturate(lin * (newPeak / max(peak, 1e-6)));
}

float Luma(float3 c) { return dot(c, float3(0.299, 0.587, 0.114)); }

float PatchSad(float2 uvCurr, float2 uvPrev, float2 px) {
    float3 c0 = texCurr.SampleLevel(samp0, uvCurr, 0).rgb;
    float3 p0 = texPrev.SampleLevel(samp0, uvPrev, 0).rgb;
    float3 c1 = texCurr.SampleLevel(samp0, uvCurr + float2(px.x * 2.0, 0.0), 0).rgb;
    float3 p1 = texPrev.SampleLevel(samp0, uvPrev + float2(px.x * 2.0, 0.0), 0).rgb;
    float3 c2 = texCurr.SampleLevel(samp0, uvCurr - float2(px.x * 2.0, 0.0), 0).rgb;
    float3 p2 = texPrev.SampleLevel(samp0, uvPrev - float2(px.x * 2.0, 0.0), 0).rgb;
    float3 c3 = texCurr.SampleLevel(samp0, uvCurr + float2(0.0, px.y * 2.0), 0).rgb;
    float3 p3 = texPrev.SampleLevel(samp0, uvPrev + float2(0.0, px.y * 2.0), 0).rgb;
    float3 c4 = texCurr.SampleLevel(samp0, uvCurr - float2(0.0, px.y * 2.0), 0).rgb;
    float3 p4 = texPrev.SampleLevel(samp0, uvPrev - float2(0.0, px.y * 2.0), 0).rgb;
    float d = dot(abs(c0 - p0), 1.0) + dot(abs(c1 - p1), 1.0) + dot(abs(c2 - p2), 1.0)
            + dot(abs(c3 - p3), 1.0) + dot(abs(c4 - p4), 1.0);
    return d / 15.0;
}

float3 SampleOpticalFlowWarped(float2 uv, float2 px) {
    float sad0 = PatchSad(uv, uv, px);
    if (sad0 < 0.014) {
        return texCurr.SampleLevel(samp0, uv, 0).rgb;
    }
    float2 bestMv = float2(0.0, 0.0);
    float bestSad = sad0;

    // Coarse 8-direction search (+/- 4 texels)
    const float2 dirs[8] = {
        float2( 1, 0), float2(-1, 0), float2( 0, 1), float2( 0,-1),
        float2( 1, 1), float2(-1, 1), float2( 1,-1), float2(-1,-1)
    };
    [unroll]
    for (int i = 0; i < 8; ++i) {
        float2 cand = dirs[i] * px * 4.0;
        float s = PatchSad(uv, saturate(uv - cand), px);
        if (s < bestSad) {
            bestSad = s;
            bestMv = cand;
        }
    }
    // Fine refinement (+/- 2 texels around best)
    [unroll]
    for (int j = 0; j < 4; ++j) {
        float2 cand = bestMv + dirs[j] * px * 2.0;
        float s = PatchSad(uv, saturate(uv - cand), px);
        if (s < bestSad) {
            bestSad = s;
            bestMv = cand;
        }
    }

    // Scene cut or high occlusion: keep crisp real frame
    if (bestSad > 0.14 || bestSad >= sad0 * 0.92) {
        return texCurr.SampleLevel(samp0, uv, 0).rgb;
    }
    float conf = saturate((sad0 - bestSad) / max(sad0, 0.025));
    float2 uvNext = clamp(uv - bestMv * (interpFactor * conf), px, 1.0 - px);
    return texCurr.SampleLevel(samp0, uvNext, 0).rgb;
}

float3 SampleEdgeLanczos(float2 uv, float2 px) {
    // FSR 1.0 EASU-inspired directional anti-ringing edge reconstruction
    float3 c  = texCurr.SampleLevel(samp0, uv, 0).rgb;
    float3 n  = texCurr.SampleLevel(samp0, uv + float2(0.0, -px.y), 0).rgb;
    float3 s  = texCurr.SampleLevel(samp0, uv + float2(0.0,  px.y), 0).rgb;
    float3 w  = texCurr.SampleLevel(samp0, uv + float2(-px.x, 0.0), 0).rgb;
    float3 e  = texCurr.SampleLevel(samp0, uv + float2( px.x, 0.0), 0).rgb;
    float3 nw = texCurr.SampleLevel(samp0, uv + float2(-px.x, -px.y), 0).rgb;
    float3 ne = texCurr.SampleLevel(samp0, uv + float2( px.x, -px.y), 0).rgb;
    float3 sw = texCurr.SampleLevel(samp0, uv + float2(-px.x,  px.y), 0).rgb;
    float3 se = texCurr.SampleLevel(samp0, uv + float2( px.x,  px.y), 0).rgb;

    float lN = Luma(n), lS = Luma(s), lW = Luma(w), lE = Luma(e);
    float gx = abs(lE - lW);
    float gy = abs(lS - lN);
    float edgeMag = saturate((gx + gy) * 3.5);
    float dirH = gx / max(gx + gy, 1e-4);

    // Directional lobe pushes contrast perpendicular to detected edge
    float3 horizSmooth = (w + e) * 0.5;
    float3 vertSmooth  = (n + s) * 0.5;
    float3 alongEdge = lerp(horizSmooth, vertSmooth, dirH);
    float3 diagAvg = (nw + ne + sw + se) * 0.25;
    float3 recon = c + (c - diagAvg) * (0.28 * edgeMag) + (alongEdge - c) * (0.08 * edgeMag);

    float3 minN = min(c, min(min(n, s), min(w, e)));
    float3 maxN = max(c, max(max(n, s), max(w, e)));
    return clamp(recon, minN, maxN);
}

float4 main(float4 pos : SV_POSITION, float2 uv : TEXCOORD0) : SV_TARGET {
    float2 px = float2(texelW, texelH);
    float3 c;
    if (interpFactor > 0.01 && hasPrevFrame > 0.5) {
        c = SampleOpticalFlowWarped(uv, px);
    } else if (upscaleEnable > 0.5) {
        c = SampleEdgeLanczos(uv, px);
    } else {
        c = texCurr.SampleLevel(samp0, uv, 0).rgb;
    }

    float3 n = texCurr.SampleLevel(samp0, uv + float2(0.0, -px.y), 0).rgb;
    float3 s = texCurr.SampleLevel(samp0, uv + float2(0.0,  px.y), 0).rgb;
    float3 w = texCurr.SampleLevel(samp0, uv + float2(-px.x, 0.0), 0).rgb;
    float3 e = texCurr.SampleLevel(samp0, uv + float2( px.x, 0.0), 0).rgb;

    // 1. Edge-preserving bilateral denoise/deblock (low-bitrate compression cleanup)
    if (denoiseStrength > 0.01) {
        float sigmaSq = lerp(0.0008, 0.012, denoiseStrength);
        float wn = exp(-dot(n - c, n - c) / sigmaSq);
        float ws = exp(-dot(s - c, s - c) / sigmaSq);
        float ww = exp(-dot(w - c, w - c) / sigmaSq);
        float we = exp(-dot(e - c, e - c) / sigmaSq);
        float wSum = 1.0 + (wn + ws + ww + we) * (0.65 * denoiseStrength);
        c = (c + (n * wn + s * ws + w * ww + e * we) * (0.65 * denoiseStrength)) / wSum;
    }

    // 2. AMD FidelityFX CAS (Contrast Adaptive Sharpening)
    if (sharpenStrength > 0.01) {
        float3 minRGB = min(c, min(min(n, s), min(w, e)));
        float3 maxRGB = max(c, max(max(n, s), max(w, e)));
        float3 rcpMax = 1.0 / max(maxRGB, 1e-4);
        float3 amp = sqrt(saturate(min(minRGB, 2.0 - maxRGB) * rcpMax));
        float peak = -lerp(0.05, 0.19, sharpenStrength);
        float3 wCas = amp * peak;
        c = saturate((c + (n + s + w + e) * wCas) / (1.0 + 4.0 * wCas));
    }

    // 3. Local micro-contrast clarity boost
    if (clarityBoost > 0.01) {
        float3 d1 = texCurr.SampleLevel(samp0, uv + float2(-px.x * 2.0, -px.y * 2.0), 0).rgb;
        float3 d2 = texCurr.SampleLevel(samp0, uv + float2( px.x * 2.0, -px.y * 2.0), 0).rgb;
        float3 d3 = texCurr.SampleLevel(samp0, uv + float2(-px.x * 2.0,  px.y * 2.0), 0).rgb;
        float3 d4 = texCurr.SampleLevel(samp0, uv + float2( px.x * 2.0,  px.y * 2.0), 0).rgb;
        float3 localAvg = (d1 + d2 + d3 + d4) * 0.25;
        c = saturate(c + (c - localAvg) * (clarityBoost * 0.26));
    }

    if (quadMode == 1) {
        return float4(saturate(c), 1.0);
    }
    if (quadMode == 2) {
        float refNits = max(sdrRefNits, 80.0);
        float3 bt2020 = PqToNitsE(c) / refNits;
        float3 lin709;
        lin709.r = dot(bt2020, float3( 1.660491, -0.587641, -0.072850));
        lin709.g = dot(bt2020, float3(-0.124550,  1.132900, -0.008349));
        lin709.b = dot(bt2020, float3(-0.018151, -0.100579,  1.118730));
        return float4(LinearToSrgbE(RollOffHighlightsE(max(lin709, 0.0))), 1.0);
    }
    if (quadMode == 3) {
        float3 lin709 = SrgbToLinearE(c) * max(sdrRefNits, 80.0);
        float3 lin2020;
        lin2020.r = dot(lin709, float3(0.6274040, 0.3292830, 0.0433130));
        lin2020.g = dot(lin709, float3(0.0690970, 0.9195400, 0.0113620));
        lin2020.b = dot(lin709, float3(0.0163916, 0.0880132, 0.8955950));
        return float4(NitsToPqE(max(lin2020, 0.0)), 1.0);
    }
    return float4(saturate(c), 1.0);
}
)";

        struct CbQuadData
        {
            uint32_t quadMode;
            float sdrRefNits;
            float pad[2];
        };

        struct CbEnhanceData
        {
            uint32_t quadMode;
            float sdrRefNits;
            float texelW;
            float texelH;
            float upscaleEnable;
            float sharpenStrength;
            float clarityBoost;
            float denoiseStrength;
            float interpFactor;
            float hasPrevFrame;
            float dstScaleX;
            float dstScaleY;
        };

        const std::vector<uint8_t>& GetQuadVsBytecode()
        {
            static std::vector<uint8_t> bytecode;
            static std::once_flag once;
            std::call_once(once, []()
            {
                ComPtr<ID3DBlob> blob, err;
                if (SUCCEEDED(D3DCompile(kQuadVsSource, strlen(kQuadVsSource), nullptr, nullptr, nullptr,
                    "main", "vs_5_0", 0, 0, &blob, &err)) && blob)
                {
                    const auto* p = static_cast<const uint8_t*>(blob->GetBufferPointer());
                    bytecode.assign(p, p + blob->GetBufferSize());
                }
            });
            return bytecode;
        }

        const std::vector<uint8_t>& GetQuadPsBytecode()
        {
            static std::vector<uint8_t> bytecode;
            static std::once_flag once;
            std::call_once(once, []()
            {
                ComPtr<ID3DBlob> blob, err;
                if (SUCCEEDED(D3DCompile(kQuadPsSource, strlen(kQuadPsSource), nullptr, nullptr, nullptr,
                    "main", "ps_5_0", 0, 0, &blob, &err)) && blob)
                {
                    const auto* p = static_cast<const uint8_t*>(blob->GetBufferPointer());
                    bytecode.assign(p, p + blob->GetBufferSize());
                }
            });
            return bytecode;
        }

        const std::vector<uint8_t>& GetEnhancePsBytecode()
        {
            static std::vector<uint8_t> bytecode;
            static std::once_flag once;
            std::call_once(once, []()
            {
                ComPtr<ID3DBlob> blob, err;
                HRESULT hr = D3DCompile(kEnhancePsSource, strlen(kEnhancePsSource), nullptr, nullptr, nullptr,
                    "main", "ps_5_0", D3DCOMPILE_OPTIMIZATION_LEVEL3, 0, &blob, &err);
                if (SUCCEEDED(hr) && blob)
                {
                    const auto* p = static_cast<const uint8_t*>(blob->GetBufferPointer());
                    bytecode.assign(p, p + blob->GetBufferSize());
                }
                else if (err)
                {
                    OSM_LOG_ERROR("Enhance HLSL compile failed: %s",
                                  static_cast<const char*>(err->GetBufferPointer()));
                }
            });
            return bytecode;
        }

        DXGI_HDR_METADATA_HDR10 BuildStandardHdr10Metadata()
        {
            DXGI_HDR_METADATA_HDR10 meta{};
            meta.RedPrimary[0] = 35400;
            meta.RedPrimary[1] = 14600;
            meta.GreenPrimary[0] = 8500;
            meta.GreenPrimary[1] = 39850;
            meta.BluePrimary[0] = 6550;
            meta.BluePrimary[1] = 2300;
            meta.WhitePoint[0] = 15635;
            meta.WhitePoint[1] = 16450;
            meta.MaxMasteringLuminance = 1000;
            meta.MinMasteringLuminance = 50;
            meta.MaxContentLightLevel = 1000;
            meta.MaxFrameAverageLightLevel = 400;
            return meta;
        }

        HWND FindUiThreadAnchorWindow()
        {
            DWORD tid = GetCurrentThreadId();
            HWND active = GetActiveWindow();
            if (active && IsWindowVisible(active)) return active;
            HWND fg = GetForegroundWindow();
            if (fg && GetWindowThreadProcessId(fg, nullptr) == tid && IsWindowVisible(fg)) return fg;
            HWND best = nullptr;
            EnumThreadWindows(tid, [](HWND hwnd, LPARAM lp) -> BOOL
            {
                if (IsWindowVisible(hwnd))
                {
                    RECT rc{};
                    if (GetWindowRect(hwnd, &rc) && (rc.right - rc.left) > 200 && (rc.bottom - rc.top) > 150)
                    {
                        *reinterpret_cast<HWND*>(lp) = hwnd;
                        return FALSE;
                    }
                }
                return TRUE;
            }, reinterpret_cast<LPARAM>(&best));
            return best;
        }
    }

    ClientVideoDecoder::~ClientVideoDecoder()
    {
        Shutdown();
    }

    void ClientVideoDecoder::Shutdown()
    {
        std::lock_guard<std::mutex> lock(m_RenderMutex);

        if (m_SwsCtx)
        {
            sws_freeContext(m_SwsCtx);
            m_SwsCtx = nullptr;
        }
        if (m_Pkt) av_packet_free(&m_Pkt);
        if (m_SwFrame) av_frame_free(&m_SwFrame);
        if (m_Frame) av_frame_free(&m_Frame);
        if (m_CodecCtx) avcodec_free_context(&m_CodecCtx);
        if (m_HwDeviceCtx) av_buffer_unref(&m_HwDeviceCtx);
        m_HwDecodeContext.Reset();
        m_HwDecodeDevice.Reset();
        m_DecodeOnSeparateGpu = false;
        m_ActiveDecodeGpuName.clear();
        m_ActiveRenderGpuId.clear();
        m_ActiveRenderGpuName.clear();
        m_ActiveRenderGpuLuid = {};

        m_BgBrush.Reset();
        m_TextBrush.Reset();
        m_D2DRenderTarget.Reset();
        m_TextFormat.Reset();
        m_DWriteFactory.Reset();
        m_D2DFactory.Reset();

        m_BgraSrv.Reset();
        m_BgraTex.Reset();
        m_BgraTexFmt = DXGI_FORMAT_UNKNOWN;
        m_BgraTexW = 0;
        m_BgraTexH = 0;
        m_LastHwTex.Reset();
        m_LastHwW = 0;
        m_LastHwH = 0;
        m_LastHwFmt = DXGI_FORMAT_UNKNOWN;
        m_LastHwHdr = false;
        m_LastSrcHdr = false;
        m_HasLastFrame = false;
        m_LastWasHw = false;
        m_NeedsKeyframe = true;
        m_ConsecutiveNoOutput = 0;
        m_Sampler.Reset();
        m_QuadCb.Reset();
        m_EnhanceCb.Reset();
        m_EnhancePS.Reset();
        m_PS.Reset();
        m_VS.Reset();
        for (int i = 0; i < 2; ++i)
        {
            m_EnhanceVpOutView[i].Reset();
            m_EnhanceSrv[i].Reset();
            m_EnhanceTex[i].Reset();
        }
        m_EnhanceW = 0;
        m_EnhanceH = 0;
        m_EnhanceFmt = DXGI_FORMAT_UNKNOWN;
        m_EnhancePrevValid = false;
        m_InterpPendingForFrame = false;
        m_CpuWorkBuf.clear();
        m_CpuOutBuf.clear();
        m_CpuPrevBuf.clear();
        m_CpuBufW = 0;
        m_CpuBufH = 0;
        m_CpuPrevValid = false;
        m_SwapChainIsHdr = false;
        m_ClientOutputIsHdr = false;
        m_ClientSdrWhiteScale = 1.0f;
        m_LastClientHdrQueryMs = 0;
        m_AnchorHwnd = nullptr;

        m_BackbufferVpOutView.Reset();
        for (int i = 0; i < 2; ++i)
        {
            m_EnhanceVpOutView[i].Reset();
            m_EnhanceSrv[i].Reset();
            m_EnhanceTex[i].Reset();
        }
        m_EnhanceW = 0;
        m_EnhanceH = 0;
        m_EnhanceFmt = DXGI_FORMAT_UNKNOWN;
        m_EnhancePrevValid = false;
        m_EnhanceCb.Reset();
        m_EnhancePS.Reset();
        m_Vp.Reset();
        m_VpEnum.Reset();
        m_VideoContext.Reset();
        m_VideoDevice.Reset();

        m_BackbufferRtv.Reset();
        if (m_IsComposition && m_PanelUnk)
        {
            ComPtr<ISwapChainPanelNativeWinUI3> panelNative;
            if (SUCCEEDED(m_PanelUnk.As(&panelNative)) && panelNative)
            {
                panelNative->SetSwapChain(nullptr);
            }
        }
        m_PanelUnk.Reset();
        m_SwapChain.Reset();
        m_Factory.Reset();
        m_Context.Reset();
        m_Device.Reset();
    }

    std::vector<ClientVideoDecoder::RenderDeviceCandidate> ClientVideoDecoder::BuildRenderDeviceCandidates() const
    {
        std::vector<RenderDeviceCandidate> candidates;
        const auto compliantGpus = EnumerateCompliantGpus();
        const bool preferHwDecode = (m_DecoderPref != 2);
        const std::string trimmedPref = TrimAscii(m_PreferredGpuId);
        const bool hasCustomPref = !IsAutoGpuId(trimmedPref);

        auto appendGpu = [&](const GpuAdapterRecord& g, bool isUserPreferred)
        {
            const bool dup = std::any_of(candidates.begin(), candidates.end(), [&](const RenderDeviceCandidate& x)
            {
                return !x.useDefaultAdapter && LuidsEqual(x.luid, g.luid);
            });
            if (dup) return;
            RenderDeviceCandidate c{};
            c.useDefaultAdapter = false;
            c.isUserPreferred = isUserPreferred;
            c.supportsHardwareDecode = g.supportsHardwareDecode;
            c.luid = g.luid;
            c.id = g.id;
            c.name = g.name;
            candidates.push_back(std::move(c));
        };

        if (hasCustomPref)
        {
            if (!IsValidGpuIdFormat(trimmedPref))
            {
                OSM_LOG_WARN(
                    "ClientVideoDecoder: preferred GPU ID '%s' does not match valid specification; automatically falling back to available GPU",
                    trimmedPref.c_str());
            }
            else if (const GpuAdapterRecord* matched = FindGpuById(compliantGpus, trimmedPref))
            {
                if (preferHwDecode && !matched->supportsHardwareDecode)
                {
                    OSM_LOG_WARN(
                        "ClientVideoDecoder: preferred GPU '%s' (%s) does not support D3D11 hardware video decoding; trying compliant hardware decode GPUs first",
                        matched->name.c_str(), matched->id.c_str());
                    for (const auto& g : compliantGpus)
                    {
                        if (g.supportsHardwareDecode) appendGpu(g, false);
                    }
                    appendGpu(*matched, true);
                }
                else
                {
                    appendGpu(*matched, true);
                }
            }
            else
            {
                OSM_LOG_WARN(
                    "ClientVideoDecoder: preferred GPU '%s' is unavailable or non-compliant; automatically falling back to available GPU",
                    trimmedPref.c_str());
            }

            if (preferHwDecode)
            {
                for (const auto& g : compliantGpus)
                {
                    if (g.supportsHardwareDecode) appendGpu(g, false);
                }
            }
            for (const auto& g : compliantGpus)
            {
                appendGpu(g, false);
            }

            RenderDeviceCandidate fallbackDefault{};
            fallbackDefault.useDefaultAdapter = true;
            fallbackDefault.name = "System Default";
            candidates.push_back(std::move(fallbackDefault));
            return candidates;
        }

        // Auto mode: prioritize system default hardware GPU first, then other compliant GPUs if needed.
        RenderDeviceCandidate sysDefault{};
        sysDefault.useDefaultAdapter = true;
        sysDefault.name = "System Default";
        candidates.push_back(std::move(sysDefault));

        if (preferHwDecode)
        {
            for (const auto& g : compliantGpus)
            {
                if (g.supportsHardwareDecode) appendGpu(g, false);
            }
        }
        for (const auto& g : compliantGpus)
        {
            appendGpu(g, false);
        }
        return candidates;
    }

    void ClientVideoDecoder::ResetD3DDeviceResources()
    {
        m_BgBrush.Reset();
        m_TextBrush.Reset();
        m_D2DRenderTarget.Reset();
        m_TextFormat.Reset();
        m_DWriteFactory.Reset();
        m_D2DFactory.Reset();
        m_BackbufferVpOutView.Reset();
        for (int i = 0; i < 2; ++i)
        {
            m_EnhanceVpOutView[i].Reset();
            m_EnhanceSrv[i].Reset();
            m_EnhanceTex[i].Reset();
        }
        m_EnhanceW = 0;
        m_EnhanceH = 0;
        m_EnhanceFmt = DXGI_FORMAT_UNKNOWN;
        m_EnhancePrevValid = false;
        m_EnhanceCb.Reset();
        m_EnhancePS.Reset();
        m_Vp.Reset();
        m_VpEnum.Reset();
        m_VideoContext.Reset();
        m_VideoDevice.Reset();
        m_BackbufferRtv.Reset();
        if (m_IsComposition && m_PanelUnk)
        {
            ComPtr<ISwapChainPanelNativeWinUI3> panelNative;
            if (SUCCEEDED(m_PanelUnk.As(&panelNative)) && panelNative)
            {
                panelNative->SetSwapChain(nullptr);
            }
        }
        m_SwapChain.Reset();
        m_Factory.Reset();
        m_Context.Reset();
        m_Device.Reset();
        m_SwapChainIsHdr = false;
        m_ActiveRenderGpuLuid = {};
        m_ActiveRenderGpuId.clear();
        m_ActiveRenderGpuName.clear();
    }

    bool ClientVideoDecoder::CreateD3DDeviceForCandidate(const RenderDeviceCandidate& cand, bool requireVideoSupport)
    {
        ResetD3DDeviceResources();

        std::string resolvedName;
        LUID resolvedLuid{};
        bool ok = false;
        if (cand.useDefaultAdapter)
        {
            ok = CreateD3D11DeviceForDefaultHardware(
                requireVideoSupport, m_Device, m_Context, &resolvedLuid, &resolvedName);
        }
        else
        {
            ok = CreateD3D11DeviceForLuid(
                cand.luid, requireVideoSupport, m_Device, m_Context, &resolvedName);
            resolvedLuid = cand.luid;
        }
        if (!ok || !m_Device || !m_Context)
        {
            return false;
        }

        ComPtr<IDXGIDevice> dxgiDevice;
        ComPtr<IDXGIAdapter> adapter;
        if (FAILED(m_Device.As(&dxgiDevice)) ||
            FAILED(dxgiDevice->GetAdapter(&adapter)) ||
            FAILED(adapter->GetParent(IID_PPV_ARGS(&m_Factory))))
        {
            ResetD3DDeviceResources();
            return false;
        }

        ComPtr<IDXGIDevice1> dxgiDevice1;
        if (SUCCEEDED(m_Device.As(&dxgiDevice1)) && dxgiDevice1)
        {
            dxgiDevice1->SetMaximumFrameLatency(1);
        }

        m_Device.As(&m_VideoDevice);
        m_Context.As(&m_VideoContext);
        m_ActiveRenderGpuLuid = resolvedLuid;
        m_ActiveRenderGpuId = cand.id;
        m_ActiveRenderGpuName = !resolvedName.empty() ? resolvedName : cand.name;

        // Embedded WinUI3 sessions render OSD in XAML; skip creating D2D/DWrite factories
        // and loading system fonts when running in Composition mode (~25-50ms faster startup).
        if (!m_IsComposition)
        {
            D2D1CreateFactory(D2D1_FACTORY_TYPE_SINGLE_THREADED, m_D2DFactory.GetAddressOf());
            DWriteCreateFactory(DWRITE_FACTORY_TYPE_SHARED, __uuidof(IDWriteFactory),
                                reinterpret_cast<IUnknown**>(m_DWriteFactory.GetAddressOf()));
            if (m_DWriteFactory)
            {
                m_DWriteFactory->CreateTextFormat(
                    L"Consolas", nullptr, DWRITE_FONT_WEIGHT_SEMI_BOLD, DWRITE_FONT_STYLE_NORMAL,
                    DWRITE_FONT_STRETCH_NORMAL,
                    13.0f, L"en-us", &m_TextFormat);
            }
        }
        return true;
    }

    bool ClientVideoDecoder::InitializeRenderer(HWND hwnd, bool enableVsync, int decoderPreference,
                                                const std::string& preferredGpuId)
    {
        std::lock_guard<std::mutex> lock(m_RenderMutex);
        m_Hwnd = hwnd;
        m_IsComposition = false;
        m_Vsync.store(enableVsync);
        m_DecoderPref = decoderPreference;
        m_PreferredGpuId = TrimAscii(preferredGpuId);

        RECT rc{};
        if (GetClientRect(hwnd, &rc))
        {
            m_WindowWidth = std::max(1L, rc.right - rc.left);
            m_WindowHeight = std::max(1L, rc.bottom - rc.top);
        }

        if (!InitD3D11Hwnd(hwnd))
        {
            return false;
        }
        InitQuadRenderer();

        m_Frame = av_frame_alloc();
        m_SwFrame = av_frame_alloc();
        m_Pkt = av_packet_alloc();

        if (m_BackbufferRtv && m_SwapChain)
        {
            const float black[4] = {0.04f, 0.04f, 0.06f, 1.0f};
            m_Context->ClearRenderTargetView(m_BackbufferRtv.Get(), black);
            m_SwapChain->Present(0, 0);
        }

        return true;
    }

    bool ClientVideoDecoder::InitializeCompositionRenderer(
        IUnknown* swapChainPanelUnk,
        int widthPx,
        int heightPx,
        float dpiScale,
        bool enableVsync,
        int decoderPreference,
        bool enableHdr,
        const std::string& preferredGpuId)
    {
        if (!swapChainPanelUnk) return false;
        std::lock_guard<std::mutex> lock(m_RenderMutex);

        m_Hwnd = nullptr;
        m_AnchorHwnd = FindUiThreadAnchorWindow();
        m_IsComposition = true;
        m_DpiScale = std::max(0.5f, dpiScale);
        m_WindowWidth = std::max(64, widthPx);
        m_WindowHeight = std::max(64, heightPx);
        m_Vsync.store(enableVsync);
        m_DecoderPref = decoderPreference;
        m_PreferredGpuId = TrimAscii(preferredGpuId);
        m_WantHdr.store(enableHdr);
        m_LastSrcHdr = false;
        RefreshClientHdrState(true);

        if (!InitD3D11Composition(swapChainPanelUnk, false))
        {
            return false;
        }
        InitQuadRenderer();

        m_Frame = av_frame_alloc();
        m_SwFrame = av_frame_alloc();
        m_Pkt = av_packet_alloc();

        if (m_BackbufferRtv && m_SwapChain)
        {
            const float black[4] = {0.043f, 0.051f, 0.071f, 1.0f};
            m_Context->ClearRenderTargetView(m_BackbufferRtv.Get(), black);
            m_SwapChain->Present(0, 0);
        }

        return true;
    }

    bool ClientVideoDecoder::InitD3D11Hwnd(HWND hwnd)
    {
        const auto candidates = BuildRenderDeviceCandidates();
        const bool hasCustomPref = !IsAutoGpuId(m_PreferredGpuId);
        const bool preferHw = (m_DecoderPref != 2);

        for (int pass = 0; pass < 2; ++pass)
        {
            const bool requireVideo = (pass == 0) && preferHw;
            if (pass == 1 && !preferHw) break;

            for (const auto& cand : candidates)
            {
                if (!CreateD3DDeviceForCandidate(cand, requireVideo))
                {
                    continue;
                }

                DXGI_SWAP_CHAIN_DESC1 scDesc{};
                scDesc.Width = static_cast<UINT>(m_WindowWidth);
                scDesc.Height = static_cast<UINT>(m_WindowHeight);
                scDesc.Format = DXGI_FORMAT_B8G8R8A8_UNORM;
                scDesc.SampleDesc.Count = 1;
                scDesc.BufferUsage = DXGI_USAGE_RENDER_TARGET_OUTPUT;
                scDesc.BufferCount = 2;
                scDesc.SwapEffect = DXGI_SWAP_EFFECT_FLIP_DISCARD;

                HRESULT hr = m_Factory->CreateSwapChainForHwnd(m_Device.Get(), hwnd, &scDesc, nullptr, nullptr,
                                                               &m_SwapChain);
                if (FAILED(hr))
                {
                    OSM_LOG_WARN("CreateSwapChainForHwnd failed on GPU '%s': 0x%08X; trying fallback",
                                 m_ActiveRenderGpuName.c_str(), hr);
                    ResetD3DDeviceResources();
                    continue;
                }

                m_Factory->MakeWindowAssociation(hwnd, DXGI_MWA_NO_ALT_ENTER);

                ComPtr<ID3D11Texture2D> backbuffer;
                if (FAILED(m_SwapChain->GetBuffer(0, IID_PPV_ARGS(&backbuffer))) ||
                    FAILED(m_Device->CreateRenderTargetView(backbuffer.Get(), nullptr, &m_BackbufferRtv)))
                {
                    ResetD3DDeviceResources();
                    continue;
                }

                if (hasCustomPref && !cand.isUserPreferred)
                {
                    OSM_LOG_WARN("ClientVideoDecoder fell back to GPU '%s' (preferred '%s' unavailable/unsupported)",
                                 m_ActiveRenderGpuName.c_str(), m_PreferredGpuId.c_str());
                }
                else
                {
                    OSM_LOG_INFO("ClientVideoDecoder HWND renderer initialized on GPU: %s",
                                 m_ActiveRenderGpuName.c_str());
                }
                return true;
            }
        }

        OSM_LOG_ERROR("ClientVideoDecoder failed to initialize HWND D3D11 renderer on any GPU");
        return false;
    }

    bool ClientVideoDecoder::InitD3D11Composition(IUnknown* panelUnk, bool hdr)
    {
        m_PanelUnk = panelUnk;
        ComPtr<ISwapChainPanelNativeWinUI3> panelNative;
        HRESULT hrQi = m_PanelUnk.As(&panelNative);
        if (FAILED(hrQi) || !panelNative)
        {
            OSM_LOG_ERROR("SwapChainPanel does not implement ISwapChainPanelNative (WinUI3): 0x%08X", hrQi);
            return false;
        }

        const auto candidates = BuildRenderDeviceCandidates();
        const bool hasCustomPref = !IsAutoGpuId(m_PreferredGpuId);
        const bool preferHw = (m_DecoderPref != 2);

        for (int pass = 0; pass < 2; ++pass)
        {
            const bool requireVideo = (pass == 0) && preferHw;
            if (pass == 1 && !preferHw) break;

            for (const auto& cand : candidates)
            {
                if (!CreateD3DDeviceForCandidate(cand, requireVideo))
                {
                    continue;
                }

                bool tryHdr = hdr;
                DXGI_SWAP_CHAIN_DESC1 scDesc{};
                scDesc.Width = static_cast<UINT>(m_WindowWidth);
                scDesc.Height = static_cast<UINT>(m_WindowHeight);
                scDesc.Format = tryHdr ? DXGI_FORMAT_R10G10B10A2_UNORM : DXGI_FORMAT_B8G8R8A8_UNORM;
                scDesc.SampleDesc.Count = 1;
                scDesc.BufferUsage = DXGI_USAGE_RENDER_TARGET_OUTPUT;
                scDesc.BufferCount = 2;
                scDesc.Scaling = DXGI_SCALING_STRETCH;
                scDesc.SwapEffect = DXGI_SWAP_EFFECT_FLIP_DISCARD;
                scDesc.AlphaMode = DXGI_ALPHA_MODE_IGNORE;

                HRESULT hr = m_Factory->CreateSwapChainForComposition(m_Device.Get(), &scDesc, nullptr, &m_SwapChain);
                if (FAILED(hr) && tryHdr)
                {
                    scDesc.Format = DXGI_FORMAT_B8G8R8A8_UNORM;
                    hr = m_Factory->CreateSwapChainForComposition(m_Device.Get(), &scDesc, nullptr, &m_SwapChain);
                    tryHdr = false;
                }
                if (FAILED(hr) || !m_SwapChain)
                {
                    OSM_LOG_WARN("CreateSwapChainForComposition failed on GPU '%s': 0x%08X; trying fallback",
                                 m_ActiveRenderGpuName.c_str(), hr);
                    ResetD3DDeviceResources();
                    continue;
                }

                m_SwapChainIsHdr = false;
                ComPtr<IDXGISwapChain3> sc3;
                if (tryHdr && SUCCEEDED(m_SwapChain.As(&sc3)))
                {
                    UINT support = 0;
                    if (SUCCEEDED(sc3->CheckColorSpaceSupport(DXGI_COLOR_SPACE_RGB_FULL_G2084_NONE_P2020, &support)) &&
                        (support & DXGI_SWAP_CHAIN_COLOR_SPACE_SUPPORT_FLAG_PRESENT))
                    {
                        if (SUCCEEDED(sc3->SetColorSpace1(DXGI_COLOR_SPACE_RGB_FULL_G2084_NONE_P2020)))
                        {
                            m_SwapChainIsHdr = true;
                        }
                    }
                }

                ComPtr<IDXGISwapChain2> sc2;
                if (SUCCEEDED(m_SwapChain.As(&sc2)))
                {
                    DXGI_MATRIX_3X2_F scale{};
                    scale._11 = 1.0f / m_DpiScale;
                    scale._22 = 1.0f / m_DpiScale;
                    sc2->SetMatrixTransform(&scale);
                }

                hr = panelNative->SetSwapChain(m_SwapChain.Get());
                if (FAILED(hr))
                {
                    OSM_LOG_WARN("ISwapChainPanelNative::SetSwapChain failed on GPU '%s': 0x%08X; trying fallback",
                                 m_ActiveRenderGpuName.c_str(), hr);
                    ResetD3DDeviceResources();
                    continue;
                }

                ComPtr<ID3D11Texture2D> backbuffer;
                if (FAILED(m_SwapChain->GetBuffer(0, IID_PPV_ARGS(&backbuffer))) ||
                    FAILED(m_Device->CreateRenderTargetView(backbuffer.Get(), nullptr, &m_BackbufferRtv)))
                {
                    ResetD3DDeviceResources();
                    continue;
                }

                if (hasCustomPref && !cand.isUserPreferred)
                {
                    OSM_LOG_WARN(
                        "ClientVideoDecoder fell back to GPU '%s' (preferred '%s' unavailable/unsupported)",
                        m_ActiveRenderGpuName.c_str(), m_PreferredGpuId.c_str());
                }
                else
                {
                    OSM_LOG_INFO("ClientVideoDecoder Composition renderer initialized on GPU: %s",
                                 m_ActiveRenderGpuName.c_str());
                }
                return true;
            }
        }

        OSM_LOG_ERROR("ClientVideoDecoder failed to initialize Composition D3D11 renderer on any GPU");
        return false;
    }

    bool ClientVideoDecoder::InitQuadRenderer()
    {
        if (!m_Device) return false;
        const auto& vsBytes = GetQuadVsBytecode();
        const auto& psBytes = GetQuadPsBytecode();
        if (vsBytes.empty() || psBytes.empty())
        {
            return false;
        }
        if (FAILED(m_Device->CreateVertexShader(vsBytes.data(), vsBytes.size(), nullptr, &m_VS)) ||
            FAILED(m_Device->CreatePixelShader(psBytes.data(), psBytes.size(), nullptr, &m_PS)))
        {
            return false;
        }

        D3D11_SAMPLER_DESC sampDesc{};
        sampDesc.Filter = D3D11_FILTER_MIN_MAG_MIP_LINEAR;
        sampDesc.AddressU = D3D11_TEXTURE_ADDRESS_CLAMP;
        sampDesc.AddressV = D3D11_TEXTURE_ADDRESS_CLAMP;
        sampDesc.AddressW = D3D11_TEXTURE_ADDRESS_CLAMP;
        m_Device->CreateSamplerState(&sampDesc, &m_Sampler);

        D3D11_BUFFER_DESC cbd{};
        cbd.ByteWidth = sizeof(CbQuadData);
        cbd.Usage = D3D11_USAGE_DYNAMIC;
        cbd.BindFlags = D3D11_BIND_CONSTANT_BUFFER;
        cbd.CPUAccessFlags = D3D11_CPU_ACCESS_WRITE;
        m_Device->CreateBuffer(&cbd, nullptr, &m_QuadCb);

        const auto& enhancePsBytes = GetEnhancePsBytecode();
        if (!enhancePsBytes.empty())
        {
            m_Device->CreatePixelShader(enhancePsBytes.data(), enhancePsBytes.size(), nullptr, &m_EnhancePS);
            D3D11_BUFFER_DESC ecbd{};
            ecbd.ByteWidth = sizeof(CbEnhanceData);
            ecbd.Usage = D3D11_USAGE_DYNAMIC;
            ecbd.BindFlags = D3D11_BIND_CONSTANT_BUFFER;
            ecbd.CPUAccessFlags = D3D11_CPU_ACCESS_WRITE;
            m_Device->CreateBuffer(&ecbd, nullptr, &m_EnhanceCb);
        }
        return true;
    }

    void ClientVideoDecoder::RefreshClientHdrState(bool force)
    {
        if (!force && !m_WantHdr.load(std::memory_order_relaxed) && !m_SwapChainIsHdr)
        {
            return;
        }
        uint64_t nowMs = NowMillis();
        if (!force && m_LastClientHdrQueryMs != 0 && (nowMs - m_LastClientHdrQueryMs) < 4000)
        {
            return;
        }
        m_LastClientHdrQueryMs = nowMs;

        HWND refHwnd = (m_Hwnd && IsWindow(m_Hwnd))
                           ? m_Hwnd
                           : ((m_AnchorHwnd && IsWindow(m_AnchorHwnd)) ? m_AnchorHwnd : nullptr);
        HMONITOR mon = refHwnd
                           ? MonitorFromWindow(refHwnd, MONITOR_DEFAULTTONEAREST)
                           : MonitorFromPoint(POINT{0, 0}, MONITOR_DEFAULTTOPRIMARY);

        MONITORINFOEXW mi{};
        mi.cbSize = sizeof(mi);
        if (!mon || !GetMonitorInfoW(mon, &mi))
        {
            m_ClientOutputIsHdr = false;
            m_ClientSdrWhiteScale = 1.0f;
            return;
        }

        bool hdrEnabled = false;
        float sdrScale = 1.0f;
        bool resolvedByDc = false;

        UINT32 numPaths = 0, numModes = 0;
        if (GetDisplayConfigBufferSizes(QDC_ONLY_ACTIVE_PATHS, &numPaths, &numModes) == ERROR_SUCCESS && numPaths > 0)
        {
            std::vector<DISPLAYCONFIG_PATH_INFO> paths(numPaths);
            std::vector<DISPLAYCONFIG_MODE_INFO> modes(numModes);
            if (QueryDisplayConfig(QDC_ONLY_ACTIVE_PATHS, &numPaths, paths.data(), &numModes, modes.data(), nullptr) ==
                ERROR_SUCCESS)
            {
                for (UINT32 i = 0; i < numPaths; ++i)
                {
                    DISPLAYCONFIG_SOURCE_DEVICE_NAME srcName{};
                    srcName.header.type = DISPLAYCONFIG_DEVICE_INFO_GET_SOURCE_NAME;
                    srcName.header.size = sizeof(srcName);
                    srcName.header.adapterId = paths[i].sourceInfo.adapterId;
                    srcName.header.id = paths[i].sourceInfo.id;
                    if (DisplayConfigGetDeviceInfo(&srcName.header) != ERROR_SUCCESS) continue;

                    if (_wcsicmp(srcName.viewGdiDeviceName, mi.szDevice) == 0)
                    {
                        DISPLAYCONFIG_GET_ADVANCED_COLOR_INFO advInfo{};
                        advInfo.header.type = DISPLAYCONFIG_DEVICE_INFO_GET_ADVANCED_COLOR_INFO;
                        advInfo.header.size = sizeof(advInfo);
                        advInfo.header.adapterId = paths[i].targetInfo.adapterId;
                        advInfo.header.id = paths[i].targetInfo.id;
                        if (DisplayConfigGetDeviceInfo(&advInfo.header) == ERROR_SUCCESS)
                        {
                            hdrEnabled = (advInfo.advancedColorEnabled != 0) && (advInfo.wideColorEnforced == 0);
                            resolvedByDc = true;
                        }

                        DISPLAYCONFIG_SDR_WHITE_LEVEL whiteLevel{};
                        whiteLevel.header.type = DISPLAYCONFIG_DEVICE_INFO_GET_SDR_WHITE_LEVEL;
                        whiteLevel.header.size = sizeof(whiteLevel);
                        whiteLevel.header.adapterId = paths[i].targetInfo.adapterId;
                        whiteLevel.header.id = paths[i].targetInfo.id;
                        if (DisplayConfigGetDeviceInfo(&whiteLevel.header) == ERROR_SUCCESS && whiteLevel.SDRWhiteLevel
                            >= 1000)
                        {
                            sdrScale = std::clamp(static_cast<float>(whiteLevel.SDRWhiteLevel) / 1000.0f, 1.0f, 12.5f);
                        }
                        else if (hdrEnabled)
                        {
                            sdrScale = 2.5f;
                        }
                        break;
                    }
                }
            }
        }

        if (!resolvedByDc && m_Factory)
        {
            for (UINT a = 0; !resolvedByDc; ++a)
            {
                ComPtr<IDXGIAdapter> adapter;
                if (m_Factory->EnumAdapters(a, &adapter) == DXGI_ERROR_NOT_FOUND) break;
                for (UINT o = 0;; ++o)
                {
                    ComPtr<IDXGIOutput> output;
                    if (adapter->EnumOutputs(o, &output) == DXGI_ERROR_NOT_FOUND) break;
                    ComPtr<IDXGIOutput6> output6;
                    if (SUCCEEDED(output.As(&output6)) && output6)
                    {
                        DXGI_OUTPUT_DESC1 d1{};
                        if (SUCCEEDED(output6->GetDesc1(&d1)) && _wcsicmp(d1.DeviceName, mi.szDevice) == 0)
                        {
                            hdrEnabled = (d1.ColorSpace == DXGI_COLOR_SPACE_RGB_FULL_G2084_NONE_P2020 ||
                                d1.ColorSpace == DXGI_COLOR_SPACE_RGB_FULL_G10_NONE_P709);
                            sdrScale = hdrEnabled ? std::max(1.0f, d1.MaxLuminance / 80.0f * 0.25f) : 1.0f;
                            resolvedByDc = true;
                            break;
                        }
                    }
                }
            }
        }

        m_ClientOutputIsHdr = hdrEnabled;
        m_ClientSdrWhiteScale = sdrScale;
    }

    void ClientVideoDecoder::ApplySwapChainHdrMetadata(bool enableHdrMeta)
    {
        if (!m_SwapChain) return;
        ComPtr<IDXGISwapChain4> sc4;
        if (FAILED(m_SwapChain.As(&sc4)) || !sc4) return;
        if (!enableHdrMeta)
        {
            sc4->SetHDRMetaData(DXGI_HDR_METADATA_TYPE_NONE, 0, nullptr);
            return;
        }
        DXGI_HDR_METADATA_HDR10 meta = BuildStandardHdr10Metadata();
        sc4->SetHDRMetaData(DXGI_HDR_METADATA_TYPE_HDR10, sizeof(meta), &meta);
    }

    bool ClientVideoDecoder::InitVideoProcessor(int srcW, int srcH, DXGI_FORMAT srcFmt, bool srcHdr)
    {
        if (!m_VideoDevice || !m_VideoContext) return false;
        if (m_Vp && m_VpSrcW == srcW && m_VpSrcH == srcH && m_VpSrcFmt == srcFmt &&
            m_VpSrcHdr == srcHdr && m_VpOutputHdr == m_SwapChainIsHdr)
        {
            return true;
        }

        m_BackbufferVpOutView.Reset();
        m_EnhanceVpOutView[0].Reset();
        m_EnhanceVpOutView[1].Reset();
        m_Vp.Reset();
        m_VpEnum.Reset();

        D3D11_VIDEO_PROCESSOR_CONTENT_DESC content{};
        content.InputFrameFormat = D3D11_VIDEO_FRAME_FORMAT_PROGRESSIVE;
        content.InputWidth = static_cast<UINT>(srcW);
        content.InputHeight = static_cast<UINT>(srcH);
        content.OutputWidth = static_cast<UINT>(std::max(1, m_WindowWidth));
        content.OutputHeight = static_cast<UINT>(std::max(1, m_WindowHeight));
        content.Usage = D3D11_VIDEO_USAGE_OPTIMAL_SPEED;

        if (FAILED(m_VideoDevice->CreateVideoProcessorEnumerator(&content, &m_VpEnum)) ||
            FAILED(m_VideoDevice->CreateVideoProcessor(m_VpEnum.Get(), 0, &m_Vp)))
        {
            return false;
        }

        m_VideoContext->VideoProcessorSetStreamAutoProcessingMode(m_Vp.Get(), 0, FALSE);
        // Explicitly disable hidden GPU driver post-processing filters (Intel/NVIDIA VSR,
        // edge enhancement, noise reduction, anamorphic scaling) so AI-Off mode is 100% raw native output.
        m_VideoContext->VideoProcessorSetStreamFilter(
            m_Vp.Get(), 0, D3D11_VIDEO_PROCESSOR_FILTER_NOISE_REDUCTION, FALSE, 0);
        m_VideoContext->VideoProcessorSetStreamFilter(
            m_Vp.Get(), 0, D3D11_VIDEO_PROCESSOR_FILTER_EDGE_ENHANCEMENT, FALSE, 0);
        m_VideoContext->VideoProcessorSetStreamFilter(
            m_Vp.Get(), 0, D3D11_VIDEO_PROCESSOR_FILTER_ANAMORPHIC_SCALING, FALSE, 0);

        ComPtr<ID3D11VideoContext1> vc1;
        if (SUCCEEDED(m_VideoContext.As(&vc1)))
        {
            vc1->VideoProcessorSetStreamColorSpace1(
                m_Vp.Get(), 0,
                srcHdr ? DXGI_COLOR_SPACE_YCBCR_STUDIO_G2084_LEFT_P2020 : DXGI_COLOR_SPACE_YCBCR_STUDIO_G22_LEFT_P709);
            vc1->VideoProcessorSetOutputColorSpace1(
                m_Vp.Get(),
                m_SwapChainIsHdr
                    ? DXGI_COLOR_SPACE_RGB_FULL_G2084_NONE_P2020
                    : DXGI_COLOR_SPACE_RGB_FULL_G22_NONE_P709);
        }

        ComPtr<ID3D11VideoContext2> vc2;
        if (SUCCEEDED(m_VideoContext.As(&vc2)))
        {
            DXGI_HDR_METADATA_HDR10 hdrMeta = BuildStandardHdr10Metadata();
            if (srcHdr)
            {
                vc2->VideoProcessorSetStreamHDRMetaData(m_Vp.Get(), 0, DXGI_HDR_METADATA_TYPE_HDR10, sizeof(hdrMeta),
                                                        &hdrMeta);
            }
            else
            {
                vc2->VideoProcessorSetStreamHDRMetaData(m_Vp.Get(), 0, DXGI_HDR_METADATA_TYPE_NONE, 0, nullptr);
            }

            if (m_SwapChainIsHdr)
            {
                vc2->VideoProcessorSetOutputHDRMetaData(m_Vp.Get(), DXGI_HDR_METADATA_TYPE_HDR10, sizeof(hdrMeta),
                                                        &hdrMeta);
            }
            else
            {
                vc2->VideoProcessorSetOutputHDRMetaData(m_Vp.Get(), DXGI_HDR_METADATA_TYPE_NONE, 0, nullptr);
            }
        }

        m_VpSrcW = srcW;
        m_VpSrcH = srcH;
        m_VpSrcFmt = srcFmt;
        m_VpSrcHdr = srcHdr;
        m_VpOutputHdr = m_SwapChainIsHdr;
        return true;
    }

    void ClientVideoDecoder::SetVideoEnhanceConfig(const OsmiumVideoEnhanceConfig& cfg)
    {
        std::lock_guard<std::mutex> lock(m_RenderMutex);
        OsmiumVideoEnhanceConfig clean{};
        clean.engineMode = std::clamp<int32_t>(cfg.engineMode, 0, 2);
        if (clean.engineMode == 0)
        {
            clean.upscaleMode = 0;
            clean.sharpenStrength = 0;
            clean.clarityBoost = 0;
            clean.denoiseStrength = 0;
            clean.frameInterpMode = 0;
        }
        else
        {
            clean.upscaleMode = std::clamp<int32_t>(cfg.upscaleMode, 0, 1);
            clean.sharpenStrength = std::clamp<int32_t>(cfg.sharpenStrength, 0, 100);
            clean.clarityBoost = std::clamp<int32_t>(cfg.clarityBoost, 0, 100);
            clean.denoiseStrength = std::clamp<int32_t>(cfg.denoiseStrength, 0, 100);
            clean.frameInterpMode = std::clamp<int32_t>(cfg.frameInterpMode, 0, 1);
        }

        const bool modeChanged = (clean.engineMode != m_EnhanceCfg.engineMode);
        m_EnhanceCfg = clean;
        m_EnhanceEngineMode.store(clean.engineMode, std::memory_order_release);
        if (modeChanged || clean.engineMode == 0)
        {
            m_EnhancePrevValid = false;
            m_CpuPrevValid = false;
            m_InterpPendingForFrame = false;
        }
        if (clean.engineMode == 0)
        {
            for (int i = 0; i < 2; ++i)
            {
                m_EnhanceVpOutView[i].Reset();
                m_EnhanceSrv[i].Reset();
                m_EnhanceTex[i].Reset();
            }
            m_EnhanceW = 0;
            m_EnhanceH = 0;
            m_EnhanceFmt = DXGI_FORMAT_UNKNOWN;
            m_CpuWorkBuf.clear();
            m_CpuWorkBuf.shrink_to_fit();
            m_CpuOutBuf.clear();
            m_CpuOutBuf.shrink_to_fit();
            m_CpuPrevBuf.clear();
            m_CpuPrevBuf.shrink_to_fit();
            m_CpuBufW = 0;
            m_CpuBufH = 0;
        }
        OSM_LOG_INFO("ClientVideoDecoder enhance config updated: engine=%d upscale=%d sharpen=%d clarity=%d denoise=%d interp=%d",
                     clean.engineMode, clean.upscaleMode, clean.sharpenStrength, clean.clarityBoost,
                     clean.denoiseStrength, clean.frameInterpMode);
    }

    bool ClientVideoDecoder::EnsureEnhanceResourcesLocked(int fw, int fh, DXGI_FORMAT fmt)
    {
        if (!m_Device || fw <= 0 || fh <= 0) return false;
        if (!m_EnhanceTex[0] || !m_EnhanceTex[1] || !m_EnhanceSrv[0] || !m_EnhanceSrv[1] ||
            m_EnhanceW != fw || m_EnhanceH != fh || m_EnhanceFmt != fmt)
        {
            for (int i = 0; i < 2; ++i)
            {
                m_EnhanceVpOutView[i].Reset();
                m_EnhanceSrv[i].Reset();
                m_EnhanceTex[i].Reset();
            }
            m_EnhanceW = 0;
            m_EnhanceH = 0;
            m_EnhanceFmt = DXGI_FORMAT_UNKNOWN;
            m_EnhancePrevValid = false;
            m_EnhanceCurrIdx = 0;

            D3D11_TEXTURE2D_DESC td{};
            td.Width = static_cast<UINT>(fw);
            td.Height = static_cast<UINT>(fh);
            td.MipLevels = 1;
            td.ArraySize = 1;
            td.Format = fmt;
            td.SampleDesc.Count = 1;
            td.Usage = D3D11_USAGE_DEFAULT;
            td.BindFlags = D3D11_BIND_RENDER_TARGET | D3D11_BIND_SHADER_RESOURCE;

            for (int i = 0; i < 2; ++i)
            {
                if (FAILED(m_Device->CreateTexture2D(&td, nullptr, &m_EnhanceTex[i])) ||
                    FAILED(m_Device->CreateShaderResourceView(m_EnhanceTex[i].Get(), nullptr, &m_EnhanceSrv[i])))
                {
                    for (int k = 0; k < 2; ++k)
                    {
                        m_EnhanceSrv[k].Reset();
                        m_EnhanceTex[k].Reset();
                    }
                    return false;
                }
            }
            m_EnhanceW = fw;
            m_EnhanceH = fh;
            m_EnhanceFmt = fmt;
        }
        return true;
    }

    bool ClientVideoDecoder::RenderEnhancedQuadLocked(
        ID3D11ShaderResourceView* currSrv,
        ID3D11ShaderResourceView* prevSrv,
        int fw,
        int fh,
        bool srcHdr,
        bool isPreConvertedRgb,
        float interpFactor,
        UINT syncInterval,
        const OsmiumClientStats* stats)
    {
        if (!m_SwapChain || !m_BackbufferRtv || !m_VS || !m_EnhancePS || !m_EnhanceCb || !currSrv) return false;

        const float bgSdr[4] = {0.043f, 0.051f, 0.071f, 1.0f};
        const float bgHdr[4] = {0.0f, 0.0f, 0.0f, 1.0f};
        m_Context->ClearRenderTargetView(m_BackbufferRtv.Get(), m_SwapChainIsHdr ? bgHdr : bgSdr);
        ID3D11RenderTargetView* rtv = m_BackbufferRtv.Get();
        m_Context->OMSetRenderTargets(1, &rtv, nullptr);

        double srcAspect = static_cast<double>(fw) / std::max(1, fh);
        double dstAspect = static_cast<double>(m_WindowWidth) / std::max(1, m_WindowHeight);
        D3D11_VIEWPORT vp{};
        vp.MinDepth = 0.0f;
        vp.MaxDepth = 1.0f;
        if (srcAspect > dstAspect)
        {
            vp.Width = static_cast<float>(m_WindowWidth);
            vp.Height = static_cast<float>(m_WindowWidth / srcAspect);
            vp.TopLeftX = 0.0f;
            vp.TopLeftY = (m_WindowHeight - vp.Height) * 0.5f;
        }
        else
        {
            vp.Height = static_cast<float>(m_WindowHeight);
            vp.Width = static_cast<float>(m_WindowHeight * srcAspect);
            vp.TopLeftY = 0.0f;
            vp.TopLeftX = (m_WindowWidth - vp.Width) * 0.5f;
        }
        m_Context->RSSetViewports(1, &vp);

        uint32_t quadMode = 0;
        if (!isPreConvertedRgb)
        {
            if (srcHdr && m_SwapChainIsHdr) quadMode = 1U;
            else if (srcHdr && !m_SwapChainIsHdr) quadMode = 2U;
            else if (!srcHdr && m_SwapChainIsHdr) quadMode = 3U;
        }

        D3D11_MAPPED_SUBRESOURCE cbMap{};
        if (SUCCEEDED(m_Context->Map(m_EnhanceCb.Get(), 0, D3D11_MAP_WRITE_DISCARD, 0, &cbMap)))
        {
            auto* cb = static_cast<CbEnhanceData*>(cbMap.pData);
            cb->quadMode = quadMode;
            cb->sdrRefNits = 200.0f;
            cb->texelW = 1.0f / static_cast<float>(std::max(1, fw));
            cb->texelH = 1.0f / static_cast<float>(std::max(1, fh));
            cb->upscaleEnable = (m_EnhanceCfg.upscaleMode != 0) ? 1.0f : 0.0f;
            cb->sharpenStrength = static_cast<float>(m_EnhanceCfg.sharpenStrength) / 100.0f;
            cb->clarityBoost = static_cast<float>(m_EnhanceCfg.clarityBoost) / 100.0f;
            cb->denoiseStrength = static_cast<float>(m_EnhanceCfg.denoiseStrength) / 100.0f;
            cb->interpFactor = (prevSrv && interpFactor > 0.01f) ? interpFactor : 0.0f;
            cb->hasPrevFrame = prevSrv ? 1.0f : 0.0f;
            cb->dstScaleX = vp.Width / static_cast<float>(std::max(1, fw));
            cb->dstScaleY = vp.Height / static_cast<float>(std::max(1, fh));
            m_Context->Unmap(m_EnhanceCb.Get(), 0);
        }

        m_Context->IASetInputLayout(nullptr);
        m_Context->IASetPrimitiveTopology(D3D11_PRIMITIVE_TOPOLOGY_TRIANGLESTRIP);
        m_Context->VSSetShader(m_VS.Get(), nullptr, 0);
        m_Context->PSSetShader(m_EnhancePS.Get(), nullptr, 0);
        ID3D11Buffer* cbPtr = m_EnhanceCb.Get();
        m_Context->PSSetConstantBuffers(0, 1, &cbPtr);
        ID3D11ShaderResourceView* srvs[2] = {currSrv, prevSrv ? prevSrv : currSrv};
        m_Context->PSSetShaderResources(0, 2, srvs);
        ID3D11SamplerState* samp = m_Sampler.Get();
        m_Context->PSSetSamplers(0, 1, &samp);
        m_Context->Draw(4, 0);

        ID3D11ShaderResourceView* nullSrvs[2] = {nullptr, nullptr};
        m_Context->PSSetShaderResources(0, 2, nullSrvs);

        if (stats && !m_IsComposition && m_ShowOverlay.load())
        {
            DrawOverlay(*stats);
        }

        const HRESULT presentHr = m_SwapChain->Present(syncInterval, 0);
        m_DiagLastPresentHr.store(static_cast<uint32_t>(presentHr), std::memory_order_relaxed);
        if (FAILED(presentHr))
        {
            const uint32_t pf = m_DiagSwapPresentFails.fetch_add(1, std::memory_order_relaxed) + 1;
            if (pf <= 5 || (pf % 60) == 0)
            {
                OSM_LOG_WARN("ClientVideoDecoder Enhanced SwapChain::Present failed: hr=0x%08X (fails=%u)",
                             static_cast<uint32_t>(presentHr), pf);
            }
            if (presentHr == DXGI_ERROR_DEVICE_REMOVED || presentHr == DXGI_ERROR_DEVICE_RESET)
            {
                m_NeedsKeyframe = true;
                m_DiagNeedsKeyframe.store(true, std::memory_order_relaxed);
                return false;
            }
        }
        else
        {
            m_DiagActualPresents.fetch_add(1, std::memory_order_relaxed);
        }
        return true;
    }

    void ClientVideoDecoder::ApplyCpuEnhancement(
        const uint8_t* srcBgra,
        uint8_t* dstBgra,
        int fw,
        int fh,
        const OsmiumVideoEnhanceConfig& cfg)
    {
        if (!srcBgra || !dstBgra || fw <= 2 || fh <= 2) return;
        const size_t totalBytes = static_cast<size_t>(fw) * static_cast<size_t>(fh) * 4ULL;
        const int sharpW = (cfg.sharpenStrength * 192) / 100 + (cfg.upscaleMode ? 48 : 0);
        const int clarityW = (cfg.clarityBoost * 110) / 100;
        const int denoiseW = (cfg.denoiseStrength * 96) / 100;
        const int totalGain = sharpW + clarityW;

        if (totalGain <= 0 && denoiseW <= 0)
        {
            memcpy(dstBgra, srcBgra, totalBytes);
            return;
        }

        const int stride = fw * 4;
        // Copy top and bottom border rows unchanged
        memcpy(dstBgra, srcBgra, static_cast<size_t>(stride));
        memcpy(dstBgra + static_cast<size_t>(fh - 1) * stride,
               srcBgra + static_cast<size_t>(fh - 1) * stride,
               static_cast<size_t>(stride));

        auto clampU8 = [](int v) -> uint8_t
        {
            return static_cast<uint8_t>(v < 0 ? 0 : (v > 255 ? 255 : v));
        };

        for (int y = 1; y < fh - 1; ++y)
        {
            const uint8_t* rowU = srcBgra + static_cast<size_t>(y - 1) * stride;
            const uint8_t* rowC = srcBgra + static_cast<size_t>(y) * stride;
            const uint8_t* rowD = srcBgra + static_cast<size_t>(y + 1) * stride;
            uint8_t* outRow = dstBgra + static_cast<size_t>(y) * stride;

            // Left & right border pixels
            memcpy(outRow, rowC, 4);
            memcpy(outRow + (fw - 1) * 4, rowC + (fw - 1) * 4, 4);

            for (int x = 1; x < fw - 1; ++x)
            {
                const int o = x * 4;
                for (int ch = 0; ch < 3; ++ch)
                {
                    const int c = rowC[o + ch];
                    const int n = rowU[o + ch];
                    const int s = rowD[o + ch];
                    const int w = rowC[o - 4 + ch];
                    const int e = rowC[o + 4 + ch];
                    const int avg4 = (n + s + w + e + 2) >> 2;

                    int v = c;
                    if (denoiseW > 0)
                    {
                        const int diff = std::abs(c - avg4);
                        if (diff < 22)
                        {
                            v = c + (((avg4 - c) * denoiseW) >> 8);
                        }
                    }

                    if (totalGain > 0)
                    {
                        const int minN = std::min(c, std::min(std::min(n, s), std::min(w, e)));
                        const int maxN = std::max(c, std::max(std::max(n, s), std::max(w, e)));
                        // Contrast-adaptive anti-ringing clamp (CPU CAS approximation)
                        int boosted = v + (((v - avg4) * totalGain) >> 8);
                        const int haloMargin = 14;
                        boosted = std::clamp(boosted, minN - haloMargin, maxN + haloMargin);
                        v = boosted;
                    }

                    outRow[o + ch] = clampU8(v);
                }
                outRow[o + 3] = 255;
            }
        }
    }

    bool ClientVideoDecoder::PresentInterpolatedFrameIfDue(const OsmiumClientStats& statsSnapshot)
    {
        const int32_t engineMode = m_EnhanceEngineMode.load(std::memory_order_acquire);
        if (engineMode == 0) return false;

        std::lock_guard<std::mutex> lock(m_RenderMutex);
        if (m_EnhanceCfg.engineMode == 0 || m_EnhanceCfg.frameInterpMode == 0) return false;
        if (!m_InterpPendingForFrame || !m_HasLastFrame || !m_SwapChain || !m_BackbufferRtv) return false;

        const uint64_t nowUs = NowMicros();
        if (nowUs <= m_LastRealFrameUs) return false;
        const double elapsedUs = static_cast<double>(nowUs - m_LastRealFrameUs);
        const double intervalUs = std::clamp(m_AvgFrameIntervalUs, 8000.0, 120000.0);
        // Trigger midpoint optical-flow frame right at ~46% of frame interval (0ms added latency to real frames)
        if (elapsedUs < intervalUs * 0.46) return false;
        m_InterpPendingForFrame = false;

        // If frame rate is already very high (> 95 fps), skip interpolation to save GPU power
        if (intervalUs < 10500.0) return false;

        if (m_EnhanceCfg.engineMode == 1 && m_EnhancePrevValid &&
            m_EnhanceSrv[m_EnhanceCurrIdx] && m_EnhanceSrv[1 - m_EnhanceCurrIdx] &&
            m_EnhanceW > 0 && m_EnhanceH > 0)
        {
            const int prevIdx = 1 - m_EnhanceCurrIdx;
            return RenderEnhancedQuadLocked(
                m_EnhanceSrv[m_EnhanceCurrIdx].Get(),
                m_EnhanceSrv[prevIdx].Get(),
                m_EnhanceW,
                m_EnhanceH,
                m_LastSrcHdr,
                m_EnhanceLastWasPreConverted,
                0.45f,
                0U,
                &statsSnapshot);
        }

        if (m_EnhanceCfg.engineMode == 2 && m_CpuPrevValid && !m_CpuOutBuf.empty() &&
            m_CpuPrevBuf.size() == m_CpuOutBuf.size() && m_BgraTex && m_BgraSrv &&
            m_CpuBufW > 0 && m_CpuBufH > 0 && !m_LastSrcHdr)
        {
            D3D11_MAPPED_SUBRESOURCE mapped{};
            if (SUCCEEDED(m_Context->Map(m_BgraTex.Get(), 0, D3D11_MAP_WRITE_DISCARD, 0, &mapped)))
            {
                const int rowBytes = m_CpuBufW * 4;
                for (int y = 0; y < m_CpuBufH; ++y)
                {
                    const uint8_t* a = m_CpuPrevBuf.data() + static_cast<size_t>(y) * rowBytes;
                    const uint8_t* b = m_CpuOutBuf.data() + static_cast<size_t>(y) * rowBytes;
                    uint8_t* dst = static_cast<uint8_t*>(mapped.pData) + static_cast<size_t>(y) * mapped.RowPitch;
                    for (int i = 0; i < rowBytes; ++i)
                    {
                        // Motion-damped midpoint blend (weights 0.25 prev + 0.75 curr to prevent ghosting)
                        dst[i] = static_cast<uint8_t>((static_cast<int>(a[i]) + static_cast<int>(b[i]) * 3 + 2) >> 2);
                    }
                }
                m_Context->Unmap(m_BgraTex.Get(), 0);
                return RenderBgraQuadLocked(m_CpuBufW, m_CpuBufH, false, 0U, &statsSnapshot);
            }
        }
        return false;
    }

    void ClientVideoDecoder::OnWindowResized(int width, int height, float dpiScale)
    {
        std::lock_guard<std::mutex> lock(m_RenderMutex);
        if (width <= 0 || height <= 0) return;
        float safeScale = std::max(0.5f, dpiScale);
        if (width != m_WindowWidth || height != m_WindowHeight || std::abs(safeScale - m_DpiScale) > 0.002f)
        {
            m_WindowWidth = width;
            m_WindowHeight = height;
            m_DpiScale = safeScale;
            m_NeedsResize = true;
        }
    }

    void ClientVideoDecoder::RepaintIfResized()
    {
        std::lock_guard<std::mutex> lock(m_RenderMutex);
        if (!m_NeedsResize || !m_SwapChain) return;
        ResizeSwapChainIfNeeded(m_LastSrcHdr);
        if (!m_BackbufferRtv || !m_SwapChain) return;

        if (m_HasLastFrame)
        {
            if (m_LastWasHw && m_LastHwTex && m_LastHwW > 0 && m_LastHwH > 0)
            {
                if (RenderHwSurfaceLocked(m_LastHwTex.Get(), 0, m_LastHwW, m_LastHwH, m_LastHwHdr, 0, nullptr))
                {
                    return;
                }
            }
            else if (m_BgraSrv && m_BgraTexW > 0 && m_BgraTexH > 0)
            {
                if (RenderBgraQuadLocked(m_BgraTexW, m_BgraTexH, m_LastSrcHdr, 0, nullptr))
                {
                    return;
                }
            }
        }

        const float bgSdr[4] = {0.043f, 0.051f, 0.071f, 1.0f};
        const float bgHdr[4] = {0.0f, 0.0f, 0.0f, 1.0f};
        m_Context->ClearRenderTargetView(m_BackbufferRtv.Get(), m_SwapChainIsHdr ? bgHdr : bgSdr);
        m_SwapChain->Present(0, 0);
    }

    void ClientVideoDecoder::ResizeSwapChainIfNeeded(bool srcHdr)
    {
        RefreshClientHdrState();
        bool wantHdr = srcHdr && m_WantHdr.load() && m_ClientOutputIsHdr;
        bool hdrModeChanged = (wantHdr != m_SwapChainIsHdr);
        if (!m_NeedsResize && !hdrModeChanged) return;
        if (!m_SwapChain) return;
        m_NeedsResize = false;

        m_BgBrush.Reset();
        m_TextBrush.Reset();
        m_D2DRenderTarget.Reset();
        m_BackbufferVpOutView.Reset();
        m_BackbufferRtv.Reset();

        DXGI_FORMAT targetFmt = wantHdr ? DXGI_FORMAT_R10G10B10A2_UNORM : DXGI_FORMAT_B8G8R8A8_UNORM;
        HRESULT hr = m_SwapChain->ResizeBuffers(0, static_cast<UINT>(m_WindowWidth), static_cast<UINT>(m_WindowHeight),
                                                targetFmt, 0);
        if (FAILED(hr) && wantHdr)
        {
            wantHdr = false;
            targetFmt = DXGI_FORMAT_B8G8R8A8_UNORM;
            hr = m_SwapChain->ResizeBuffers(0, static_cast<UINT>(m_WindowWidth), static_cast<UINT>(m_WindowHeight),
                                            targetFmt, 0);
        }
        m_DiagLastResizeHr.store(static_cast<uint32_t>(hr), std::memory_order_relaxed);
        if (FAILED(hr))
        {
            OSM_LOG_WARN("ClientVideoDecoder ResizeBuffers(%dx%d) failed: hr=0x%08X",
                         m_WindowWidth, m_WindowHeight, static_cast<uint32_t>(hr));
        }

        bool prevHdr = m_SwapChainIsHdr;
        if (hdrModeChanged || FAILED(hr))
        {
            m_SwapChainIsHdr = false;
            ComPtr<IDXGISwapChain3> sc3;
            if (SUCCEEDED(m_SwapChain.As(&sc3)))
            {
                if (wantHdr)
                {
                    UINT support = 0;
                    if (SUCCEEDED(sc3->CheckColorSpaceSupport(DXGI_COLOR_SPACE_RGB_FULL_G2084_NONE_P2020, &support)) &&
                        (support & DXGI_SWAP_CHAIN_COLOR_SPACE_SUPPORT_FLAG_PRESENT) &&
                        SUCCEEDED(sc3->SetColorSpace1(DXGI_COLOR_SPACE_RGB_FULL_G2084_NONE_P2020)))
                    {
                        m_SwapChainIsHdr = true;
                        ApplySwapChainHdrMetadata(true);
                    }
                    else
                    {
                        sc3->SetColorSpace1(DXGI_COLOR_SPACE_RGB_FULL_G22_NONE_P709);
                        ApplySwapChainHdrMetadata(false);
                    }
                }
                else
                {
                    sc3->SetColorSpace1(DXGI_COLOR_SPACE_RGB_FULL_G22_NONE_P709);
                    ApplySwapChainHdrMetadata(false);
                }
            }
            OSM_LOG_INFO("Client SwapChain color space switched: hdr=%d (srcHdr=%d, wantHdr=%d, clientWinHdr=%d)",
                         m_SwapChainIsHdr ? 1 : 0, srcHdr ? 1 : 0, m_WantHdr.load() ? 1 : 0,
                         m_ClientOutputIsHdr ? 1 : 0);
        }

        if (m_IsComposition)
        {
            ComPtr<IDXGISwapChain2> sc2;
            if (SUCCEEDED(m_SwapChain.As(&sc2)))
            {
                DXGI_MATRIX_3X2_F scale{};
                scale._11 = 1.0f / m_DpiScale;
                scale._22 = 1.0f / m_DpiScale;
                sc2->SetMatrixTransform(&scale);
            }
        }

        ComPtr<ID3D11Texture2D> backbuffer;
        if (SUCCEEDED(m_SwapChain->GetBuffer(0, IID_PPV_ARGS(&backbuffer))))
        {
            m_Device->CreateRenderTargetView(backbuffer.Get(), nullptr, &m_BackbufferRtv);
        }

        if (m_SwapChainIsHdr != prevHdr)
        {
            m_Vp.Reset();
            m_VpEnum.Reset();
        }
    }

    enum AVPixelFormat ClientVideoDecoder::GetHwFormat(AVCodecContext*, const enum AVPixelFormat* pixFmts)
    {
        for (const enum AVPixelFormat* p = pixFmts; *p != AV_PIX_FMT_NONE; ++p)
        {
            if (*p == AV_PIX_FMT_D3D11)
            {
                return *p;
            }
        }
        return pixFmts[0];
    }

    bool ClientVideoDecoder::TryOpenHwDecoderOnDevice(
        const AVCodec* decoder,
        ID3D11Device* dev,
        ID3D11DeviceContext* ctx,
        int width,
        int height)
    {
        if (!decoder || !dev || !ctx) return false;

        AVCodecContext* codecCtx = avcodec_alloc_context3(decoder);
        if (!codecCtx) return false;
        codecCtx->width = width;
        codecCtx->height = height;
        codecCtx->flags |= AV_CODEC_FLAG_LOW_DELAY | AV_CODEC_FLAG_OUTPUT_CORRUPT;
        codecCtx->flags2 |= AV_CODEC_FLAG2_FAST | AV_CODEC_FLAG2_SHOW_ALL;
        codecCtx->err_recognition = 0;

        AVBufferRef* hwDev = av_hwdevice_ctx_alloc(AV_HWDEVICE_TYPE_D3D11VA);
        if (!hwDev)
        {
            avcodec_free_context(&codecCtx);
            return false;
        }
        auto* hwCtx = reinterpret_cast<AVHWDeviceContext*>(hwDev->data);
        auto* d3dCtx = reinterpret_cast<AVD3D11VADeviceContext*>(hwCtx->hwctx);
        d3dCtx->device = dev;
        dev->AddRef();
        d3dCtx->device_context = ctx;
        ctx->AddRef();

        if (av_hwdevice_ctx_init(hwDev) < 0)
        {
            av_buffer_unref(&hwDev);
            avcodec_free_context(&codecCtx);
            return false;
        }

        codecCtx->hw_device_ctx = av_buffer_ref(hwDev);
        codecCtx->get_format = ClientVideoDecoder::GetHwFormat;

        if (avcodec_open2(codecCtx, decoder, nullptr) < 0)
        {
            avcodec_free_context(&codecCtx);
            av_buffer_unref(&hwDev);
            return false;
        }

        m_CodecCtx = codecCtx;
        m_HwDeviceCtx = hwDev;
        return true;
    }

    bool ClientVideoDecoder::EnsureDecoder(proto::VideoCodecId codecId, int width, int height, uint8_t colorFlags,
                                           bool isKeyFrame)
    {
        bool streamChanged = (!m_CodecCtx || m_CurrentCodec != codecId || m_VideoWidth != width || m_VideoHeight !=
            height ||
            (colorFlags != m_CurrentColorFlags && isKeyFrame));
        if (!streamChanged)
        {
            return true;
        }

        if (!isKeyFrame)
        {
            m_NeedsKeyframe = true;
            return false;
        }

        if (m_CodecCtx) avcodec_free_context(&m_CodecCtx);
        if (m_HwDeviceCtx) av_buffer_unref(&m_HwDeviceCtx);
        m_HwDecodeContext.Reset();
        m_HwDecodeDevice.Reset();
        m_DecodeOnSeparateGpu = false;
        m_ActiveDecodeGpuName.clear();

        AVCodecID avCodecId = AV_CODEC_ID_H264;
        m_CodecName = "H.264";
        if (codecId == proto::VideoCodecId::HEVC)
        {
            avCodecId = AV_CODEC_ID_HEVC;
            m_CodecName = "HEVC";
        }
        else if (codecId == proto::VideoCodecId::AV1)
        {
            avCodecId = AV_CODEC_ID_AV1;
            m_CodecName = "AV1";
        }

        const AVCodec* hwDecoder = avcodec_find_decoder(avCodecId);
        const AVCodec* swDecoder = nullptr;
        if (avCodecId == AV_CODEC_ID_AV1)
        {
            swDecoder = avcodec_find_decoder_by_name("libdav1d");
        }
        if (!swDecoder)
        {
            swDecoder = hwDecoder;
        }
        if (!hwDecoder && !swDecoder)
        {
            OSM_LOG_ERROR("FFmpeg decoder not found for codec %s", m_CodecName.c_str());
            return false;
        }

        const bool useHw = (m_DecoderPref != 2);
        const bool isHdr10 = (colorFlags & proto::kVideoFlagHdr) != 0;
        const bool isYuv444 = (colorFlags & proto::kVideoFlagYuv444) != 0;
        m_IsHardware = false;
        const AVCodec* openedDecoder = nullptr;

        if (useHw && hwDecoder)
        {
            const bool primarySupportsCodec = m_Device && m_Context && m_VideoDevice &&
                (isYuv444 || CheckD3D11VideoDeviceDecodeSupport(m_VideoDevice.Get(), codecId, isHdr10));

            if (primarySupportsCodec &&
                TryOpenHwDecoderOnDevice(hwDecoder, m_Device.Get(), m_Context.Get(), width, height))
            {
                m_IsHardware = true;
                m_DecodeOnSeparateGpu = false;
                m_ActiveDecodeGpuName = m_ActiveRenderGpuName;
                openedDecoder = hwDecoder;
            }
            else if (!isYuv444)
            {
                // Primary GPU cannot hardware-decode this codec/bit-depth; automatically fall back
                // to any other compliant GPU that supports D3D11VA decoding for this stream.
                const auto compliantGpus = EnumerateCompliantGpus();
                for (const auto& gpu : compliantGpus)
                {
                    if (LuidsEqual(gpu.luid, m_ActiveRenderGpuLuid)) continue;
                    const bool gpuSupports =
                        (codecId == proto::VideoCodecId::H264 && !isHdr10 && gpu.supportsDecodeH264) ||
                        (codecId == proto::VideoCodecId::HEVC &&
                            (isHdr10 ? gpu.supportsDecodeHevc10 : gpu.supportsDecodeHevc)) ||
                        (codecId == proto::VideoCodecId::AV1 &&
                            (isHdr10 ? gpu.supportsDecodeAv1_10 : gpu.supportsDecodeAv1));
                    if (!gpuSupports) continue;

                    ComPtr<ID3D11Device> fbDev;
                    ComPtr<ID3D11DeviceContext> fbCtx;
                    if (!CreateD3D11DeviceForLuid(gpu.luid, true, fbDev, fbCtx)) continue;

                    if (TryOpenHwDecoderOnDevice(hwDecoder, fbDev.Get(), fbCtx.Get(), width, height))
                    {
                        m_HwDecodeDevice = fbDev;
                        m_HwDecodeContext = fbCtx;
                        m_DecodeOnSeparateGpu = true;
                        m_IsHardware = true;
                        m_ActiveDecodeGpuName = gpu.name;
                        openedDecoder = hwDecoder;
                        OSM_LOG_WARN(
                            "ClientVideoDecoder: render GPU '%s' does not support D3D11VA %s%s; automatically fell back to GPU '%s'",
                            m_ActiveRenderGpuName.c_str(), m_CodecName.c_str(), isHdr10 ? " 10-bit" : "",
                            gpu.name.c_str());
                        break;
                    }
                }
            }
        }

        if (!m_IsHardware)
        {
            const AVCodec* decoder = swDecoder ? swDecoder : hwDecoder;
            m_CodecCtx = avcodec_alloc_context3(decoder);
            if (!m_CodecCtx) return false;
            m_CodecCtx->width = width;
            m_CodecCtx->height = height;
            m_CodecCtx->flags |= AV_CODEC_FLAG_LOW_DELAY | AV_CODEC_FLAG_OUTPUT_CORRUPT;
            m_CodecCtx->flags2 |= AV_CODEC_FLAG2_FAST | AV_CODEC_FLAG2_SHOW_ALL;
            m_CodecCtx->err_recognition = 0;
            m_CodecCtx->thread_count = 4;
            m_CodecCtx->thread_type = FF_THREAD_SLICE;

            if (avcodec_open2(m_CodecCtx, decoder, nullptr) < 0)
            {
                avcodec_free_context(&m_CodecCtx);
                return false;
            }
            openedDecoder = decoder;
        }

        m_CurrentCodec = codecId;
        m_CurrentColorFlags = colorFlags;
        m_VideoWidth = width;
        m_VideoHeight = height;
        m_NeedsKeyframe = false;
        m_DiagNeedsKeyframe.store(false, std::memory_order_relaxed);
        m_ConsecutiveNoOutput = 0;
        if (m_IsHardware)
        {
            m_DecoderName = !m_ActiveDecodeGpuName.empty()
                                ? (std::string(openedDecoder->name) + " (D3D11VA - " + m_ActiveDecodeGpuName + ")")
                                : (std::string(openedDecoder->name) + " (D3D11VA)");
        }
        else
        {
            m_DecoderName = std::string(openedDecoder->name) + " (Software)";
        }
        OSM_LOG_INFO("ClientVideoDecoder opened: %s (%dx%d, renderGpu=%s, crossGpuDecode=%d)",
                     m_DecoderName.c_str(), width, height,
                     m_ActiveRenderGpuName.empty() ? "Default" : m_ActiveRenderGpuName.c_str(),
                     m_DecodeOnSeparateGpu ? 1 : 0);
        return true;
    }

    bool ClientVideoDecoder::DecodeAndRenderFrame(
        proto::VideoCodecId codecId,
        bool isKeyFrame,
        int width,
        int height,
        uint8_t colorFlags,
        const uint8_t* data,
        size_t len,
        const OsmiumClientStats& statsSnapshot,
        double& outDecodeMs,
        bool forceImmediatePresent,
        bool skipPresent)
    {
        std::lock_guard<std::mutex> lock(m_RenderMutex);
        outDecodeMs = 0.0;

        if (!EnsureDecoder(codecId, width, height, colorFlags, isKeyFrame))
        {
            return false;
        }

        // After a decoder flush (or a stream change) the reference pictures
        // are gone. Feeding dependent frames here is exactly what logs the
        // repeating "Could not find ref with POC" warnings; wait for the IDR.
        if (m_NeedsKeyframe && !isKeyFrame)
        {
            m_DiagNeedsKeyframe.store(true, std::memory_order_relaxed);
            const uint32_t rej = m_DiagNeedsKeyRejects.fetch_add(1, std::memory_order_relaxed) + 1;
            const uint64_t nowMs = NowMillis();
            if (rej <= 3 || (nowMs - m_LastErrLogMs) >= 2000ULL)
            {
                m_LastErrLogMs = nowMs;
                OSM_LOG_WARN("ClientVideoDecoder waiting for keyframe (rejects=%u, pktLen=%zu)", rej, len);
            }
            return false;
        }

        uint64_t t0 = NowMicros();
        av_packet_unref(m_Pkt);
        m_Pkt->data = const_cast<uint8_t*>(data);
        m_Pkt->size = static_cast<int>(len);

        int err = avcodec_send_packet(m_CodecCtx, m_Pkt);
        if (err < 0)
        {
            m_DiagLastSendErr.store(err, std::memory_order_relaxed);
            const uint32_t sErrs = m_DiagSendPktErrors.fetch_add(1, std::memory_order_relaxed) + 1;
            const uint64_t nowMs = NowMillis();
            if (sErrs <= 5 || (nowMs - m_LastErrLogMs) >= 2000ULL)
            {
                m_LastErrLogMs = nowMs;
                OSM_LOG_WARN("ClientVideoDecoder avcodec_send_packet failed: err=%d (count=%u, key=%d, len=%zu)",
                             err, sErrs, isKeyFrame ? 1 : 0, len);
            }
            m_ConsecutiveNoOutput++;
            if (m_ConsecutiveNoOutput >= 4)
            {
                avcodec_flush_buffers(m_CodecCtx);
                m_ConsecutiveNoOutput = 0;
                m_NeedsKeyframe = true;
                m_DiagNeedsKeyframe.store(true, std::memory_order_relaxed);
                const uint32_t fl = m_DiagFlushes.fetch_add(1, std::memory_order_relaxed) + 1;
                OSM_LOG_WARN("ClientVideoDecoder flushed after send errors (flushes=%u, lastErr=%d)", fl, err);
            }
            return false;
        }
        // The IDR is in the decoder now; dependent frames may follow even if
        // this call returns without an output frame (EAGAIN / delayed output).
        // Without this the decoder would keep rejecting P frames after a
        // same-config recovery and only resume on the next keyframe.
        if (isKeyFrame)
        {
            m_NeedsKeyframe = false;
            m_DiagNeedsKeyframe.store(false, std::memory_order_relaxed);
        }

        bool renderedAny = false;
        while (err >= 0)
        {
            err = avcodec_receive_frame(m_CodecCtx, m_Frame);
            if (err == AVERROR(EAGAIN) || err == AVERROR_EOF)
            {
                break;
            }
            if (err < 0)
            {
                m_DiagLastRecvErr.store(err, std::memory_order_relaxed);
                const uint32_t rErrs = m_DiagRecvFrameErrors.fetch_add(1, std::memory_order_relaxed) + 1;
                const uint64_t nowMs = NowMillis();
                if (rErrs <= 5 || (nowMs - m_LastErrLogMs) >= 2000ULL)
                {
                    m_LastErrLogMs = nowMs;
                    OSM_LOG_WARN("ClientVideoDecoder avcodec_receive_frame failed: err=%d (count=%u, key=%d)",
                                 err, rErrs, isKeyFrame ? 1 : 0);
                }
                m_ConsecutiveNoOutput++;
                if (m_ConsecutiveNoOutput >= 4)
                {
                    avcodec_flush_buffers(m_CodecCtx);
                    m_ConsecutiveNoOutput = 0;
                    m_NeedsKeyframe = true;
                    m_DiagNeedsKeyframe.store(true, std::memory_order_relaxed);
                    const uint32_t fl = m_DiagFlushes.fetch_add(1, std::memory_order_relaxed) + 1;
                    OSM_LOG_WARN("ClientVideoDecoder flushed after receive errors (flushes=%u, lastErr=%d)", fl, err);
                }
                return renderedAny;
            }

            const bool srcHdr = ((colorFlags & proto::kVideoFlagHdr) != 0) &&
                (m_Frame->color_trc != AVCOL_TRC_BT709);
            m_LastSrcHdr = srcHdr;

            outDecodeMs = static_cast<double>(NowMicros() - t0) / 1000.0;
            if (skipPresent)
            {
                // Decode-only catch-up: keep H.264/HEVC DPB references intact while skipping
                // SwapChain::Present / VideoProcessorBlt on already-superseded queued frames so
                // 60Hz displays cleanly ingest 90-240fps streams with zero queue buildup or IDR storms.
                renderedAny = true;
                av_frame_unref(m_Frame);
                continue;
            }
            ResizeSwapChainIfNeeded(srcHdr);

            if (m_Frame->format == AV_PIX_FMT_D3D11)
            {
                if (m_DecodeOnSeparateGpu)
                {
                    av_frame_unref(m_SwFrame);
                    const int xferErr = av_hwframe_transfer_data(m_SwFrame, m_Frame, 0);
                    if (xferErr >= 0)
                    {
                        if (PresentSoftwareFrame(m_SwFrame, srcHdr, statsSnapshot, forceImmediatePresent))
                        {
                            renderedAny = true;
                        }
                        else
                        {
                            const uint32_t swFails = m_DiagPresentSwFails.fetch_add(1, std::memory_order_relaxed) + 1;
                            if (swFails <= 5 || (swFails % 60) == 0)
                            {
                                OSM_LOG_WARN("ClientVideoDecoder cross-GPU present failed (swFails=%u)", swFails);
                            }
                        }
                    }
                    else
                    {
                        const uint32_t hwFails = m_DiagPresentHwFails.fetch_add(1, std::memory_order_relaxed) + 1;
                        if (hwFails <= 5 || (hwFails % 60) == 0)
                        {
                            OSM_LOG_WARN("ClientVideoDecoder cross-GPU hwframe_transfer failed (%d, hwFails=%u)",
                                         xferErr, hwFails);
                        }
                    }
                }
                else if (!PresentD3D11Frame(m_Frame, srcHdr, statsSnapshot, forceImmediatePresent))
                {
                    const uint32_t hwFails = m_DiagPresentHwFails.fetch_add(1, std::memory_order_relaxed) + 1;
                    av_frame_unref(m_SwFrame);
                    const int xferErr = av_hwframe_transfer_data(m_SwFrame, m_Frame, 0);
                    if (xferErr >= 0)
                    {
                        if (PresentSoftwareFrame(m_SwFrame, srcHdr, statsSnapshot, forceImmediatePresent))
                        {
                            renderedAny = true;
                        }
                        else
                        {
                            const uint32_t swFails = m_DiagPresentSwFails.fetch_add(1, std::memory_order_relaxed) + 1;
                            if (swFails <= 5 || (swFails % 60) == 0)
                            {
                                OSM_LOG_WARN("ClientVideoDecoder SW fallback present failed (hwFails=%u, swFails=%u)",
                                             hwFails, swFails);
                            }
                        }
                    }
                    else if (hwFails <= 5 || (hwFails % 60) == 0)
                    {
                        OSM_LOG_WARN("ClientVideoDecoder PresentD3D11Frame failed and hwframe_transfer failed (%d, hwFails=%u)",
                                     xferErr, hwFails);
                    }
                }
                else
                {
                    renderedAny = true;
                }
            }
            else
            {
                if (PresentSoftwareFrame(m_Frame, srcHdr, statsSnapshot, forceImmediatePresent))
                {
                    renderedAny = true;
                }
                else
                {
                    const uint32_t swFails = m_DiagPresentSwFails.fetch_add(1, std::memory_order_relaxed) + 1;
                    if (swFails <= 5 || (swFails % 60) == 0)
                    {
                        OSM_LOG_WARN("ClientVideoDecoder PresentSoftwareFrame failed (swFails=%u, fmt=%d)",
                                     swFails, m_Frame->format);
                    }
                }
            }
            av_frame_unref(m_Frame);
        }

        if (renderedAny)
        {
            m_ConsecutiveNoOutput = 0;
            m_NeedsKeyframe = false;
            m_DiagNeedsKeyframe.store(false, std::memory_order_relaxed);
            return true;
        }
        if (err == AVERROR(EAGAIN))
        {
            const uint32_t eag = m_DiagEagainNoOutputs.fetch_add(1, std::memory_order_relaxed) + 1;
            m_ConsecutiveNoOutput++;
            if (m_ConsecutiveNoOutput >= 4)
            {
                avcodec_flush_buffers(m_CodecCtx);
                m_ConsecutiveNoOutput = 0;
                m_NeedsKeyframe = true;
                m_DiagNeedsKeyframe.store(true, std::memory_order_relaxed);
                const uint32_t fl = m_DiagFlushes.fetch_add(1, std::memory_order_relaxed) + 1;
                OSM_LOG_WARN("ClientVideoDecoder flushed after 4x EAGAIN no-output (flushes=%u, eagainTotal=%u, key=%d, len=%zu)",
                             fl, eag, isKeyFrame ? 1 : 0, len);
                return false;
            }
            return true;
        }
        return false;
    }

    bool ClientVideoDecoder::RenderHwSurfaceLocked(
        ID3D11Texture2D* srcTex,
        UINT subresource,
        int frameW,
        int frameH,
        bool srcHdr,
        UINT syncInterval,
        const OsmiumClientStats* stats)
    {
        if (!m_SwapChain || !m_VideoDevice || !m_VideoContext || !m_BackbufferRtv || !srcTex) return false;

        D3D11_TEXTURE2D_DESC srcDesc{};
        srcTex->GetDesc(&srcDesc);
        if (!InitVideoProcessor(static_cast<int>(srcDesc.Width), static_cast<int>(srcDesc.Height), srcDesc.Format,
                                srcHdr))
        {
            return false;
        }

        D3D11_VIDEO_PROCESSOR_INPUT_VIEW_DESC ivDesc{};
        ivDesc.ViewDimension = D3D11_VPIV_DIMENSION_TEXTURE2D;
        ivDesc.Texture2D.ArraySlice = subresource;

        ComPtr<ID3D11VideoProcessorInputView> inputView;
        if (FAILED(m_VideoDevice->CreateVideoProcessorInputView(srcTex, m_VpEnum.Get(), &ivDesc, &inputView)))
        {
            m_BackbufferVpOutView.Reset();
            m_Vp.Reset();
            m_VpEnum.Reset();
            if (!InitVideoProcessor(static_cast<int>(srcDesc.Width), static_cast<int>(srcDesc.Height), srcDesc.Format,
                                    srcHdr) ||
                FAILED(m_VideoDevice->CreateVideoProcessorInputView(srcTex, m_VpEnum.Get(), &ivDesc, &inputView)))
            {
                return false;
            }
        }

        // GPU AI Enhancement path (engineMode == 1):
        // Blit HW NV12/P010 -> offscreen 1:1 RGBA texture via VideoProcessor, then run FSR/CAS/Denoise/Optical-Flow HLSL.
        const bool useGpuEnhance = (m_EnhanceCfg.engineMode == 1 && m_EnhancePS && m_EnhanceCb && m_VS && m_Sampler);
        if (useGpuEnhance)
        {
            const DXGI_FORMAT enhanceFmt = m_SwapChainIsHdr ? DXGI_FORMAT_R10G10B10A2_UNORM : DXGI_FORMAT_B8G8R8A8_UNORM;
            if (EnsureEnhanceResourcesLocked(frameW, frameH, enhanceFmt))
            {
                const int nextIdx = 1 - m_EnhanceCurrIdx;
                if (!m_EnhanceVpOutView[nextIdx])
                {
                    D3D11_VIDEO_PROCESSOR_OUTPUT_VIEW_DESC eov{};
                    eov.ViewDimension = D3D11_VPOV_DIMENSION_TEXTURE2D;
                    m_VideoDevice->CreateVideoProcessorOutputView(
                        m_EnhanceTex[nextIdx].Get(), m_VpEnum.Get(), &eov, &m_EnhanceVpOutView[nextIdx]);
                }

                if (m_EnhanceVpOutView[nextIdx])
                {
                    RECT fullSrc{0, 0, frameW, frameH};
                    m_VideoContext->VideoProcessorSetStreamSourceRect(m_Vp.Get(), 0, TRUE, &fullSrc);
                    m_VideoContext->VideoProcessorSetStreamDestRect(m_Vp.Get(), 0, TRUE, &fullSrc);
                    m_VideoContext->VideoProcessorSetOutputTargetRect(m_Vp.Get(), TRUE, &fullSrc);

                    D3D11_VIDEO_PROCESSOR_STREAM eStream{};
                    eStream.Enable = TRUE;
                    eStream.pInputSurface = inputView.Get();

                    if (SUCCEEDED(m_VideoContext->VideoProcessorBlt(
                            m_Vp.Get(), m_EnhanceVpOutView[nextIdx].Get(), 0, 1, &eStream)))
                    {
                        const int prevIdx = m_EnhanceCurrIdx;
                        const bool hadPrev = m_EnhancePrevValid && (m_EnhanceSrv[prevIdx] != nullptr);
                        m_EnhanceCurrIdx = nextIdx;
                        m_EnhancePrevValid = true;
                        m_EnhanceLastWasPreConverted = true;

                        const uint64_t nowUs = NowMicros();
                        if (m_LastRealFrameUs > 0 && nowUs > m_LastRealFrameUs)
                        {
                            const double dt = static_cast<double>(nowUs - m_LastRealFrameUs);
                            if (dt >= 2000.0 && dt <= 250000.0)
                            {
                                m_AvgFrameIntervalUs = m_AvgFrameIntervalUs * 0.80 + dt * 0.20;
                            }
                        }
                        m_LastRealFrameUs = nowUs;
                        m_InterpPendingForFrame = (m_EnhanceCfg.frameInterpMode != 0 && hadPrev);

                        return RenderEnhancedQuadLocked(
                            m_EnhanceSrv[m_EnhanceCurrIdx].Get(),
                            hadPrev ? m_EnhanceSrv[prevIdx].Get() : nullptr,
                            frameW,
                            frameH,
                            srcHdr,
                            true,
                            0.0f,
                            syncInterval,
                            stats);
                    }
                }
            }
        }

        auto ensureOutputView = [&]() -> bool
        {
            if (m_BackbufferVpOutView) return true;
            ComPtr<ID3D11Texture2D> backbuffer;
            if (FAILED(m_SwapChain->GetBuffer(0, IID_PPV_ARGS(&backbuffer)))) return false;
            D3D11_VIDEO_PROCESSOR_OUTPUT_VIEW_DESC ovDesc{};
            ovDesc.ViewDimension = D3D11_VPOV_DIMENSION_TEXTURE2D;
            return SUCCEEDED(m_VideoDevice->CreateVideoProcessorOutputView(
                backbuffer.Get(), m_VpEnum.Get(), &ovDesc, &m_BackbufferVpOutView));
        };

        if (!ensureOutputView())
        {
            m_BackbufferVpOutView.Reset();
            m_Vp.Reset();
            m_VpEnum.Reset();
            if (!InitVideoProcessor(static_cast<int>(srcDesc.Width), static_cast<int>(srcDesc.Height), srcDesc.Format,
                                    srcHdr) ||
                FAILED(m_VideoDevice->CreateVideoProcessorInputView(srcTex, m_VpEnum.Get(), &ivDesc, &inputView)) ||
                !ensureOutputView())
            {
                return false;
            }
        }

        const float bgSdr[4] = {0.043f, 0.051f, 0.071f, 1.0f};
        const float bgHdr[4] = {0.0f, 0.0f, 0.0f, 1.0f};
        m_Context->ClearRenderTargetView(m_BackbufferRtv.Get(), m_SwapChainIsHdr ? bgHdr : bgSdr);

        double srcAspect = static_cast<double>(frameW) / std::max(1, frameH);
        double dstAspect = static_cast<double>(m_WindowWidth) / std::max(1, m_WindowHeight);
        RECT dstRect{0, 0, m_WindowWidth, m_WindowHeight};
        if (srcAspect > dstAspect)
        {
            int h = static_cast<int>(m_WindowWidth / srcAspect);
            int top = (m_WindowHeight - h) / 2;
            dstRect = {0, top, m_WindowWidth, top + h};
        }
        else
        {
            int w = static_cast<int>(m_WindowHeight * srcAspect);
            int left = (m_WindowWidth - w) / 2;
            dstRect = {left, 0, left + w, m_WindowHeight};
        }
        RECT srcRect{0, 0, frameW, frameH};

        m_VideoContext->VideoProcessorSetStreamSourceRect(m_Vp.Get(), 0, TRUE, &srcRect);
        m_VideoContext->VideoProcessorSetStreamDestRect(m_Vp.Get(), 0, TRUE, &dstRect);
        m_VideoContext->VideoProcessorSetOutputTargetRect(m_Vp.Get(), TRUE, &dstRect);

        D3D11_VIDEO_PROCESSOR_STREAM stream{};
        stream.Enable = TRUE;
        stream.pInputSurface = inputView.Get();

        if (FAILED(m_VideoContext->VideoProcessorBlt(m_Vp.Get(), m_BackbufferVpOutView.Get(), 0, 1, &stream)))
        {
            m_BackbufferVpOutView.Reset();
            m_Vp.Reset();
            m_VpEnum.Reset();
            if (!InitVideoProcessor(static_cast<int>(srcDesc.Width), static_cast<int>(srcDesc.Height), srcDesc.Format,
                                    srcHdr) ||
                FAILED(m_VideoDevice->CreateVideoProcessorInputView(srcTex, m_VpEnum.Get(), &ivDesc, &inputView)) ||
                !ensureOutputView())
            {
                return false;
            }
            m_VideoContext->VideoProcessorSetStreamSourceRect(m_Vp.Get(), 0, TRUE, &srcRect);
            m_VideoContext->VideoProcessorSetStreamDestRect(m_Vp.Get(), 0, TRUE, &dstRect);
            m_VideoContext->VideoProcessorSetOutputTargetRect(m_Vp.Get(), TRUE, &dstRect);
            stream.pInputSurface = inputView.Get();
            const HRESULT retryBltHr =
                m_VideoContext->VideoProcessorBlt(m_Vp.Get(), m_BackbufferVpOutView.Get(), 0, 1, &stream);
            if (FAILED(retryBltHr))
            {
                OSM_LOG_WARN("ClientVideoDecoder VideoProcessorBlt failed after reinit: hr=0x%08X",
                             static_cast<uint32_t>(retryBltHr));
                m_BackbufferVpOutView.Reset();
                return false;
            }
        }

        if (stats && !m_IsComposition && m_ShowOverlay.load())
        {
            DrawOverlay(*stats);
        }

        const HRESULT presentHr = m_SwapChain->Present(syncInterval, 0);
        m_DiagLastPresentHr.store(static_cast<uint32_t>(presentHr), std::memory_order_relaxed);
        if (FAILED(presentHr))
        {
            const uint32_t pf = m_DiagSwapPresentFails.fetch_add(1, std::memory_order_relaxed) + 1;
            if (pf <= 5 || (pf % 60) == 0)
            {
                OSM_LOG_WARN("ClientVideoDecoder HW SwapChain::Present failed: hr=0x%08X (fails=%u, sync=%u)",
                             static_cast<uint32_t>(presentHr), pf, syncInterval);
            }
            if (presentHr == DXGI_ERROR_DEVICE_REMOVED || presentHr == DXGI_ERROR_DEVICE_RESET)
            {
                m_NeedsKeyframe = true;
                m_DiagNeedsKeyframe.store(true, std::memory_order_relaxed);
                return false;
            }
        }
        else
        {
            m_DiagActualPresents.fetch_add(1, std::memory_order_relaxed);
        }
        return true;
    }

    void ClientVideoDecoder::RequestKeyframeReset()
    {
        std::lock_guard<std::mutex> lock(m_RenderMutex);
        if (m_CodecCtx)
        {
            avcodec_flush_buffers(m_CodecCtx);
        }
        m_ConsecutiveNoOutput = 0;
        m_NeedsKeyframe = true;
        m_DiagNeedsKeyframe.store(true, std::memory_order_relaxed);
    }

    bool ClientVideoDecoder::PresentD3D11Frame(AVFrame* frame, bool srcHdr, const OsmiumClientStats& stats,
                                               bool forceImmediatePresent)
    {
        // When user explicitly selected CPU AI Enhancement mode, transfer HW surface to system RAM
        // and execute the CPU SIMD/threaded enhancement pipeline cleanly.
        if (m_EnhanceCfg.engineMode == 2 && m_SwFrame)
        {
            av_frame_unref(m_SwFrame);
            if (av_hwframe_transfer_data(m_SwFrame, frame, 0) == 0)
            {
                m_SwFrame->color_range = frame->color_range;
                m_SwFrame->colorspace = frame->colorspace;
                m_SwFrame->color_primaries = frame->color_primaries;
                m_SwFrame->color_trc = frame->color_trc;
                if (PresentSoftwareFrame(m_SwFrame, srcHdr, stats, forceImmediatePresent))
                {
                    return true;
                }
            }
        }

        auto* srcTex = reinterpret_cast<ID3D11Texture2D*>(frame->data[0]);
        UINT subresource = static_cast<UINT>(reinterpret_cast<intptr_t>(frame->data[1]));
        if (!srcTex) return false;

        const UINT syncInterval = (forceImmediatePresent || !m_Vsync.load()) ? 0U : 1U;
        if (!RenderHwSurfaceLocked(srcTex, subresource, frame->width, frame->height, srcHdr, syncInterval,
                                   &stats))
        {
            return false;
        }

        D3D11_TEXTURE2D_DESC srcDesc{};
        srcTex->GetDesc(&srcDesc);
        if (!m_LastHwTex || m_LastHwW != static_cast<int>(srcDesc.Width) || m_LastHwH != static_cast<int>(srcDesc.
            Height) || m_LastHwFmt != srcDesc.Format)
        {
            m_LastHwTex.Reset();
            D3D11_TEXTURE2D_DESC copyDesc = srcDesc;
            copyDesc.ArraySize = 1;
            copyDesc.MipLevels = 1;
            copyDesc.Usage = D3D11_USAGE_DEFAULT;
            copyDesc.CPUAccessFlags = 0;
            copyDesc.MiscFlags = 0;
            copyDesc.BindFlags = (srcDesc.BindFlags & D3D11_BIND_DECODER)
                                     ? D3D11_BIND_DECODER
                                     : D3D11_BIND_SHADER_RESOURCE;
            if (SUCCEEDED(m_Device->CreateTexture2D(&copyDesc, nullptr, &m_LastHwTex)))
            {
                m_LastHwFmt = srcDesc.Format;
            }
        }
        if (m_LastHwTex)
        {
            m_Context->CopySubresourceRegion(m_LastHwTex.Get(), 0, 0, 0, 0, srcTex, subresource, nullptr);
        }
        m_LastHwW = frame->width;
        m_LastHwH = frame->height;
        m_LastHwHdr = srcHdr;
        m_HasLastFrame = true;
        m_LastWasHw = true;
        return true;
    }

    bool ClientVideoDecoder::RenderBgraQuadLocked(int fw, int fh, bool srcHdr, UINT syncInterval,
                                                  const OsmiumClientStats* stats)
    {
        if (!m_SwapChain || !m_BackbufferRtv || !m_VS || !m_PS || !m_BgraSrv) return false;

        const float bgSdr[4] = {0.043f, 0.051f, 0.071f, 1.0f};
        const float bgHdr[4] = {0.0f, 0.0f, 0.0f, 1.0f};
        m_Context->ClearRenderTargetView(m_BackbufferRtv.Get(), m_SwapChainIsHdr ? bgHdr : bgSdr);
        ID3D11RenderTargetView* rtv = m_BackbufferRtv.Get();
        m_Context->OMSetRenderTargets(1, &rtv, nullptr);

        uint32_t quadMode = 0;
        if (srcHdr && m_SwapChainIsHdr) quadMode = 1U;
        else if (srcHdr && !m_SwapChainIsHdr) quadMode = 2U;
        else if (!srcHdr && m_SwapChainIsHdr) quadMode = 3U;

        if (m_QuadCb)
        {
            D3D11_MAPPED_SUBRESOURCE cbMap{};
            if (SUCCEEDED(m_Context->Map(m_QuadCb.Get(), 0, D3D11_MAP_WRITE_DISCARD, 0, &cbMap)))
            {
                auto* cb = static_cast<CbQuadData*>(cbMap.pData);
                cb->quadMode = quadMode;
                cb->sdrRefNits = 200.0f;
                cb->pad[0] = cb->pad[1] = 0.0f;
                m_Context->Unmap(m_QuadCb.Get(), 0);
            }
        }

        double srcAspect = static_cast<double>(fw) / std::max(1, fh);
        double dstAspect = static_cast<double>(m_WindowWidth) / std::max(1, m_WindowHeight);
        D3D11_VIEWPORT vp{};
        vp.MinDepth = 0.0f;
        vp.MaxDepth = 1.0f;
        if (srcAspect > dstAspect)
        {
            vp.Width = static_cast<float>(m_WindowWidth);
            vp.Height = static_cast<float>(m_WindowWidth / srcAspect);
            vp.TopLeftX = 0.0f;
            vp.TopLeftY = (m_WindowHeight - vp.Height) * 0.5f;
        }
        else
        {
            vp.Height = static_cast<float>(m_WindowHeight);
            vp.Width = static_cast<float>(m_WindowHeight * srcAspect);
            vp.TopLeftY = 0.0f;
            vp.TopLeftX = (m_WindowWidth - vp.Width) * 0.5f;
        }
        m_Context->RSSetViewports(1, &vp);

        m_Context->IASetInputLayout(nullptr);
        m_Context->IASetPrimitiveTopology(D3D11_PRIMITIVE_TOPOLOGY_TRIANGLESTRIP);
        m_Context->VSSetShader(m_VS.Get(), nullptr, 0);
        m_Context->PSSetShader(m_PS.Get(), nullptr, 0);
        ID3D11Buffer* cbPtr = m_QuadCb.Get();
        m_Context->PSSetConstantBuffers(0, 1, &cbPtr);
        ID3D11ShaderResourceView* srv = m_BgraSrv.Get();
        m_Context->PSSetShaderResources(0, 1, &srv);
        ID3D11SamplerState* samp = m_Sampler.Get();
        m_Context->PSSetSamplers(0, 1, &samp);
        m_Context->Draw(4, 0);

        ID3D11ShaderResourceView* nullSrv = nullptr;
        m_Context->PSSetShaderResources(0, 1, &nullSrv);

        if (stats && !m_IsComposition && m_ShowOverlay.load())
        {
            DrawOverlay(*stats);
        }

        const HRESULT presentHr = m_SwapChain->Present(syncInterval, 0);
        m_DiagLastPresentHr.store(static_cast<uint32_t>(presentHr), std::memory_order_relaxed);
        if (FAILED(presentHr))
        {
            const uint32_t pf = m_DiagSwapPresentFails.fetch_add(1, std::memory_order_relaxed) + 1;
            if (pf <= 5 || (pf % 60) == 0)
            {
                OSM_LOG_WARN("ClientVideoDecoder SW SwapChain::Present failed: hr=0x%08X (fails=%u, sync=%u)",
                             static_cast<uint32_t>(presentHr), pf, syncInterval);
            }
        }
        else
        {
            m_DiagActualPresents.fetch_add(1, std::memory_order_relaxed);
        }
        return true;
    }

    bool ClientVideoDecoder::PresentSoftwareFrame(AVFrame* frame, bool srcHdr, const OsmiumClientStats& stats,
                                                  bool forceImmediatePresent)
    {
        if (!m_SwapChain || !m_BackbufferRtv || !m_VS || !m_PS) return false;

        int fw = frame->width;
        int fh = frame->height;
        auto fmt = static_cast<AVPixelFormat>(frame->format);
        int srcRange = (frame->color_range == AVCOL_RANGE_JPEG) ? 1 : 0;
        int srcHdrInt = srcHdr ? 1 : 0;
        AVPixelFormat dstSwsFmt = srcHdr ? AV_PIX_FMT_RGBA64LE : AV_PIX_FMT_BGRA;
        DXGI_FORMAT dstTexFmt = srcHdr ? DXGI_FORMAT_R16G16B16A16_UNORM : DXGI_FORMAT_B8G8R8A8_UNORM;

        if (!m_SwsCtx || m_SwsW != fw || m_SwsH != fh || m_SwsSrcFmt != fmt ||
            m_SwsSrcRange != srcRange || m_SwsSrcHdr != srcHdrInt)
        {
            if (m_SwsCtx) sws_freeContext(m_SwsCtx);
            m_SwsCtx = sws_getContext(fw, fh, fmt, fw, fh, dstSwsFmt, SWS_POINT, nullptr, nullptr, nullptr);
            if (m_SwsCtx)
            {
                const int* coeff = sws_getCoefficients(srcHdr ? SWS_CS_BT2020 : SWS_CS_ITU709);
                sws_setColorspaceDetails(m_SwsCtx, coeff, srcRange, coeff, 1, 0, 1 << 16, 1 << 16);
            }
            m_SwsW = fw;
            m_SwsH = fh;
            m_SwsSrcFmt = fmt;
            m_SwsSrcRange = srcRange;
            m_SwsSrcHdr = srcHdrInt;
        }
        if (!m_SwsCtx) return false;

        if (!m_BgraTex || m_BgraTexFmt != dstTexFmt || m_BgraTexW != fw || m_BgraTexH != fh)
        {
            m_BgraSrv.Reset();
            m_BgraTex.Reset();
            D3D11_TEXTURE2D_DESC td{};
            td.Width = static_cast<UINT>(fw);
            td.Height = static_cast<UINT>(fh);
            td.MipLevels = 1;
            td.ArraySize = 1;
            td.Format = dstTexFmt;
            td.SampleDesc.Count = 1;
            td.Usage = D3D11_USAGE_DYNAMIC;
            td.BindFlags = D3D11_BIND_SHADER_RESOURCE;
            td.CPUAccessFlags = D3D11_CPU_ACCESS_WRITE;
            if (FAILED(m_Device->CreateTexture2D(&td, nullptr, &m_BgraTex)) ||
                FAILED(m_Device->CreateShaderResourceView(m_BgraTex.Get(), nullptr, &m_BgraSrv)))
            {
                m_BgraTexFmt = DXGI_FORMAT_UNKNOWN;
                return false;
            }
            m_BgraTexFmt = dstTexFmt;
            m_BgraTexW = fw;
            m_BgraTexH = fh;
        }

        const bool useCpuEnhance = (m_EnhanceCfg.engineMode == 2 && !srcHdr);
        const bool useGpuEnhance = (m_EnhanceCfg.engineMode == 1 && m_EnhancePS && m_EnhanceCb && m_VS && m_Sampler);

        if (useCpuEnhance)
        {
            const size_t bufBytes = static_cast<size_t>(fw) * static_cast<size_t>(fh) * 4ULL;
            if (m_CpuBufW != fw || m_CpuBufH != fh || m_CpuWorkBuf.size() != bufBytes)
            {
                m_CpuWorkBuf.resize(bufBytes);
                m_CpuOutBuf.resize(bufBytes);
                m_CpuPrevBuf.resize(bufBytes);
                m_CpuBufW = fw;
                m_CpuBufH = fh;
                m_CpuPrevValid = false;
            }
            else if (!m_CpuOutBuf.empty())
            {
                m_CpuPrevBuf.swap(m_CpuOutBuf);
                m_CpuOutBuf.resize(bufBytes);
                m_CpuPrevValid = true;
            }

            uint8_t* workSlices[4] = {m_CpuWorkBuf.data(), nullptr, nullptr, nullptr};
            int workLinesizes[4] = {fw * 4, 0, 0, 0};
            sws_scale(m_SwsCtx, frame->data, frame->linesize, 0, fh, workSlices, workLinesizes);
            ApplyCpuEnhancement(m_CpuWorkBuf.data(), m_CpuOutBuf.data(), fw, fh, m_EnhanceCfg);

            D3D11_MAPPED_SUBRESOURCE mapped{};
            if (SUCCEEDED(m_Context->Map(m_BgraTex.Get(), 0, D3D11_MAP_WRITE_DISCARD, 0, &mapped)))
            {
                const int rowBytes = fw * 4;
                for (int y = 0; y < fh; ++y)
                {
                    memcpy(static_cast<uint8_t*>(mapped.pData) + static_cast<size_t>(y) * mapped.RowPitch,
                           m_CpuOutBuf.data() + static_cast<size_t>(y) * rowBytes,
                           static_cast<size_t>(rowBytes));
                }
                m_Context->Unmap(m_BgraTex.Get(), 0);
            }

            const uint64_t nowUs = NowMicros();
            if (m_LastRealFrameUs > 0 && nowUs > m_LastRealFrameUs)
            {
                const double dt = static_cast<double>(nowUs - m_LastRealFrameUs);
                if (dt >= 2000.0 && dt <= 250000.0)
                {
                    m_AvgFrameIntervalUs = m_AvgFrameIntervalUs * 0.80 + dt * 0.20;
                }
            }
            m_LastRealFrameUs = nowUs;
            m_InterpPendingForFrame = (m_EnhanceCfg.frameInterpMode != 0 && m_CpuPrevValid);
        }
        else
        {
            D3D11_MAPPED_SUBRESOURCE mapped{};
            if (SUCCEEDED(m_Context->Map(m_BgraTex.Get(), 0, D3D11_MAP_WRITE_DISCARD, 0, &mapped)))
            {
                uint8_t* dstSlices[4] = {static_cast<uint8_t*>(mapped.pData), nullptr, nullptr, nullptr};
                int dstLinesizes[4] = {static_cast<int>(mapped.RowPitch), 0, 0, 0};
                sws_scale(m_SwsCtx, frame->data, frame->linesize, 0, fh, dstSlices, dstLinesizes);
                m_Context->Unmap(m_BgraTex.Get(), 0);
            }
        }

        const UINT syncInterval = (forceImmediatePresent || !m_Vsync.load()) ? 0U : 1U;
        if (useGpuEnhance && EnsureEnhanceResourcesLocked(fw, fh, dstTexFmt))
        {
            const int nextIdx = 1 - m_EnhanceCurrIdx;
            m_Context->CopyResource(m_EnhanceTex[nextIdx].Get(), m_BgraTex.Get());
            const int prevIdx = m_EnhanceCurrIdx;
            const bool hadPrev = m_EnhancePrevValid && (m_EnhanceSrv[prevIdx] != nullptr);
            m_EnhanceCurrIdx = nextIdx;
            m_EnhancePrevValid = true;
            m_EnhanceLastWasPreConverted = false;

            const uint64_t nowUs = NowMicros();
            if (m_LastRealFrameUs > 0 && nowUs > m_LastRealFrameUs)
            {
                const double dt = static_cast<double>(nowUs - m_LastRealFrameUs);
                if (dt >= 2000.0 && dt <= 250000.0)
                {
                    m_AvgFrameIntervalUs = m_AvgFrameIntervalUs * 0.80 + dt * 0.20;
                }
            }
            m_LastRealFrameUs = nowUs;
            m_InterpPendingForFrame = (m_EnhanceCfg.frameInterpMode != 0 && hadPrev);

            if (!RenderEnhancedQuadLocked(
                    m_EnhanceSrv[m_EnhanceCurrIdx].Get(),
                    hadPrev ? m_EnhanceSrv[prevIdx].Get() : nullptr,
                    fw, fh, srcHdr, false, 0.0f, syncInterval, &stats))
            {
                return false;
            }
        }
        else if (!RenderBgraQuadLocked(fw, fh, srcHdr, syncInterval, &stats))
        {
            return false;
        }
        m_HasLastFrame = true;
        m_LastWasHw = false;
        return true;
    }

    void ClientVideoDecoder::DrawOverlay(const OsmiumClientStats& stats)
    {
        if (!m_D2DFactory || !m_TextFormat || !m_SwapChain) return;

        if (!m_D2DRenderTarget)
        {
            ComPtr<IDXGISurface> surface;
            if (FAILED(m_SwapChain->GetBuffer(0, IID_PPV_ARGS(&surface)))) return;
            D2D1_RENDER_TARGET_PROPERTIES props = D2D1::RenderTargetProperties(
                D2D1_RENDER_TARGET_TYPE_DEFAULT,
                D2D1::PixelFormat(DXGI_FORMAT_UNKNOWN, D2D1_ALPHA_MODE_PREMULTIPLIED));
            if (FAILED(m_D2DFactory->CreateDxgiSurfaceRenderTarget(surface.Get(), &props, &m_D2DRenderTarget)))
            {
                return;
            }
            m_D2DRenderTarget->CreateSolidColorBrush(D2D1::ColorF(0.05f, 0.06f, 0.09f, 0.78f), &m_BgBrush);
            m_D2DRenderTarget->CreateSolidColorBrush(D2D1::ColorF(0.45f, 0.85f, 1.0f, 1.0f), &m_TextBrush);
        }

        if (!m_D2DRenderTarget || !m_BgBrush || !m_TextBrush) return;

        const wchar_t* routeLabel =
            stats.transportRoute == 5
                ? L"Tailscale"
                : (stats.transportRoute == 4
                       ? L"Relay"
                       : (stats.transportRoute == 1
                              ? L"LAN IPv4"
                              : (stats.transportRoute == 2 ? L"IPv6" : L"Direct")));
        wchar_t hud[512];
        swprintf_s(
            hud,
            L"Osmium Stream  |  %dx%d  %.1f FPS  |  %.2f Mbps\n"
            L"Decoder: %S (%S)  |  Decode: %.2f ms  |  RTT: %u ms\n"
            L"Transport: %s (%S)  |  Dropped: %u  |  Ctrl+Alt+Shift+Q Exit",
            stats.videoWidth, stats.videoHeight, stats.fps, stats.bitrateMbps,
            m_CodecName.c_str(), m_DecoderName.c_str(), stats.decodeLatencyMs, stats.rttMs,
            routeLabel, stats.peerEndpoint, stats.droppedFrames);

        m_D2DRenderTarget->BeginDraw();
        D2D1_ROUNDED_RECT bgRect = D2D1::RoundedRect(D2D1::RectF(14.0f, 14.0f, 590.0f, 78.0f), 8.0f, 8.0f);
        m_D2DRenderTarget->FillRoundedRectangle(&bgRect, m_BgBrush.Get());
        D2D1_RECT_F textRect = D2D1::RectF(24.0f, 20.0f, 582.0f, 74.0f);
        m_D2DRenderTarget->DrawTextW(hud, static_cast<UINT32>(wcslen(hud)), m_TextFormat.Get(), &textRect,
                                     m_TextBrush.Get());
        m_D2DRenderTarget->EndDraw();
    }

    void ClientVideoDecoder::UpdateOverlayStats(const OsmiumClientStats&)
    {
    }

    ClientVideoDecoder::DiagStats ClientVideoDecoder::GetDiagStats() const
    {
        DiagStats d{};
        d.needsKeyRejects = m_DiagNeedsKeyRejects.load(std::memory_order_relaxed);
        d.sendPktErrors = m_DiagSendPktErrors.load(std::memory_order_relaxed);
        d.recvFrameErrors = m_DiagRecvFrameErrors.load(std::memory_order_relaxed);
        d.eagainNoOutputs = m_DiagEagainNoOutputs.load(std::memory_order_relaxed);
        d.flushes = m_DiagFlushes.load(std::memory_order_relaxed);
        d.actualPresents = m_DiagActualPresents.load(std::memory_order_relaxed);
        d.presentHwFails = m_DiagPresentHwFails.load(std::memory_order_relaxed);
        d.presentSwFails = m_DiagPresentSwFails.load(std::memory_order_relaxed);
        d.swapPresentFails = m_DiagSwapPresentFails.load(std::memory_order_relaxed);
        d.lastSendErr = m_DiagLastSendErr.load(std::memory_order_relaxed);
        d.lastRecvErr = m_DiagLastRecvErr.load(std::memory_order_relaxed);
        d.lastPresentHr = m_DiagLastPresentHr.load(std::memory_order_relaxed);
        d.lastResizeHr = m_DiagLastResizeHr.load(std::memory_order_relaxed);
        d.needsKeyframeNow = m_DiagNeedsKeyframe.load(std::memory_order_relaxed);
        return d;
    }
}
