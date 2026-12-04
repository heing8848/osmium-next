#include "ClientMicCapture.h"

#include <functiondiscoverykeys_devpkey.h>
#include <objbase.h>
#include <algorithm>
#include <cmath>
#include <cstring>
#include <cwctype>

#ifndef AUDCLNT_STREAMFLAGS_AUTOCONVERTPCM
#define AUDCLNT_STREAMFLAGS_AUTOCONVERTPCM 0x80000000
#endif
#ifndef AUDCLNT_STREAMFLAGS_SRC_DEFAULT_QUALITY
#define AUDCLNT_STREAMFLAGS_SRC_DEFAULT_QUALITY 0x08000000
#endif

namespace osmium
{
    using Microsoft::WRL::ComPtr;

    namespace
    {
        std::string WideToUtf8(const wchar_t* wide)
        {
            if (!wide || !*wide) return {};
            int n = WideCharToMultiByte(CP_UTF8, 0, wide, -1, nullptr, 0, nullptr, nullptr);
            if (n <= 1) return {};
            std::string s(static_cast<size_t>(n - 1), '\0');
            WideCharToMultiByte(CP_UTF8, 0, wide, -1, s.data(), n, nullptr, nullptr);
            return s;
        }

        std::wstring Utf8ToWideLocal(const std::string& utf8)
        {
            if (utf8.empty()) return {};
            int n = MultiByteToWideChar(CP_UTF8, 0, utf8.data(), static_cast<int>(utf8.size()), nullptr, 0);
            if (n <= 0) return {};
            std::wstring w(static_cast<size_t>(n), L'\0');
            MultiByteToWideChar(CP_UTF8, 0, utf8.data(), static_cast<int>(utf8.size()), w.data(), n);
            return w;
        }

        bool ContainsInsensitive(const std::wstring& hay, const wchar_t* needle)
        {
            if (!needle || !*needle) return false;
            std::wstring h = hay;
            std::wstring n = needle;
            for (auto& c : h) c = static_cast<wchar_t>(towlower(c));
            for (auto& c : n) c = static_cast<wchar_t>(towlower(c));
            return h.find(n) != std::wstring::npos;
        }

        bool IsOsmiumVirtualMicName(const std::wstring& name)
        {
            return ContainsInsensitive(name, L"osmium virtual");
        }

        bool IsLoopbackOrRemoteVirtualMicName(const std::wstring& name)
        {
            return IsOsmiumVirtualMicName(name) ||
                   ContainsInsensitive(name, L"stereo mix") ||
                   ContainsInsensitive(name, L"立体声混音") ||
                   ContainsInsensitive(name, L"what u hear") ||
                   ContainsInsensitive(name, L"您听到的声音") ||
                   ContainsInsensitive(name, L"uu远程") ||
                   ContainsInsensitive(name, L"todesk") ||
                   ContainsInsensitive(name, L"sunlogin") ||
                   ContainsInsensitive(name, L"向日葵") ||
                   ContainsInsensitive(name, L"parsec virtual") ||
                   ContainsInsensitive(name, L"steam streaming") ||
                   ContainsInsensitive(name, L"vb-audio") ||
                   ContainsInsensitive(name, L"cable output");
        }
    }

    ClientMicCapture::~ClientMicCapture()
    {
        Stop();
    }

