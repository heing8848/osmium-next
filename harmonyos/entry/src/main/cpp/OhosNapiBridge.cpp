#include "OhosVideoDecoder.h"
#include "OsmiumMobileApi.h"
#include "PlatformLog.h"

#include <napi/native_api.h>

#include <cstdint>
#include <cstdlib>
#include <cstring>
#include <string>
#include <vector>

namespace
{
    int64_t GetInt64Arg(napi_env env, napi_value val)
    {
        int64_t out = 0;
        napi_get_value_int64(env, val, &out);
        return out;
    }

    int32_t GetInt32Arg(napi_env env, napi_value val)
    {
        int32_t out = 0;
        napi_get_value_int32(env, val, &out);
        return out;
    }

    double GetDoubleArg(napi_env env, napi_value val)
    {
        double out = 0.0;
        napi_get_value_double(env, val, &out);
        return out;
    }

    std::string GetStringArg(napi_env env, napi_value val)
    {
        size_t len = 0;
        if (napi_get_value_string_utf8(env, val, nullptr, 0, &len) != napi_ok || len == 0)
        {
            return {};
        }
        std::string s(len, '\0');
        size_t copied = 0;
        napi_get_value_string_utf8(env, val, s.data(), len + 1, &copied);
        s.resize(copied);
        return s;
    }

    std::vector<uint8_t> GetBytesArg(napi_env env, napi_value val)
    {
        bool isTyped = false;
        napi_is_typedarray(env, val, &isTyped);
        if (isTyped)
        {
            napi_typedarray_type type;
            size_t len = 0;
            void* data = nullptr;
            napi_value ab = nullptr;
            size_t offset = 0;
            if (napi_get_typedarray_info(env, val, &type, &len, &data, &ab, &offset) == napi_ok && data && len > 0)
            {
                const auto* b = static_cast<const uint8_t*>(data);
                return std::vector<uint8_t>(b, b + len);
            }
        }
        bool isAb = false;
        napi_is_arraybuffer(env, val, &isAb);
        if (isAb)
        {
            void* data = nullptr;
            size_t len = 0;
            if (napi_get_arraybuffer_info(env, val, &data, &len) == napi_ok && data && len > 0)
            {
                const auto* b = static_cast<const uint8_t*>(data);
                return std::vector<uint8_t>(b, b + len);
            }
        }
        return {};
    }

    napi_value CreateUint8Array(napi_env env, const uint8_t* data, size_t len)
    {
        void* buf = nullptr;
        napi_value ab = nullptr;
        napi_create_arraybuffer(env, len, &buf, &ab);
        if (buf && data && len > 0)
        {
            std::memcpy(buf, data, len);
        }
        napi_value ta = nullptr;
        napi_create_typedarray(env, napi_uint8_array, len, ab, 0, &ta);
        return ta;
    }

    napi_value MakeInt64(napi_env env, int64_t v)
    {
        napi_value out = nullptr;
        napi_create_int64(env, v, &out);
        return out;
    }

    napi_value MakeInt32(napi_env env, int32_t v)
    {
        napi_value out = nullptr;
        napi_create_int32(env, v, &out);
        return out;
    }

    napi_value MakeBool(napi_env env, bool v)
    {
        napi_value out = nullptr;
        napi_get_boolean(env, v, &out);
        return out;
    }

    napi_value MakeString(napi_env env, const std::string& s)
    {
        napi_value out = nullptr;
        napi_create_string_utf8(env, s.c_str(), s.size(), &out);
        return out;
    }

    napi_value NapiGenerateKeyPair(napi_env env, napi_callback_info /*info*/)
    {
        uint8_t pub[256]{};
        int32_t pubLen = static_cast<int32_t>(sizeof(pub));
        void* handle = nullptr;
        if (!OsmiumMobile_GenerateKeyPair(pub, &pubLen, &handle) || !handle)
        {
            napi_value nul = nullptr;
            napi_get_null(env, &nul);
            return nul;
        }
        napi_value obj = nullptr;
        napi_create_object(env, &obj);
        napi_set_named_property(env, obj, "handle", MakeInt64(env, reinterpret_cast<intptr_t>(handle)));
        napi_set_named_property(env, obj, "publicKey", CreateUint8Array(env, pub, static_cast<size_t>(pubLen)));
        return obj;
    }

