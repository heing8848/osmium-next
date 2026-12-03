#include "ClientMicCapture.h"

#include <functiondiscoverykeys_devpkey.h>
#include <objbase.h>
#include <algorithm>
#include <cstring>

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
            if (SUCCEEDED(CoCreateInstance(__uuidof(IMMDeviceEnumerator), nullptr, CLSCTX_ALL, IID_PPV_ARGS(&en))))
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

                        if (friendlyW.find(L"Osmium Virtual") != std::wstring::npos)
                        {
                            continue;
                        }

                        OsmiumAudioDeviceInfo info{};
                        info.index = static_cast<int32_t>(result.size());
                        info.isDefault = (!defaultId.empty() && idW == defaultId) ? 1 : 0;
                        CopyStringSafe(info.id, sizeof(info.id), WideToUtf8(idW.c_str()));
                        CopyStringSafe(info.name, sizeof(info.name), WideToUtf8(friendlyW.c_str()));
                        result.push_back(info);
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

        if (FAILED(CoCreateInstance(__uuidof(IMMDeviceEnumerator), nullptr, CLSCTX_ALL, IID_PPV_ARGS(&en))))
        {
            cleanup();
            return;
        }

        auto pickRealPhysicalMic = [&]() -> ComPtr<IMMDevice>
        {
            ComPtr<IMMDevice> chosen;
            if (!deviceIdUtf8.empty())
            {
                std::wstring wid = Utf8ToWideLocal(deviceIdUtf8);
                if (SUCCEEDED(en->GetDevice(wid.c_str(), &chosen)) && chosen)
                {
                    DWORD state = 0;
                    if (SUCCEEDED(chosen->GetState(&state)) && state == DEVICE_STATE_ACTIVE)
                    {
                        return chosen;
                    }
                }
                chosen.Reset();
            }
            auto isOsmiumVirtualMic = [](IMMDevice* dev) -> bool
            {
                if (!dev) return false;
                ComPtr<IPropertyStore> ps;
                if (FAILED(dev->OpenPropertyStore(STGM_READ, &ps)) || !ps) return false;
                PROPVARIANT pv{};
                PropVariantInit(&pv);
                bool virt = false;
                if (SUCCEEDED(ps->GetValue(PKEY_Device_FriendlyName, &pv)) && pv.vt == VT_LPWSTR && pv.pwszVal)
                {
                    virt = (wcsstr(pv.pwszVal, L"Osmium Virtual") != nullptr);
                }
                PropVariantClear(&pv);
                return virt;
            };
            if (SUCCEEDED(en->GetDefaultAudioEndpoint(eCapture, eConsole, &chosen)) && chosen)
            {
                if (!isOsmiumVirtualMic(chosen.Get())) return chosen;
                chosen.Reset();
            }
            // Fallback: pick first non-Osmium active capture endpoint (prevents bidirectional feedback loop)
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
                        return cand;
                    }
                }
            }
            return nullptr;
        };

        auto openMicPipeline = [&]() -> bool
        {
            if (client) client->Stop();
            capture.Reset();
            client.Reset();
            device.Reset();
            if (mixFmt) { CoTaskMemFree(mixFmt); mixFmt = nullptr; }
            if (swr) { swr_free(&swr); swr = nullptr; }
            useEventDriven = false;

            device = pickRealPhysicalMic();
            if (!device ||
                FAILED(device->Activate(__uuidof(IAudioClient), CLSCTX_ALL, nullptr,
                                        reinterpret_cast<void**>(client.GetAddressOf()))) ||
                FAILED(client->GetMixFormat(&mixFmt)) || !mixFmt)
            {
                return false;
            }

            if (audioEvent &&
                SUCCEEDED(client->Initialize(AUDCLNT_SHAREMODE_SHARED, AUDCLNT_STREAMFLAGS_EVENTCALLBACK, 0, 0, mixFmt, nullptr)) &&
                SUCCEEDED(client->SetEventHandle(audioEvent)))
            {
                useEventDriven = true;
            }
            else
            {
                // Re-activate fresh IAudioClient to avoid AUDCLNT_E_ALREADY_INITIALIZED if SetEventHandle failed
                client.Reset();
                if (FAILED(device->Activate(__uuidof(IAudioClient), CLSCTX_ALL, nullptr,
                                            reinterpret_cast<void**>(client.GetAddressOf()))) ||
                    FAILED(client->Initialize(AUDCLNT_SHAREMODE_SHARED, 0, 0, 0, mixFmt, nullptr)))
                {
                    return false;
                }
            }

            if (FAILED(client->GetService(IID_PPV_ARGS(&capture))))
            {
                return false;
            }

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

            AVSampleFormat inFmt = AV_SAMPLE_FMT_FLT;
            if (mixFmt->wFormatTag == WAVE_FORMAT_PCM ||
                (mixFmt->wFormatTag == WAVE_FORMAT_EXTENSIBLE &&
                    reinterpret_cast<WAVEFORMATEXTENSIBLE*>(mixFmt)->SubFormat == KSDATAFORMAT_SUBTYPE_PCM))
            {
                inFmt = (mixFmt->wBitsPerSample == 16) ? AV_SAMPLE_FMT_S16 : AV_SAMPLE_FMT_S32;
            }

            if (swr_alloc_set_opts2(&swr, &outLayout, AV_SAMPLE_FMT_FLT, 48000,
                                    &inLayout, inFmt, static_cast<int>(mixFmt->nSamplesPerSec), 0, nullptr) < 0 ||
                swr_init(swr) < 0)
            {
                return false;
            }

            if (FAILED(client->Start()))
            {
                return false;
            }
            OSM_LOG_INFO("Client WASAPI microphone capture started (%u Hz, %u ch -> 48kHz Opus)",
                         mixFmt->nSamplesPerSec, mixFmt->nChannels);
            return true;
        };

        int opusErr = OPUS_OK;
        opus = opus_encoder_create(48000, 2, OPUS_APPLICATION_VOIP, &opusErr);
        if (!opus || opusErr != OPUS_OK)
        {
            cleanup();
            return;
        }
        opus_encoder_ctl(opus, OPUS_SET_BITRATE(64000));
        opus_encoder_ctl(opus, OPUS_SET_COMPLEXITY(5));
        opus_encoder_ctl(opus, OPUS_SET_INBAND_FEC(1));
        opus_encoder_ctl(opus, OPUS_SET_PACKET_LOSS_PERC(5));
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
                        size_t outCount = static_cast<size_t>((uint64_t(numFrames) * 48000ULL) / mixFmt->
                            nSamplesPerSec);
                        fifo.insert(fifo.end(), outCount * 2, 0.0f);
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
                            fifo.insert(fifo.end(), resampled.data(),
                                        resampled.data() + static_cast<size_t>(converted) * 2);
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