    std::vector<OsmiumAudioDeviceInfo> ClientMicCapture::EnumerateMicDevices()
    {
        std::vector<OsmiumAudioDeviceInfo> result;
        HRESULT hrCom = CoInitializeEx(nullptr, COINIT_MULTITHREADED);

        {
            ComPtr<IMMDeviceEnumerator> en;
            HRESULT hrEnum = CoCreateInstance(__uuidof(MMDeviceEnumerator), nullptr, CLSCTX_ALL, IID_PPV_ARGS(&en));
            if (FAILED(hrEnum))
            {
                OSM_LOG_WARN("ClientMicCapture::EnumerateMicDevices: CoCreateInstance(MMDeviceEnumerator) failed (hr=0x%08X)",
                             static_cast<unsigned>(hrEnum));
            }
            if (SUCCEEDED(hrEnum) && en)
            {
                std::wstring defaultId;
                ComPtr<IMMDevice> defDev;
                if (SUCCEEDED(en->GetDefaultAudioEndpoint(eCapture, eConsole, &defDev)))
                {
                    LPWSTR wid = nullptr;
                    if (SUCCEEDED(defDev->GetId(&wid)) && wid)
                    {
                        defaultId = wid;
                        CoTaskMemFree(wid);
                    }
                }

                ComPtr<IMMDeviceCollection> col;
                if (SUCCEEDED(en->EnumAudioEndpoints(eCapture, DEVICE_STATE_ACTIVE, &col)))
                {
                    std::vector<OsmiumAudioDeviceInfo> physical;
                    std::vector<OsmiumAudioDeviceInfo> secondary;
                    UINT count = 0;
                    col->GetCount(&count);
                    for (UINT i = 0; i < count; ++i)
                    {
                        ComPtr<IMMDevice> dev;
                        if (FAILED(col->Item(i, &dev))) continue;

                        LPWSTR wid = nullptr;
                        if (FAILED(dev->GetId(&wid)) || !wid) continue;
                        std::wstring idW(wid);
                        CoTaskMemFree(wid);

                        std::wstring friendlyW = L"Microphone";
                        ComPtr<IPropertyStore> ps;
                        if (SUCCEEDED(dev->OpenPropertyStore(STGM_READ, &ps)))
                        {
                            PROPVARIANT pv{};
                            PropVariantInit(&pv);
                            if (SUCCEEDED(ps->GetValue(PKEY_Device_FriendlyName, &pv)) && pv.vt == VT_LPWSTR && pv.
                                pwszVal)
                            {
                                friendlyW = pv.pwszVal;
                            }
                            PropVariantClear(&pv);
                        }

                        if (IsOsmiumVirtualMicName(friendlyW))
                        {
                            continue;
                        }

                        const bool isVirtualOrLoopback = IsLoopbackOrRemoteVirtualMicName(friendlyW);
                        OsmiumAudioDeviceInfo info{};
                        info.isDefault = (!isVirtualOrLoopback && !defaultId.empty() && idW == defaultId) ? 1 : 0;
                        CopyStringSafe(info.id, sizeof(info.id), WideToUtf8(idW.c_str()));
                        CopyStringSafe(info.name, sizeof(info.name), WideToUtf8(friendlyW.c_str()));
                        if (isVirtualOrLoopback)
                        {
                            secondary.push_back(info);
                        }
                        else
                        {
                            physical.push_back(info);
                        }
                    }

                    // If Windows default capture device is a remote virtual mic (e.g. UU远程/ToDesk) or loopback,
                    // automatically promote the first real physical microphone to default so the UI never auto-picks
                    // a silent virtual mic from another remote desktop app.
                    if (!physical.empty())
                    {
                        bool anyDef = false;
                        for (const auto& m : physical)
                        {
                            if (m.isDefault != 0)
                            {
                                anyDef = true;
                                break;
                            }
                        }
                        if (!anyDef)
                        {
                            physical[0].isDefault = 1;
                        }
                    }
                    else if (!secondary.empty())
                    {
                        secondary[0].isDefault = 1;
                    }

                    result.reserve(physical.size() + secondary.size());
                    for (auto& m : physical)
                    {
                        m.index = static_cast<int32_t>(result.size());
                        result.push_back(m);
                    }
                    for (auto& m : secondary)
                    {
                        m.index = static_cast<int32_t>(result.size());
                        result.push_back(m);
                    }
                }
            }
        }

        if (SUCCEEDED(hrCom)) CoUninitialize();
        return result;
    }

    bool ClientMicCapture::Start(const std::string& deviceIdUtf8, EncodedMicCallback callback)
    {
        Stop();
        m_Callback = std::move(callback);
        m_StopFlag.store(false);
        m_Running.store(true);
        m_Thread = std::thread(&ClientMicCapture::CaptureThreadProc, this, deviceIdUtf8);
        return true;
    }

    void ClientMicCapture::Stop()
    {
        m_StopFlag.store(true);
        if (m_Thread.joinable())
        {
            m_Thread.join();
        }
        m_Running.store(false);
    }