    napi_value NapiDeriveSessionMaterial(napi_env env, napi_callback_info info)
    {
        size_t argc = 5;
        napi_value argv[5]{};
        napi_get_cb_info(env, info, &argc, argv, nullptr, nullptr);
        if (argc < 5)
        {
            napi_value nul = nullptr;
            napi_get_null(env, &nul);
            return nul;
        }
        void* keyHandle = reinterpret_cast<void*>(static_cast<intptr_t>(GetInt64Arg(env, argv[0])));
        auto peerPub = GetBytesArg(env, argv[1]);
        auto token = GetBytesArg(env, argv[2]);
        auto nonce = GetBytesArg(env, argv[3]);
        auto code = GetStringArg(env, argv[4]);
        if (!keyHandle || peerPub.empty() || token.size() < 16)
        {
            napi_value nul = nullptr;
            napi_get_null(env, &nul);
            return nul;
        }
        uint8_t aesKey[32]{};
        uint8_t authTag[32]{};
        if (!OsmiumMobile_DeriveSessionMaterial(
                keyHandle,
                peerPub.data(),
                static_cast<int32_t>(peerPub.size()),
                token.data(),
                nonce.empty() ? nullptr : nonce.data(),
                static_cast<int32_t>(nonce.size()),
                code.c_str(),
                aesKey,
                authTag))
        {
            napi_value nul = nullptr;
            napi_get_null(env, &nul);
            return nul;
        }
        napi_value obj = nullptr;
        napi_create_object(env, &obj);
        napi_set_named_property(env, obj, "aesKey", CreateUint8Array(env, aesKey, 32));
        napi_set_named_property(env, obj, "authTag", CreateUint8Array(env, authTag, 32));
        return obj;
    }

    napi_value NapiDestroyKeyPair(napi_env env, napi_callback_info info)
    {
        size_t argc = 1;
        napi_value argv[1]{};
        napi_get_cb_info(env, info, &argc, argv, nullptr, nullptr);
        if (argc >= 1)
        {
            void* h = reinterpret_cast<void*>(static_cast<intptr_t>(GetInt64Arg(env, argv[0])));
            OsmiumMobile_DestroyKeyPair(h);
        }
        return MakeBool(env, true);
    }

    napi_value NapiCreateTransport(napi_env env, napi_callback_info info)
    {
        size_t argc = 3;
        napi_value argv[3]{};
        napi_get_cb_info(env, info, &argc, argv, nullptr, nullptr);
        const std::string stunHost = argc >= 1 ? GetStringArg(env, argv[0]) : "";
        const int32_t stunPort = argc >= 2 ? GetInt32Arg(env, argv[1]) : 0;
        const int32_t preferTs = argc >= 3 ? GetInt32Arg(env, argv[2]) : 1;
        void* tx = nullptr;
        std::vector<char> jsonBuf(16384, '\0');
        const char* hostPtr = stunHost.empty() ? nullptr : stunHost.c_str();
        if (!OsmiumMobile_CreateTransportEx(
                hostPtr,
                static_cast<uint16_t>(stunPort),
                preferTs,
                &tx,
                jsonBuf.data(),
                static_cast<int32_t>(jsonBuf.size())) || !tx)
        {
            napi_value nul = nullptr;
            napi_get_null(env, &nul);
            return nul;
        }
        napi_value obj = nullptr;
        napi_create_object(env, &obj);
        napi_set_named_property(env, obj, "handle", MakeInt64(env, reinterpret_cast<intptr_t>(tx)));
        napi_set_named_property(env, obj, "candidatesJson", MakeString(env, std::string(jsonBuf.data())));
        return obj;
    }

    napi_value NapiConnectPeerP2P(napi_env env, napi_callback_info info)
    {
        size_t argc = 4;
        napi_value argv[4]{};
        napi_get_cb_info(env, info, &argc, argv, nullptr, nullptr);
        if (argc < 4) return MakeBool(env, false);
        void* tx = reinterpret_cast<void*>(static_cast<intptr_t>(GetInt64Arg(env, argv[0])));
        auto token = GetBytesArg(env, argv[1]);
        auto peerJson = GetStringArg(env, argv[2]);
        const int32_t timeoutMs = GetInt32Arg(env, argv[3]);
        int32_t route = 0;
        char ep[256]{};
        const bool ok = (tx && token.size() >= 16) &&
            OsmiumMobile_ConnectPeerP2P(tx, token.data(), peerJson.c_str(), timeoutMs, &route, ep, sizeof(ep)) != 0;
        napi_value obj = nullptr;
        napi_create_object(env, &obj);
        napi_set_named_property(env, obj, "success", MakeBool(env, ok));
        napi_set_named_property(env, obj, "route", MakeInt32(env, route));
        napi_set_named_property(env, obj, "endpoint", MakeString(env, std::string(ep)));
        return obj;
    }

    napi_value NapiEnableRelay(napi_env env, napi_callback_info info)
    {
        size_t argc = 3;
        napi_value argv[3]{};
        napi_get_cb_info(env, info, &argc, argv, nullptr, nullptr);
        if (argc < 2) return MakeBool(env, false);
        void* tx = reinterpret_cast<void*>(static_cast<intptr_t>(GetInt64Arg(env, argv[0])));
        auto token = GetBytesArg(env, argv[1]);
        auto label = argc >= 3 ? GetStringArg(env, argv[2]) : "wss-relay";
        if (!tx || token.size() < 16) return MakeBool(env, false);
        return MakeBool(env, OsmiumMobile_EnableRelay(tx, token.data(), label.c_str()) != 0);
    }

    napi_value NapiPushRelayBatch(napi_env env, napi_callback_info info)
    {
        size_t argc = 2;
        napi_value argv[2]{};
        napi_get_cb_info(env, info, &argc, argv, nullptr, nullptr);
        if (argc < 2) return MakeBool(env, false);
        void* tx = reinterpret_cast<void*>(static_cast<intptr_t>(GetInt64Arg(env, argv[0])));
        auto bytes = GetBytesArg(env, argv[1]);
        if (!tx || bytes.empty()) return MakeBool(env, false);
        return MakeBool(env, OsmiumMobile_PushRelayBatch(tx, bytes.data(), static_cast<int32_t>(bytes.size())) != 0);
    }

    napi_value NapiPollRelayOutgoing(napi_env env, napi_callback_info info)
    {
        size_t argc = 1;
        napi_value argv[1]{};
        napi_get_cb_info(env, info, &argc, argv, nullptr, nullptr);
        if (argc < 1)
        {
            napi_value nul = nullptr;
            napi_get_null(env, &nul);
            return nul;
        }
        void* tx = reinterpret_cast<void*>(static_cast<intptr_t>(GetInt64Arg(env, argv[0])));
        if (!tx)
        {
            napi_value nul = nullptr;
            napi_get_null(env, &nul);
            return nul;
        }
        std::vector<uint8_t> buf(65536);
        int32_t drop = 0;
        int32_t n = OsmiumMobile_PollRelayOutgoing(tx, buf.data(), static_cast<int32_t>(buf.size()), &drop);
        if (n <= 0)
        {
            napi_value nul = nullptr;
            napi_get_null(env, &nul);
            return nul;
        }
        return CreateUint8Array(env, buf.data(), static_cast<size_t>(n));
    }

    napi_value NapiConfigureTransport(napi_env env, napi_callback_info info)
    {
        size_t argc = 4;
        napi_value argv[4]{};
        napi_get_cb_info(env, info, &argc, argv, nullptr, nullptr);
        if (argc < 4) return MakeBool(env, false);
        void* tx = reinterpret_cast<void*>(static_cast<intptr_t>(GetInt64Arg(env, argv[0])));
        auto aes = GetBytesArg(env, argv[1]);
        const int32_t enc = GetInt32Arg(env, argv[2]);
        const int32_t kcp = GetInt32Arg(env, argv[3]);
        if (!tx || aes.size() < 32) return MakeBool(env, false);
        OsmiumMobile_SetTransportKey(tx, aes.data());
        OsmiumMobile_SetTransportEncryption(tx, enc);
        OsmiumMobile_SetTransportKcpEnabled(tx, kcp);
        return MakeBool(env, true);
    }