    void ClientMicCapture::CaptureThreadProc(std::string deviceIdUtf8)
    {
        SetThreadPriority(GetCurrentThread(), THREAD_PRIORITY_ABOVE_NORMAL);
        HRESULT hrCom = CoInitializeEx(nullptr, COINIT_MULTITHREADED);

        ComPtr<IMMDeviceEnumerator> en;
        ComPtr<IMMDevice> device;
        ComPtr<IAudioClient> client;
        ComPtr<IAudioCaptureClient> capture;
        WAVEFORMATEX* mixFmt = nullptr;
        OpusEncoder* opus = nullptr;
        SwrContext* swr = nullptr;
        HANDLE audioEvent = CreateEventW(nullptr, FALSE, FALSE, nullptr);
        bool useEventDriven = false;

        auto cleanup = [&]()
        {
            m_Running.store(false);
            if (mixFmt)
            {
                CoTaskMemFree(mixFmt);
                mixFmt = nullptr;
            }
            capture.Reset();
            if (client)
            {
                client->Stop();
                client.Reset();
            }
            if (audioEvent)
            {
                CloseHandle(audioEvent);
                audioEvent = nullptr;
            }
            device.Reset();
            en.Reset();
            if (swr)
            {
                swr_free(&swr);
                swr = nullptr;
            }
            if (opus)
            {
                opus_encoder_destroy(opus);
                opus = nullptr;
            }
            if (SUCCEEDED(hrCom)) CoUninitialize();
        };

        HRESULT hrEnum = CoCreateInstance(__uuidof(MMDeviceEnumerator), nullptr, CLSCTX_ALL, IID_PPV_ARGS(&en));
        if (FAILED(hrEnum) || !en)
        {
            OSM_LOG_ERROR("ClientMicCapture: CoCreateInstance(MMDeviceEnumerator) failed (hr=0x%08X)",
                          static_cast<unsigned>(hrEnum));
            cleanup();
            return;
        }

        auto pickRealPhysicalMic = [&]() -> ComPtr<IMMDevice>
        {
            auto readFriendlyName = [](IMMDevice* dev) -> std::wstring
            {
                if (!dev) return {};
                ComPtr<IPropertyStore> ps;
                if (FAILED(dev->OpenPropertyStore(STGM_READ, &ps)) || !ps) return {};
                PROPVARIANT pv{};
                PropVariantInit(&pv);
                std::wstring out;
                if (SUCCEEDED(ps->GetValue(PKEY_Device_FriendlyName, &pv)) && pv.vt == VT_LPWSTR && pv.pwszVal)
                {
                    out = pv.pwszVal;
                }
                PropVariantClear(&pv);
                return out;
            };
            auto isOsmiumVirtualMic = [&](IMMDevice* dev) -> bool
            {
                return IsOsmiumVirtualMicName(readFriendlyName(dev));
            };
            auto isLoopbackOrRemoteVirtualMic = [&](IMMDevice* dev) -> bool
            {
                return IsLoopbackOrRemoteVirtualMicName(readFriendlyName(dev));
            };

            ComPtr<IMMDevice> chosen;
            if (!deviceIdUtf8.empty())
            {
                std::wstring wid = Utf8ToWideLocal(deviceIdUtf8);
                if (SUCCEEDED(en->GetDevice(wid.c_str(), &chosen)) && chosen)
                {
                    DWORD state = 0;
                    if (SUCCEEDED(chosen->GetState(&state)) && state == DEVICE_STATE_ACTIVE &&
                        !isOsmiumVirtualMic(chosen.Get()))
                    {
                        return chosen;
                    }
                }
                chosen.Reset();
            }
            if (SUCCEEDED(en->GetDefaultAudioEndpoint(eCapture, eConsole, &chosen)) && chosen)
            {
                if (!isLoopbackOrRemoteVirtualMic(chosen.Get())) return chosen;
                chosen.Reset();
            }
            if (SUCCEEDED(en->GetDefaultAudioEndpoint(eCapture, eCommunications, &chosen)) && chosen)
            {
                if (!isLoopbackOrRemoteVirtualMic(chosen.Get())) return chosen;
                chosen.Reset();
            }
            // Fallback: prefer first active physical mic (avoiding loopback mixers and virtual remote mics)
            ComPtr<IMMDevice> secondaryFallback;
            ComPtr<IMMDeviceCollection> col;
            if (SUCCEEDED(en->EnumAudioEndpoints(eCapture, DEVICE_STATE_ACTIVE, &col)) && col)
            {
                UINT cnt = 0;
                col->GetCount(&cnt);
                for (UINT i = 0; i < cnt; ++i)
                {
                    ComPtr<IMMDevice> cand;
                    if (SUCCEEDED(col->Item(i, &cand)) && cand && !isOsmiumVirtualMic(cand.Get()))
                    {
                        if (!isLoopbackOrRemoteVirtualMic(cand.Get()))
                        {
                            return cand;
                        }
                        if (!secondaryFallback)
                        {
                            secondaryFallback = cand;
                        }
                    }
                }
            }
            return secondaryFallback;
        };

        auto getDeviceFriendlyName = [](IMMDevice* dev) -> std::string
        {
            if (!dev) return "unknown";
            ComPtr<IPropertyStore> ps;
            if (FAILED(dev->OpenPropertyStore(STGM_READ, &ps)) || !ps) return "unknown";
            PROPVARIANT pv{};
            PropVariantInit(&pv);
            std::string name = "unknown";
            if (SUCCEEDED(ps->GetValue(PKEY_Device_FriendlyName, &pv)) && pv.vt == VT_LPWSTR && pv.pwszVal)
            {
                name = WideToUtf8(pv.pwszVal);
            }
            PropVariantClear(&pv);
            return name;
        };

        bool useAutoConvertFloat48k = false;
        bool loggedFirstNonSilent = false;
        uint32_t openFailCount = 0;

        auto openMicPipeline = [&]() -> bool
        {
            if (client) client->Stop();
            capture.Reset();
            client.Reset();
            device.Reset();
            if (mixFmt) { CoTaskMemFree(mixFmt); mixFmt = nullptr; }
            if (swr) { swr_free(&swr); swr = nullptr; }
            useEventDriven = false;
            useAutoConvertFloat48k = false;

            device = pickRealPhysicalMic();
            if (!device)
            {
                if (openFailCount++ == 0)
                {
                    OSM_LOG_WARN("ClientMicCapture: no active physical microphone endpoint found (requestedId='%s')",
                                 deviceIdUtf8.c_str());
                }
                return false;
            }
            const std::string devName = getDeviceFriendlyName(device.Get());

            HRESULT hr = device->Activate(__uuidof(IAudioClient), CLSCTX_ALL, nullptr,
                                          reinterpret_cast<void**>(client.GetAddressOf()));
            if (FAILED(hr) || !client)
            {
                if (openFailCount++ < 3)
                {
                    OSM_LOG_WARN("ClientMicCapture: Activate(IAudioClient) failed on '%s' (hr=0x%08X)",
                                 devName.c_str(), static_cast<unsigned>(hr));
                }
                return false;
            }

            hr = client->GetMixFormat(&mixFmt);
            if (FAILED(hr) || !mixFmt)
            {
                if (openFailCount++ < 3)
                {
                    OSM_LOG_WARN("ClientMicCapture: GetMixFormat failed on '%s' (hr=0x%08X)",
                                 devName.c_str(), static_cast<unsigned>(hr));
                }
                return false;
            }

            auto tryInitAutoConvert48kStereoFloat = [&]() -> bool
            {
                client.Reset();
                if (FAILED(device->Activate(__uuidof(IAudioClient), CLSCTX_ALL, nullptr,
                                            reinterpret_cast<void**>(client.GetAddressOf()))) || !client)
                {
                    return false;
                }
                WAVEFORMATEX reqFmt{};
                reqFmt.wFormatTag = WAVE_FORMAT_IEEE_FLOAT;
                reqFmt.nChannels = 2;
                reqFmt.nSamplesPerSec = 48000;
                reqFmt.wBitsPerSample = 32;
                reqFmt.nBlockAlign = 8;
                reqFmt.nAvgBytesPerSec = 48000 * 8;
                reqFmt.cbSize = 0;

                const DWORD acFlags = AUDCLNT_STREAMFLAGS_AUTOCONVERTPCM | AUDCLNT_STREAMFLAGS_SRC_DEFAULT_QUALITY;
                HRESULT hrAc = client->Initialize(AUDCLNT_SHAREMODE_SHARED, acFlags, 0, 0, &reqFmt, nullptr);
                if (FAILED(hrAc))
                {
                    OSM_LOG_WARN("ClientMicCapture: AUTOCONVERTPCM 48kHz stereo float init failed on '%s' (hr=0x%08X)",
                                 devName.c_str(), static_cast<unsigned>(hrAc));
                    return false;
                }
                useEventDriven = false;
                useAutoConvertFloat48k = true;
                return true;
            };

            bool rawFormatSupported = true;
            AVSampleFormat inFmt = AV_SAMPLE_FMT_FLT;
            if (mixFmt->wFormatTag == WAVE_FORMAT_PCM ||
                (mixFmt->wFormatTag == WAVE_FORMAT_EXTENSIBLE &&
                 mixFmt->cbSize >= 22 &&
                 reinterpret_cast<WAVEFORMATEXTENSIBLE*>(mixFmt)->SubFormat == KSDATAFORMAT_SUBTYPE_PCM))
            {
                if (mixFmt->wBitsPerSample == 16) inFmt = AV_SAMPLE_FMT_S16;
                else if (mixFmt->wBitsPerSample == 32) inFmt = AV_SAMPLE_FMT_S32;
                else rawFormatSupported = false; // e.g. packed 24-bit PCM -> let WASAPI AUTOCONVERTPCM handle it
            }
            else if (mixFmt->wFormatTag == WAVE_FORMAT_IEEE_FLOAT ||
                     (mixFmt->wFormatTag == WAVE_FORMAT_EXTENSIBLE &&
                      mixFmt->cbSize >= 22 &&
                      reinterpret_cast<WAVEFORMATEXTENSIBLE*>(mixFmt)->SubFormat == KSDATAFORMAT_SUBTYPE_IEEE_FLOAT))
            {
                inFmt = AV_SAMPLE_FMT_FLT;
            }
            else
            {
                rawFormatSupported = false;
            }

            bool initialized = false;
            if (rawFormatSupported)
            {
                if (audioEvent &&
                    SUCCEEDED(client->Initialize(AUDCLNT_SHAREMODE_SHARED, AUDCLNT_STREAMFLAGS_EVENTCALLBACK, 0, 0, mixFmt, nullptr)) &&
                    SUCCEEDED(client->SetEventHandle(audioEvent)))
                {
                    useEventDriven = true;
                    initialized = true;
                }
                else
                {
                    // Re-activate fresh IAudioClient to avoid AUDCLNT_E_ALREADY_INITIALIZED if SetEventHandle failed
                    client.Reset();
                    if (SUCCEEDED(device->Activate(__uuidof(IAudioClient), CLSCTX_ALL, nullptr,
                                                   reinterpret_cast<void**>(client.GetAddressOf()))) &&
                        client &&
                        SUCCEEDED(client->Initialize(AUDCLNT_SHAREMODE_SHARED, 0, 0, 0, mixFmt, nullptr)))
                    {
                        initialized = true;
                    }
                }
            }

            if (initialized)
            {
                AVChannelLayout outLayout{}, inLayout{};
                av_channel_layout_default(&outLayout, 2);
                bool layoutSet = false;
                if (mixFmt->wFormatTag == WAVE_FORMAT_EXTENSIBLE && mixFmt->cbSize >= 22)
                {
                    const auto* wfex = reinterpret_cast<const WAVEFORMATEXTENSIBLE*>(mixFmt);
                    if (wfex->dwChannelMask != 0 &&
                        av_channel_layout_from_mask(&inLayout, wfex->dwChannelMask) == 0 &&
                        inLayout.nb_channels == mixFmt->nChannels)
                    {
                        layoutSet = true;
                    }
                }
                if (!layoutSet) av_channel_layout_default(&inLayout, mixFmt->nChannels);

                int swrRc = swr_alloc_set_opts2(&swr, &outLayout, AV_SAMPLE_FMT_FLT, 48000,
                                                &inLayout, inFmt, static_cast<int>(mixFmt->nSamplesPerSec), 0, nullptr);
                if (swrRc >= 0) swrRc = swr_init(swr);
                av_channel_layout_uninit(&outLayout);
                av_channel_layout_uninit(&inLayout);
                if (swrRc < 0)
                {
                    OSM_LOG_WARN("ClientMicCapture: swr_init failed on '%s' (fmt=0x%X %uHz %uch %ubit, rc=%d); trying AUTOCONVERTPCM fallback",
                                 devName.c_str(), mixFmt->wFormatTag, mixFmt->nSamplesPerSec,
                                 mixFmt->nChannels, mixFmt->wBitsPerSample, swrRc);
                    if (swr) { swr_free(&swr); swr = nullptr; }
                    initialized = tryInitAutoConvert48kStereoFloat();
                }
            }
            else
            {
                OSM_LOG_WARN("ClientMicCapture: raw WASAPI init failed on '%s' (fmt=0x%X %uHz %uch %ubit); trying AUTOCONVERTPCM fallback",
                             devName.c_str(), mixFmt->wFormatTag, mixFmt->nSamplesPerSec,
                             mixFmt->nChannels, mixFmt->wBitsPerSample);
                initialized = tryInitAutoConvert48kStereoFloat();
            }

            if (!initialized)
            {
                openFailCount++;
                return false;
            }

            hr = client->GetService(IID_PPV_ARGS(&capture));
            if (FAILED(hr) || !capture)
            {
                if (openFailCount++ < 3)
                {
                    OSM_LOG_WARN("ClientMicCapture: GetService(IAudioCaptureClient) failed on '%s' (hr=0x%08X)",
                                 devName.c_str(), static_cast<unsigned>(hr));
                }
                return false;
            }

            hr = client->Start();
            if (FAILED(hr))
            {
                if (openFailCount++ < 3)
                {
                    OSM_LOG_WARN("ClientMicCapture: IAudioClient::Start failed on '%s' (hr=0x%08X)",
                                 devName.c_str(), static_cast<unsigned>(hr));
                }
                return false;
            }

            openFailCount = 0;
            OSM_LOG_INFO("Client WASAPI microphone capture started: '%s' (%u Hz, %u ch, %ubit, autoConvert=%d, event=%d -> 48kHz stereo Opus)",
                         devName.c_str(),
                         useAutoConvertFloat48k ? 48000u : mixFmt->nSamplesPerSec,
                         useAutoConvertFloat48k ? 2u : mixFmt->nChannels,
                         useAutoConvertFloat48k ? 32u : mixFmt->wBitsPerSample,
                         useAutoConvertFloat48k ? 1 : 0,
                         useEventDriven ? 1 : 0);
            return true;
        };

        int opusErr = OPUS_OK;
        opus = opus_encoder_create(48000, 2, OPUS_APPLICATION_VOIP, &opusErr);
        if (!opus || opusErr != OPUS_OK)
        {
            OSM_LOG_ERROR("ClientMicCapture: opus_encoder_create(48000, 2, VOIP) failed (err=%d)", opusErr);
            cleanup();
            return;
        }
        opus_encoder_ctl(opus, OPUS_SET_BITRATE(64000));
        opus_encoder_ctl(opus, OPUS_SET_COMPLEXITY(6));
        opus_encoder_ctl(opus, OPUS_SET_SIGNAL(OPUS_SIGNAL_VOICE));
        opus_encoder_ctl(opus, OPUS_SET_INBAND_FEC(1));
        opus_encoder_ctl(opus, OPUS_SET_PACKET_LOSS_PERC(10));
        opus_encoder_ctl(opus, OPUS_SET_DTX(0));

        bool loggedInitialUnavail = false;
        while (!m_StopFlag.load() && !openMicPipeline())
        {
            if (!loggedInitialUnavail)
            {
                loggedInitialUnavail = true;
                OSM_LOG_WARN("Client microphone currently unavailable; retrying periodically until ready");
            }
            for (int i = 0; i < 10 && !m_StopFlag.load(); ++i) Sleep(100);
        }
        if (m_StopFlag.load())
        {
            cleanup();
            return;
        }

        m_Running.store(true);

        constexpr int kFrameSamples = 960;
        constexpr size_t kFrameFloats = static_cast<size_t>(kFrameSamples) * 2;
        std::vector<float> fifo;
        fifo.reserve(kFrameFloats * 8);
        size_t fifoReadPos = 0;
        std::vector<float> resampled(4096 * 2);
        uint8_t opusBuf[1500]{};

        while (!m_StopFlag.load())
        {
            UINT32 pktLen = 0;
            HRESULT hrPkt = capture ? capture->GetNextPacketSize(&pktLen) : E_FAIL;
            if (FAILED(hrPkt))
            {
                OSM_LOG_WARN("Client microphone invalidated/disconnected (hr=0x%08X); attempting reopen",
                             static_cast<unsigned>(hrPkt));
                fifo.clear();
                fifoReadPos = 0;
                Sleep(300);
                if (!openMicPipeline())
                {
                    Sleep(700);
                }
                continue;
            }
            if (pktLen == 0)
            {
                if (useEventDriven && audioEvent)
                {
                    WaitForSingleObject(audioEvent, 15);
                }
                else
                {
                    Sleep(4);
                }
                continue;
            }

            while (pktLen > 0 && !m_StopFlag.load())
            {
                BYTE* pData = nullptr;
                UINT32 numFrames = 0;
                DWORD flags = 0;
                if (FAILED(capture->GetBuffer(&pData, &numFrames, &flags, nullptr, nullptr))) break;

                if (numFrames > 0)
                {
                    if ((flags & AUDCLNT_BUFFERFLAGS_SILENT) || m_Muted.load())
                    {
                        const uint32_t inRate = useAutoConvertFloat48k ? 48000u : mixFmt->nSamplesPerSec;
                        size_t outCount = static_cast<size_t>((uint64_t(numFrames) * 48000ULL) / inRate);
                        fifo.insert(fifo.end(), outCount * 2, 0.0f);
                    }
                    else if (useAutoConvertFloat48k)
                    {
                        const auto* flt = reinterpret_cast<const float*>(pData);
                        const size_t totalFloats = static_cast<size_t>(numFrames) * 2;
                        if (!loggedFirstNonSilent)
                        {
                            float peak = 0.0f;
                            for (size_t i = 0; i < totalFloats; ++i)
                            {
                                float a = std::fabs(flt[i]);
                                if (a > peak) peak = a;
                            }
                            if (peak > 0.002f)
                            {
                                loggedFirstNonSilent = true;
                                OSM_LOG_INFO("ClientMicCapture captured first non-silent audio frame (peak=%.3f, autoConvert=1)", peak);
                            }
                        }
                        fifo.insert(fifo.end(), flt, flt + totalFloats);
                    }
                    else
                    {
                        const uint8_t* inPtr[1] = {pData};
                        int maxOut = static_cast<int>(swr_get_out_samples(swr, static_cast<int>(numFrames))) + 64;
                        if (static_cast<int>(resampled.size()) < maxOut * 2)
                        {
                            resampled.resize(static_cast<size_t>(maxOut) * 2);
                        }
                        uint8_t* outPtr[1] = {reinterpret_cast<uint8_t*>(resampled.data())};
                        int converted = swr_convert(swr, outPtr, maxOut, inPtr, static_cast<int>(numFrames));
                        if (converted > 0)
                        {
                            const size_t totalFloats = static_cast<size_t>(converted) * 2;
                            if (!loggedFirstNonSilent)
                            {
                                float peak = 0.0f;
                                for (size_t i = 0; i < totalFloats; ++i)
                                {
                                    float a = std::fabs(resampled[i]);
                                    if (a > peak) peak = a;
                                }
                                if (peak > 0.002f)
                                {
                                    loggedFirstNonSilent = true;
                                    OSM_LOG_INFO("ClientMicCapture captured first non-silent audio frame (peak=%.3f, autoConvert=0)", peak);
                                }
                            }
                            fifo.insert(fifo.end(), resampled.data(), resampled.data() + totalFloats);
                        }
                    }
                }

                capture->ReleaseBuffer(numFrames);

                while (fifo.size() - fifoReadPos >= kFrameFloats)
                {
                    int encoded = opus_encode_float(opus, fifo.data() + fifoReadPos, kFrameSamples, opusBuf,
                                                    sizeof(opusBuf));
                    if (encoded > 0 && m_Callback)
                    {
                        m_Callback(opusBuf, encoded, kFrameSamples);
                    }
                    fifoReadPos += kFrameFloats;
                }
                if (fifoReadPos == fifo.size())
                {
                    fifo.clear();
                    fifoReadPos = 0;
                }
                else if (fifoReadPos >= kFrameFloats * 4)
                {
                    fifo.erase(fifo.begin(), fifo.begin() + static_cast<ptrdiff_t>(fifoReadPos));
                    fifoReadPos = 0;
                }

                if (FAILED(capture->GetNextPacketSize(&pktLen))) break;
            }
        }

        cleanup();
    }
}