    napi_value NapiAuthenticateClient(napi_env env, napi_callback_info info)
    {
        size_t argc = 7;
        napi_value argv[7]{};
        napi_get_cb_info(env, info, &argc, argv, nullptr, nullptr);
        if (argc < 7) return MakeInt32(env, 0);
        void* tx = reinterpret_cast<void*>(static_cast<intptr_t>(GetInt64Arg(env, argv[0])));
        auto tag = GetBytesArg(env, argv[1]);
        OsmiumMobileClientConfig cfg{};
        cfg.desiredWidth = GetInt32Arg(env, argv[2]);
        cfg.desiredHeight = GetInt32Arg(env, argv[3]);
        cfg.desiredFps = GetInt32Arg(env, argv[4]);
        cfg.desiredBitrateKbps = GetInt32Arg(env, argv[5]);
        cfg.codecPreference = 0;
        cfg.enableAudio = 1;
        const int32_t timeoutMs = GetInt32Arg(env, argv[6]);
        char err[512]{};
        int32_t st = (tx && tag.size() >= 32)
            ? OsmiumMobile_AuthenticateClient(tx, tag.data(), &cfg, timeoutMs, err, sizeof(err))
            : 0;
        napi_value obj = nullptr;
        napi_create_object(env, &obj);
        napi_set_named_property(env, obj, "status", MakeInt32(env, st));
        napi_set_named_property(env, obj, "error", MakeString(env, std::string(err)));
        return obj;
    }

    napi_value NapiDestroyTransport(napi_env env, napi_callback_info info)
    {
        size_t argc = 1;
        napi_value argv[1]{};
        napi_get_cb_info(env, info, &argc, argv, nullptr, nullptr);
        if (argc >= 1)
        {
            void* tx = reinterpret_cast<void*>(static_cast<intptr_t>(GetInt64Arg(env, argv[0])));
            OsmiumMobile_DestroyTransport(tx);
        }
        return MakeBool(env, true);
    }

    napi_value NapiRegisterSurfaceId(napi_env env, napi_callback_info info)
    {
        size_t argc = 1;
        napi_value argv[1]{};
        napi_get_cb_info(env, info, &argc, argv, nullptr, nullptr);
        if (argc < 1) return MakeInt64(env, 0);
        const std::string sidStr = GetStringArg(env, argv[0]);
        if (sidStr.empty()) return MakeInt64(env, 0);
        const uint64_t sid = std::strtoull(sidStr.c_str(), nullptr, 10);
        return MakeInt64(env, osmium::mobile::RegisterOhosSurfaceFromId(sid));
    }

    napi_value NapiUnregisterSurface(napi_env env, napi_callback_info info)
    {
        size_t argc = 1;
        napi_value argv[1]{};
        napi_get_cb_info(env, info, &argc, argv, nullptr, nullptr);
        if (argc >= 1)
        {
            osmium::mobile::UnregisterOhosSurface(GetInt64Arg(env, argv[0]));
        }
        return MakeBool(env, true);
    }

    napi_value NapiStartSession(napi_env env, napi_callback_info info)
    {
        size_t argc = 6;
        napi_value argv[6]{};
        napi_get_cb_info(env, info, &argc, argv, nullptr, nullptr);
        if (argc < 6) return MakeInt64(env, 0);
        void* tx = reinterpret_cast<void*>(static_cast<intptr_t>(GetInt64Arg(env, argv[0])));
        const int64_t surfId = GetInt64Arg(env, argv[1]);
        OsmiumMobileClientConfig cfg{};
        cfg.desiredWidth = GetInt32Arg(env, argv[2]);
        cfg.desiredHeight = GetInt32Arg(env, argv[3]);
        cfg.desiredFps = GetInt32Arg(env, argv[4]);
        cfg.desiredBitrateKbps = GetInt32Arg(env, argv[5]);
        cfg.enableAudio = 1;
        void* sess = nullptr;
        if (!OsmiumMobile_StartSession(tx, surfId, &cfg, &sess) || !sess)
        {
            return MakeInt64(env, 0);
        }
        return MakeInt64(env, reinterpret_cast<intptr_t>(sess));
    }

    napi_value NapiStopSession(napi_env env, napi_callback_info info)
    {
        size_t argc = 1;
        napi_value argv[1]{};
        napi_get_cb_info(env, info, &argc, argv, nullptr, nullptr);
        if (argc >= 1)
        {
            OsmiumMobile_StopSession(reinterpret_cast<void*>(static_cast<intptr_t>(GetInt64Arg(env, argv[0]))));
        }
        return MakeBool(env, true);
    }

    napi_value NapiGetStats(napi_env env, napi_callback_info info)
    {
        size_t argc = 1;
        napi_value argv[1]{};
        napi_get_cb_info(env, info, &argc, argv, nullptr, nullptr);
        OsmiumMobileStats st{};
        if (argc >= 1)
        {
            OsmiumMobile_GetStats(reinterpret_cast<void*>(static_cast<intptr_t>(GetInt64Arg(env, argv[0]))), &st);
        }
        napi_value obj = nullptr;
        napi_create_object(env, &obj);
        napi_set_named_property(env, obj, "fps", MakeInt32(env, static_cast<int32_t>(st.fps)));
        napi_set_named_property(env, obj, "rttMs", MakeInt32(env, static_cast<int32_t>(st.rttMs)));
        napi_set_named_property(env, obj, "bitrateKbps", MakeInt32(env, static_cast<int32_t>(st.bitrateKbps)));
        napi_set_named_property(env, obj, "videoWidth", MakeInt32(env, static_cast<int32_t>(st.videoWidth)));
        napi_set_named_property(env, obj, "videoHeight", MakeInt32(env, static_cast<int32_t>(st.videoHeight)));
        napi_set_named_property(env, obj, "transportRoute", MakeInt32(env, st.transportRoute));
        napi_set_named_property(env, obj, "firstFrameRendered", MakeBool(env, st.firstFrameRendered != 0));
        napi_set_named_property(env, obj, "sessionActive", MakeBool(env, st.sessionActive != 0));
        return obj;
    }

    napi_value NapiPollEvent(napi_env env, napi_callback_info info)
    {
        size_t argc = 1;
        napi_value argv[1]{};
        napi_get_cb_info(env, info, &argc, argv, nullptr, nullptr);
        if (argc < 1)
        {
            napi_value nul = nullptr;
            napi_get_null(env, &nul);
            return nul;
        }
        void* sess = reinterpret_cast<void*>(static_cast<intptr_t>(GetInt64Arg(env, argv[0])));
        OsmiumMobileEvent ev{};
        std::vector<uint8_t> buf(65536);
        int32_t rc = OsmiumMobile_PollEvent(sess, &ev, buf.data(), static_cast<int32_t>(buf.size()));
        if (rc <= 0)
        {
            napi_value nul = nullptr;
            napi_get_null(env, &nul);
            return nul;
        }
        napi_value obj = nullptr;
        napi_create_object(env, &obj);
        napi_set_named_property(env, obj, "type", MakeInt32(env, ev.type));
        napi_set_named_property(env, obj, "flags", MakeInt32(env, ev.flags));
        napi_set_named_property(
            env,
            obj,
            "text",
            MakeString(env, ev.payloadLen > 0 ? std::string(reinterpret_cast<const char*>(buf.data()), static_cast<size_t>(ev.payloadLen)) : ""));
        return obj;
    }

    napi_value NapiSendMouseMove(napi_env env, napi_callback_info info)
    {
        size_t argc = 4;
        napi_value argv[4]{};
        napi_get_cb_info(env, info, &argc, argv, nullptr, nullptr);
        if (argc >= 4)
        {
            void* sess = reinterpret_cast<void*>(static_cast<intptr_t>(GetInt64Arg(env, argv[0])));
            OsmiumMobile_SendMouseMove(
                sess,
                GetInt32Arg(env, argv[1]),
                static_cast<float>(GetDoubleArg(env, argv[2])),
                static_cast<float>(GetDoubleArg(env, argv[3])));
        }
        return MakeBool(env, true);
    }

    napi_value NapiSendMouseButton(napi_env env, napi_callback_info info)
    {
        size_t argc = 3;
        napi_value argv[3]{};
        napi_get_cb_info(env, info, &argc, argv, nullptr, nullptr);
        if (argc >= 3)
        {
            void* sess = reinterpret_cast<void*>(static_cast<intptr_t>(GetInt64Arg(env, argv[0])));
            OsmiumMobile_SendMouseButton(
                sess,
                static_cast<uint8_t>(GetInt32Arg(env, argv[1])),
                GetInt32Arg(env, argv[2]));
        }
        return MakeBool(env, true);
    }

    napi_value NapiSendMouseWheel(napi_env env, napi_callback_info info)
    {
        size_t argc = 3;
        napi_value argv[3]{};
        napi_get_cb_info(env, info, &argc, argv, nullptr, nullptr);
        if (argc >= 3)
        {
            void* sess = reinterpret_cast<void*>(static_cast<intptr_t>(GetInt64Arg(env, argv[0])));
            OsmiumMobile_SendMouseWheel(
                sess,
                static_cast<int16_t>(GetInt32Arg(env, argv[1])),
                static_cast<int16_t>(GetInt32Arg(env, argv[2])));
        }
        return MakeBool(env, true);
    }

    napi_value NapiSendKey(napi_env env, napi_callback_info info)
    {
        size_t argc = 5;
        napi_value argv[5]{};
        napi_get_cb_info(env, info, &argc, argv, nullptr, nullptr);
        if (argc >= 5)
        {
            void* sess = reinterpret_cast<void*>(static_cast<intptr_t>(GetInt64Arg(env, argv[0])));
            OsmiumMobile_SendKey(
                sess,
                static_cast<uint16_t>(GetInt32Arg(env, argv[1])),
                static_cast<uint16_t>(GetInt32Arg(env, argv[2])),
                GetInt32Arg(env, argv[3]),
                GetInt32Arg(env, argv[4]));
        }
        return MakeBool(env, true);
    }

    napi_value NapiSendUnicodeText(napi_env env, napi_callback_info info)
    {
        size_t argc = 2;
        napi_value argv[2]{};
        napi_get_cb_info(env, info, &argc, argv, nullptr, nullptr);
        if (argc >= 2)
        {
            void* sess = reinterpret_cast<void*>(static_cast<intptr_t>(GetInt64Arg(env, argv[0])));
            auto text = GetStringArg(env, argv[1]);
            OsmiumMobile_SendUnicodeText(sess, text.c_str(), static_cast<int32_t>(text.size()));
        }
        return MakeBool(env, true);
    }

    napi_value NapiConfigureVirtualDisplay(napi_env env, napi_callback_info info)
    {
        size_t argc = 7;
        napi_value argv[7]{};
        napi_get_cb_info(env, info, &argc, argv, nullptr, nullptr);
        if (argc >= 7)
        {
            void* sess = reinterpret_cast<void*>(static_cast<intptr_t>(GetInt64Arg(env, argv[0])));
            OsmiumMobile_ConfigureVirtualDisplay(
                sess,
                GetInt32Arg(env, argv[1]),
                GetInt32Arg(env, argv[2]),
                GetInt32Arg(env, argv[3]),
                GetInt32Arg(env, argv[4]),
                GetInt32Arg(env, argv[5]),
                GetInt32Arg(env, argv[6]),
                0);
        }
        return MakeBool(env, true);
    }

    napi_value NapiSetAudioMute(napi_env env, napi_callback_info info)
    {
        size_t argc = 2;
        napi_value argv[2]{};
        napi_get_cb_info(env, info, &argc, argv, nullptr, nullptr);
        if (argc >= 2)
        {
            void* sess = reinterpret_cast<void*>(static_cast<intptr_t>(GetInt64Arg(env, argv[0])));
            OsmiumMobile_SetAudioMute(sess, GetInt32Arg(env, argv[1]));
        }
        return MakeBool(env, true);
    }

    napi_value NapiRequestIdr(napi_env env, napi_callback_info info)
    {
        size_t argc = 1;
        napi_value argv[1]{};
        napi_get_cb_info(env, info, &argc, argv, nullptr, nullptr);
        if (argc >= 1)
        {
            OsmiumMobile_RequestIdr(reinterpret_cast<void*>(static_cast<intptr_t>(GetInt64Arg(env, argv[0]))));
        }
        return MakeBool(env, true);
    }

    napi_value InitOsmiumOhosModule(napi_env env, napi_value exports)
    {
        napi_property_descriptor desc[] = {
            {"generateKeyPair", nullptr, NapiGenerateKeyPair, nullptr, nullptr, nullptr, napi_default, nullptr},
            {"deriveSessionMaterial", nullptr, NapiDeriveSessionMaterial, nullptr, nullptr, nullptr, napi_default, nullptr},
            {"destroyKeyPair", nullptr, NapiDestroyKeyPair, nullptr, nullptr, nullptr, napi_default, nullptr},
            {"createTransport", nullptr, NapiCreateTransport, nullptr, nullptr, nullptr, napi_default, nullptr},
            {"connectPeerP2P", nullptr, NapiConnectPeerP2P, nullptr, nullptr, nullptr, napi_default, nullptr},
            {"enableRelay", nullptr, NapiEnableRelay, nullptr, nullptr, nullptr, napi_default, nullptr},
            {"pushRelayBatch", nullptr, NapiPushRelayBatch, nullptr, nullptr, nullptr, napi_default, nullptr},
            {"pollRelayOutgoing", nullptr, NapiPollRelayOutgoing, nullptr, nullptr, nullptr, napi_default, nullptr},
            {"configureTransport", nullptr, NapiConfigureTransport, nullptr, nullptr, nullptr, napi_default, nullptr},
            {"authenticateClient", nullptr, NapiAuthenticateClient, nullptr, nullptr, nullptr, napi_default, nullptr},
            {"destroyTransport", nullptr, NapiDestroyTransport, nullptr, nullptr, nullptr, napi_default, nullptr},
            {"registerSurfaceId", nullptr, NapiRegisterSurfaceId, nullptr, nullptr, nullptr, napi_default, nullptr},
            {"unregisterSurface", nullptr, NapiUnregisterSurface, nullptr, nullptr, nullptr, napi_default, nullptr},
            {"startSession", nullptr, NapiStartSession, nullptr, nullptr, nullptr, napi_default, nullptr},
            {"stopSession", nullptr, NapiStopSession, nullptr, nullptr, nullptr, napi_default, nullptr},
            {"getStats", nullptr, NapiGetStats, nullptr, nullptr, nullptr, napi_default, nullptr},
            {"pollEvent", nullptr, NapiPollEvent, nullptr, nullptr, nullptr, napi_default, nullptr},
            {"sendMouseMove", nullptr, NapiSendMouseMove, nullptr, nullptr, nullptr, napi_default, nullptr},
            {"sendMouseButton", nullptr, NapiSendMouseButton, nullptr, nullptr, nullptr, napi_default, nullptr},
            {"sendMouseWheel", nullptr, NapiSendMouseWheel, nullptr, nullptr, nullptr, napi_default, nullptr},
            {"sendKey", nullptr, NapiSendKey, nullptr, nullptr, nullptr, napi_default, nullptr},
            {"sendUnicodeText", nullptr, NapiSendUnicodeText, nullptr, nullptr, nullptr, napi_default, nullptr},
            {"configureVirtualDisplay", nullptr, NapiConfigureVirtualDisplay, nullptr, nullptr, nullptr, napi_default, nullptr},
            {"setAudioMute", nullptr, NapiSetAudioMute, nullptr, nullptr, nullptr, napi_default, nullptr},
            {"requestIdr", nullptr, NapiRequestIdr, nullptr, nullptr, nullptr, napi_default, nullptr},
        };
        napi_define_properties(env, exports, sizeof(desc) / sizeof(desc[0]), desc);
        return exports;
    }

    napi_module g_OsmiumOhosModule = {
        1,
        0,
        nullptr,
        InitOsmiumOhosModule,
        "osmium_mobile_engine",
        nullptr,
        {0},
    };
}

extern "C" __attribute__((constructor)) void RegisterOsmiumOhosEngineModule(void)
{
    napi_module_register(&g_OsmiumOhosModule);
}
