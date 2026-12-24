#include "OsmiumMobileApi.h"
#include "MobileCrypto.h"
#include "MobileTransport.h"
#include "OsmiumProtocol.h"
#include "PlatformLog.h"
#include "VideoDecodeGate.h"
#include "VideoReassembler.h"

#if defined(OSMIUM_MOBILE_ANDROID)
#include "AndroidAudioEngine.h"
#include "AndroidVideoDecoder.h"
#include <android/native_window.h>
#include <android/native_window_jni.h>
#include <jni.h>
#elif defined(OSMIUM_MOBILE_APPLE)
#include "AppleAudioEngine.h"
#include "AppleVideoDecoder.h"
#elif defined(OSMIUM_MOBILE_OHOS)
#include "OhosAudioEngine.h"
#include "OhosVideoDecoder.h"
#else
#error "Define one of OSMIUM_MOBILE_ANDROID, OSMIUM_MOBILE_APPLE, or OSMIUM_MOBILE_OHOS"
#endif

#include <algorithm>
#include <atomic>
#include <chrono>
#include <condition_variable>
#include <cstring>
#include <deque>
#include <functional>
#include <map>
#include <memory>
#include <mutex>
#include <set>
#include <string>
#include <string_view>
#include <thread>
#include <unordered_map>
#include <vector>

#define LOGI(...) OSMIUM_LOGI("OsmiumMobileApi", __VA_ARGS__)
#define LOGW(...) OSMIUM_LOGW("OsmiumMobileApi", __VA_ARGS__)
#define LOGE(...) OSMIUM_LOGE("OsmiumMobileApi", __VA_ARGS__)

namespace
{
    using namespace osmium::mobile;

#if defined(OSMIUM_MOBILE_ANDROID)
    using PlatformVideoDecoder = AndroidVideoDecoder;
    using PlatformAudioEngine = AndroidAudioEngine;

    // Surface handle registry managed via JNI from Kotlin VideoSurfaceBridge
    std::mutex g_SurfaceMutex;
    int64_t g_NextSurfaceId = 1;
    std::map<int64_t, ANativeWindow*> g_Surfaces;

    ANativeWindow* AcquireSurfaceById(int64_t id)
    {
        if (id <= 0) return nullptr;
        std::lock_guard<std::mutex> lock(g_SurfaceMutex);
        auto it = g_Surfaces.find(id);
        if (it == g_Surfaces.end() || !it->second) return nullptr;
        ANativeWindow_acquire(it->second);
        return it->second;
    }
#elif defined(OSMIUM_MOBILE_APPLE)
    using PlatformVideoDecoder = AppleVideoDecoder;
    using PlatformAudioEngine = AppleAudioEngine;
#elif defined(OSMIUM_MOBILE_OHOS)
    using PlatformVideoDecoder = OhosVideoDecoder;
    using PlatformAudioEngine = OhosAudioEngine;
#endif

    struct QueuedEvent
    {
        int32_t type = 0;
        int32_t flags = 0;
        std::vector<uint8_t> payload;
    };

    struct PendingInputAction
    {
        osmium::proto::AppPacketType type;
        std::vector<uint8_t> payload;
        uint64_t firstSendMs;
        uint64_t nextSendMs;
        uint8_t copiesSent = 1;
        bool reliable = false;
    };

    struct OutboundPacket
    {
        osmium::proto::AppPacketType type = osmium::proto::AppPacketType::Ping;
        std::vector<uint8_t> payload;
        bool mustExecute = false;
        bool droppableMove = false;
        bool duplicateIfUnreliable = false;
    };

    // Persistent background teardown queue so OsmiumMobile_StopSession / DestroyTransport
    // NEVER block the Flutter UI thread on thread joins, AMediaCodec_delete, VideoToolbox
    // flush, or AAudioStream_close Binder IPC (eliminating ANR & iOS 0x8badf00d kills).
    struct AsyncCleanupWorker
    {
        std::mutex mu;
        std::condition_variable cv;
        std::deque<std::function<void()>> tasks;

        AsyncCleanupWorker()
        {
            std::thread([this]()
            {
                for (;;)
                {
                    std::function<void()> fn;
                    {
                        std::unique_lock<std::mutex> lock(mu);
                        cv.wait(lock, [this]() { return !tasks.empty(); });
                        fn = std::move(tasks.front());
                        tasks.pop_front();
                    }
                    if (fn)
                    {
                        fn();
                    }
                }
            }).detach();
        }

        void Post(std::function<void()> fn)
        {
            {
                std::lock_guard<std::mutex> lock(mu);
                tasks.push_back(std::move(fn));
            }
            cv.notify_one();
        }
    };

    AsyncCleanupWorker& GetCleanupWorker()
    {
        // Intentionally leaked heap singleton so process exit never races with thread teardown.
        static auto* worker = new AsyncCleanupWorker();
        return *worker;
    }

    // Opaque thread-safe handle registries: prevent ALL use-after-free SIGSEGV crashes
    // when late UI taps, timers, or worker isolates call into FFI concurrently with teardown.
    std::mutex g_TransportRegistryMutex;
    std::unordered_map<void*, std::shared_ptr<MobileTransport>> g_TransportRegistry;

    void* RegisterTransportHandle(const std::shared_ptr<MobileTransport>& t)
    {
        if (!t) return nullptr;
        void* key = t.get();
        std::lock_guard<std::mutex> lock(g_TransportRegistryMutex);
        g_TransportRegistry[key] = t;
        return key;
    }

    std::shared_ptr<MobileTransport> LookupTransportHandle(void* handle)
    {
        if (!handle) return nullptr;
        std::lock_guard<std::mutex> lock(g_TransportRegistryMutex);
        auto it = g_TransportRegistry.find(handle);
        return (it != g_TransportRegistry.end()) ? it->second : nullptr;
    }

    std::shared_ptr<MobileTransport> TakeTransportHandle(void* handle)
    {
        if (!handle) return nullptr;
        std::lock_guard<std::mutex> lock(g_TransportRegistryMutex);
        auto it = g_TransportRegistry.find(handle);
        if (it == g_TransportRegistry.end()) return nullptr;
        auto ptr = std::move(it->second);
        g_TransportRegistry.erase(it);
        return ptr;
    }

    struct MobileSessionContext
    {
        std::shared_ptr<MobileTransport> transport;
        std::mutex audioTransportMutex;
        std::shared_ptr<MobileTransport> audioTransport;
        std::mutex audioAttachMutex;
        std::atomic<bool> audioMuted{false};
        OsmiumMobileClientConfig config{};
        PlatformVideoDecoder decoder;
        PlatformAudioEngine audio;
        VideoReassembler reassembler;

        std::atomic<bool> stopFlag{false};
        std::atomic<bool> firstFrameRendered{false};
        std::atomic<bool> sessionActive{true};

        std::mutex frameQueueMutex;
        std::condition_variable frameQueueCv;
        std::deque<AssembledVideoFrame> frameQueue;
        osmium::VideoDecodeGate<AssembledVideoFrame> decodeGate;

        // Deferred surface & decoder recovery requests applied exclusively on DecodeLoop
        // so OsmiumMobile_UpdateSurface / RequestIdr NEVER block the UI thread on codec IPC.
        std::mutex pendingSurfaceMutex;
        bool hasPendingSurface = false;
#if defined(OSMIUM_MOBILE_ANDROID)
        ANativeWindow* pendingWindow = nullptr;
#else
        int64_t pendingSurfaceHandleId = 0;
#endif
        std::atomic<int32_t> pendingRecoverMode{0}; // 0=none, 1=flush, 2=hard rebuild

        // Non-blocking outbound control/input queue drained by dedicated sendThread so UI
        // taps/drags/keys NEVER contend on KCP, crypto, or UDP sendto locks.
        std::mutex sendQueueMutex;
        std::condition_variable sendQueueCv;
        std::deque<OutboundPacket> sendQueue;

        std::mutex eventMutex;
        std::deque<QueuedEvent> eventQueue;

        std::atomic<uint32_t> receivedFrames{0};
        std::atomic<uint32_t> droppedFrames{0};
        std::atomic<uint32_t> fps{0};
        std::atomic<uint32_t> bitrateKbps{0};
        std::atomic<uint32_t> decodeTimeUs{0};
        std::atomic<uint32_t> colorFlags{0};
        std::atomic<uint64_t> bytesRecvWindow{0};
        std::atomic<uint32_t> renderedFramesWindow{0};
        std::atomic<uint32_t> micSeqCounter{1};
        std::atomic<uint32_t> actionSeqCounter{1};
        std::atomic<uint16_t> lastAllocatedActionSeq{0};
        std::atomic<uint32_t> inputActionsSubmitted{0};
        std::atomic<uint32_t> inputActionsAcked{0};

        // Pure leaf lock guarding held mouse/key bitmaps and sync schedule.
        // NEVER call transport I/O while holding inputStateMutex.
        std::mutex inputStateMutex;
        uint8_t heldMouseButtons = 0;
        uint8_t heldKeys[32] = {};
        uint16_t heldKeyScan[256] = {};
        uint8_t heldKeyExt[256] = {};
        uint64_t nextInputSyncMs = 0;
        uint8_t inputSyncBurst = 0;
        std::atomic<uint64_t> lastIdrRequestMs{0};
        // While the first keyframe NACK round trip is in flight, hold off competing IDR requests;
        // the host repairs the missing chunks without encoding a new keyframe.
        std::atomic<uint64_t> activeKeyNackUntilMs{0};
        std::atomic<uint32_t> idrRetryCount{0};
        std::atomic<uint64_t> lastVideoChunkMs{0};
        std::atomic<uint64_t> lastRenderedMs{0};
        std::mutex pendingInputMutex;
        std::deque<PendingInputAction> pendingInputs;
        std::atomic<bool> resetReassembler{false};
        std::atomic<bool> auxOnlyMode{false};
        std::atomic<bool> backgroundPaused{false};
        std::atomic<bool> hasLastAbsMouse{false};
        std::atomic<bool> lastAbsMouseReliableSent{false};
        std::atomic<float> lastAbsMouseX{0.5f};
        std::atomic<float> lastAbsMouseY{0.5f};

        std::thread sendThread;
        std::thread recvThread;
        std::thread audioRecvThread;
        std::thread decodeThread;

        ~MobileSessionContext()
        {
#if defined(OSMIUM_MOBILE_ANDROID)
            std::lock_guard<std::mutex> sl(pendingSurfaceMutex);
            if (pendingWindow)
            {
                ANativeWindow_release(pendingWindow);
                pendingWindow = nullptr;
            }
#endif
        }

        std::shared_ptr<MobileTransport> GetAudioTransport()
        {
            std::lock_guard<std::mutex> lock(audioTransportMutex);
            return audioTransport;
        }

        std::shared_ptr<MobileTransport> ExchangeAudioTransport(std::shared_ptr<MobileTransport> next)
        {
            std::lock_guard<std::mutex> lock(audioTransportMutex);
            auto prev = std::move(audioTransport);
            audioTransport = std::move(next);
            return prev;
        }

        void EnqueueOutbound(
            osmium::proto::AppPacketType type,
            const void* payload,
            size_t payloadLen,
            bool mustExecute,
            bool droppableMove = false,
            bool duplicateIfUnreliable = false)
        {
            if (stopFlag.load(std::memory_order_acquire) ||
                !payload ||
                payloadLen < sizeof(osmium::proto::AppPacketHeader))
            {
                return;
            }
            OutboundPacket pkt;
            pkt.type = type;
            pkt.payload.assign(
                reinterpret_cast<const uint8_t*>(payload),
                reinterpret_cast<const uint8_t*>(payload) + payloadLen);
            pkt.mustExecute = mustExecute;
            pkt.droppableMove = droppableMove;
            pkt.duplicateIfUnreliable = duplicateIfUnreliable;

            {
                std::lock_guard<std::mutex> ql(sendQueueMutex);
                if (droppableMove && !sendQueue.empty() && sendQueue.back().droppableMove &&
                    sendQueue.back().type == type && sendQueue.size() >= 2)
                {
                    // Coalesce consecutive raw absolute moves so congested links never queue lag.
                    const bool curAbs = (type == osmium::proto::AppPacketType::InputMouseMove &&
                                         pkt.payload.size() >= sizeof(osmium::proto::InputMouseMovePayload) &&
                                         reinterpret_cast<const osmium::proto::InputMouseMovePayload*>(pkt.payload.data())->isAbsolute != 0);
                    const bool backAbs = (sendQueue.back().type == osmium::proto::AppPacketType::InputMouseMove &&
                                          sendQueue.back().payload.size() >= sizeof(osmium::proto::InputMouseMovePayload) &&
                                          reinterpret_cast<const osmium::proto::InputMouseMovePayload*>(sendQueue.back().payload.data())->isAbsolute != 0);
                    if (curAbs && backAbs)
                    {
                        sendQueue.back() = std::move(pkt);
                        sendQueueCv.notify_one();
                        return;
                    }
                }
                if (sendQueue.size() >= 256)
                {
                    auto dropIt = std::find_if(sendQueue.begin(), sendQueue.end(),
                        [](const OutboundPacket& p) { return p.droppableMove; });
                    if (dropIt != sendQueue.end())
                    {
                        sendQueue.erase(dropIt);
                    }
                    else if (droppableMove)
                    {
                        return;
                    }
                    else
                    {
                        sendQueue.pop_front();
                    }
                }
                sendQueue.push_back(std::move(pkt));
            }
            sendQueueCv.notify_one();
        }

        void EnqueueOutboundBatch(std::vector<OutboundPacket>&& batch)
        {
            if (batch.empty() || stopFlag.load(std::memory_order_acquire)) return;
            {
                std::lock_guard<std::mutex> ql(sendQueueMutex);
                for (auto& pkt : batch)
                {
                    if (sendQueue.size() >= 256)
                    {
                        auto dropIt = std::find_if(sendQueue.begin(), sendQueue.end(),
                            [](const OutboundPacket& p) { return p.droppableMove; });
                        if (dropIt != sendQueue.end())
                        {
                            sendQueue.erase(dropIt);
                        }
                        else
                        {
                            sendQueue.pop_front();
                        }
                    }
                    sendQueue.push_back(std::move(pkt));
                }
            }
            sendQueueCv.notify_one();
        }

        uint16_t AllocateActionSeq()
        {
            uint32_t v = actionSeqCounter.fetch_add(1, std::memory_order_relaxed);
            uint16_t s = static_cast<uint16_t>(v & 0xFFFFU);
            if (s == 0)
            {
                v = actionSeqCounter.fetch_add(1, std::memory_order_relaxed);
                s = static_cast<uint16_t>(v & 0xFFFFU);
                if (s == 0) s = 1;
            }
            lastAllocatedActionSeq.store(s, std::memory_order_release);
            return s;
        }

        // Runs on sendThread (or synchronously during StopSession/EmergencyDisconnect) so
        // UI callers never wait on KCP/crypto/socket mutexes.
        void SendMustExecuteActionDirect(osmium::proto::AppPacketType type, void* payload, size_t payloadLen)
        {
            if (!transport || !payload || payloadLen < sizeof(osmium::proto::AppPacketHeader)) return;
            auto* hdr = reinterpret_cast<osmium::proto::AppPacketHeader*>(payload);
            hdr->flags |= osmium::proto::kAppFlagHasActionSeq;
            hdr->reserved = AllocateActionSeq();
            const bool reliable = transport->IsKcpActive() ||
                transport->GetRoute() == static_cast<int32_t>(TransportRoute::CloudRelay);
            const uint64_t nowMs = MobileTransport::NowMillis();
            PendingInputAction item{};
            item.type = type;
            item.payload.assign(reinterpret_cast<const uint8_t*>(payload),
                                reinterpret_cast<const uint8_t*>(payload) + payloadLen);
            item.firstSendMs = nowMs;
            item.nextSendMs = nowMs + 4;
            item.reliable = reliable;
            {
                std::lock_guard<std::mutex> pl(pendingInputMutex);
                if (pendingInputs.size() >= 64)
                {
                    // Prefer discarding a press/control over a release that repairs held input.
                    auto pressIt = std::find_if(pendingInputs.begin(), pendingInputs.end(),
                        [](const PendingInputAction& p) {
                            if (p.payload.size() < sizeof(osmium::proto::AppPacketHeader)) return true;
                            if (p.type == osmium::proto::AppPacketType::InputMouseButton)
                                return reinterpret_cast<const osmium::proto::InputMouseButtonPayload*>(p.payload.data())->isDown != 0;
                            if (p.type == osmium::proto::AppPacketType::InputKey)
                                return reinterpret_cast<const osmium::proto::InputKeyPayload*>(p.payload.data())->isDown != 0;
                            return true;
                        });
                    pendingInputs.erase(pressIt != pendingInputs.end() ? pressIt : pendingInputs.begin());
                }
                pendingInputs.push_back(std::move(item));
            }
            inputActionsSubmitted.fetch_add(1, std::memory_order_relaxed);
            transport->SendEncrypted(type, payload, payloadLen);
        }

        void SendMustExecuteAction(osmium::proto::AppPacketType type, const void* payload, size_t payloadLen)
        {
            EnqueueOutbound(type, payload, payloadLen, true);
        }

        void ReleaseHeldInputInternal(bool includeKeys, bool sendDirectly)
        {
            std::vector<OutboundPacket> releases;
            {
                std::lock_guard<std::mutex> il(inputStateMutex);
                for (uint8_t button = 1; button <= 8; ++button)
                {
                    const uint8_t bit = static_cast<uint8_t>(1U << (button - 1));
                    if ((heldMouseButtons & bit) == 0) continue;
                    heldMouseButtons &= static_cast<uint8_t>(~bit);
                    osmium::proto::InputMouseButtonPayload pkt{};
                    pkt.button = button;
                    pkt.isDown = 0;
                    OutboundPacket ob;
                    ob.type = osmium::proto::AppPacketType::InputMouseButton;
                    ob.payload.assign(reinterpret_cast<const uint8_t*>(&pkt),
                                      reinterpret_cast<const uint8_t*>(&pkt) + sizeof(pkt));
                    ob.mustExecute = true;
                    releases.push_back(std::move(ob));
                }
                for (uint16_t vk = 0; includeKeys && vk < 256; ++vk)
                {
                    uint8_t& byte = heldKeys[vk >> 3];
                    const uint8_t bit = static_cast<uint8_t>(1U << (vk & 7));
                    if ((byte & bit) == 0) continue;
                    byte &= static_cast<uint8_t>(~bit);
                    osmium::proto::InputKeyPayload pkt{};
                    pkt.vkCode = vk;
                    pkt.scanCode = heldKeyScan[vk];
                    pkt.isExtended = heldKeyExt[vk];
                    pkt.isDown = 0;
                    OutboundPacket ob;
                    ob.type = osmium::proto::AppPacketType::InputKey;
                    ob.payload.assign(reinterpret_cast<const uint8_t*>(&pkt),
                                      reinterpret_cast<const uint8_t*>(&pkt) + sizeof(pkt));
                    ob.mustExecute = true;
                    releases.push_back(std::move(ob));
                }
                if (!releases.empty()) ScheduleInputSyncBurstLocked();
            }
            if (releases.empty()) return;
            if (sendDirectly)
            {
                for (auto& ob : releases)
                {
                    SendMustExecuteActionDirect(ob.type, ob.payload.data(), ob.payload.size());
                }
            }
            else
            {
                EnqueueOutboundBatch(std::move(releases));
            }
        }

        void HandleControlFeedback(const osmium::proto::ControlFeedbackPayload& feedback)
        {
            if (feedback.actionSeq == 0 ||
                feedback.status != static_cast<uint8_t>(osmium::proto::ControlFeedbackStatus::Applied)) return;
            bool removed = false;
            {
                std::lock_guard<std::mutex> pl(pendingInputMutex);
                for (auto it = pendingInputs.begin(); it != pendingInputs.end(); ++it)
                {
                    const auto* hdr = reinterpret_cast<const osmium::proto::AppPacketHeader*>(it->payload.data());
                    if (hdr->reserved == feedback.actionSeq)
                    {
                        pendingInputs.erase(it);
                        removed = true;
                        break;
                    }
                }
            }
            if (removed) inputActionsAcked.fetch_add(1, std::memory_order_relaxed);
        }

        int RetransmitPendingInputs(uint64_t nowMs)
        {
            static constexpr uint64_t retxOffsetsMs[] = {8, 25, 65, 150, 300, 500};
            static constexpr int kMaxRetxCopies = static_cast<int>(sizeof(retxOffsetsMs) / sizeof(retxOffsetsMs[0]));
            std::vector<PendingInputAction> toSend;
            int waitMs = 8;
            {
                std::lock_guard<std::mutex> pl(pendingInputMutex);
                for (auto it = pendingInputs.begin(); it != pendingInputs.end();)
                {
                    // Keep legacy-host/unconfirmed entries visible through the 1.2s UI timeout.
                    if (nowMs - it->firstSendMs >= 2000)
                    {
                        it = pendingInputs.erase(it);
                        continue;
                    }
                    if (!it->reliable && it->copiesSent < kMaxRetxCopies)
                    {
                        if (nowMs < it->nextSendMs)
                        {
                            waitMs = std::min<int>(waitMs, std::max<int>(1, static_cast<int>(it->nextSendMs - nowMs)));
                            ++it;
                            continue;
                        }
                        toSend.push_back(*it);
                        const int offsetIdx = std::min<int>(static_cast<int>(it->copiesSent), kMaxRetxCopies - 1);
                        it->copiesSent++;
                        if (it->copiesSent < kMaxRetxCopies)
                        {
                            it->nextSendMs = it->firstSendMs + retxOffsetsMs[offsetIdx];
                        }
                    }
                    ++it;
                }
            }
            for (const auto& pkt : toSend)
            {
                transport->SendEncrypted(pkt.type, pkt.payload.data(), pkt.payload.size());
            }
            return waitMs;
        }

        // Caller holds inputStateMutex. Quick snapshots (+14ms, +55ms, +120ms) follow every
        // release so a dropped/delayed mouse-up is repaired before Windows registers a long-press or drag.
        void ScheduleInputSyncBurstLocked()
        {
            inputSyncBurst = 3;
            nextInputSyncMs = std::min<uint64_t>(nextInputSyncMs, MobileTransport::NowMillis() + 14ULL);
        }

        void MaybeSendInputStateSync(uint64_t nowMs)
        {
            if (!transport) return;
            osmium::proto::InputStateSyncPayload sync{};
            sync.hdr.type = static_cast<uint8_t>(osmium::proto::AppPacketType::InputStateSync);
            {
                std::lock_guard<std::mutex> il(inputStateMutex);
                if (nowMs < nextInputSyncMs) return;
                bool anyHeld = heldMouseButtons != 0;
                for (uint8_t b : heldKeys) anyHeld = anyHeld || b != 0;
                uint64_t intervalMs = anyHeld ? 250ULL : 1000ULL;
                if (inputSyncBurst > 0 && --inputSyncBurst > 0)
                {
                    intervalMs = (inputSyncBurst >= 2) ? 41ULL : 65ULL;
                }
                nextInputSyncMs = nowMs + intervalMs;
                sync.lastActionSeq = lastAllocatedActionSeq.load(std::memory_order_acquire);
                sync.mouseButtons = heldMouseButtons;
                std::memcpy(sync.heldKeys, heldKeys, sizeof(sync.heldKeys));
            }
            transport->SendEncrypted(osmium::proto::AppPacketType::InputStateSync, &sync, sizeof(sync));
        }

        void RequestIdr(uint64_t minGapMs, bool useBackoff = true)
        {
            uint64_t nowMs = MobileTransport::NowMillis();
            if (minGapMs > 0 && nowMs < activeKeyNackUntilMs.load(std::memory_order_relaxed))
            {
                return;
            }
            const uint64_t rttMs = transport ? static_cast<uint64_t>(transport->GetRttMs()) : 0ULL;
            const uint64_t effRttMs = (rttMs > 0)
                                          ? rttMs
                                          : (lastVideoChunkMs.load(std::memory_order_relaxed) != 0 ? 250ULL : 0ULL);
            uint64_t effectiveGap = minGapMs;
            if (minGapMs > 0)
            {
                const uint64_t rttFloor = std::clamp<uint64_t>(effRttMs * 2ULL + 300ULL, minGapMs, 8000ULL);
                effectiveGap = std::max(minGapMs, rttFloor);
            }
            if (useBackoff && effectiveGap > 0)
            {
                const uint32_t retries = idrRetryCount.load(std::memory_order_relaxed);
                if (retries == 1) effectiveGap = std::max<uint64_t>(effectiveGap + 200ULL, 450ULL);
                else if (retries == 2) effectiveGap = std::max<uint64_t>(effectiveGap * 2ULL, 750ULL);
                else if (retries >= 3) effectiveGap = std::max<uint64_t>(effectiveGap * 2ULL, 1100ULL);
                effectiveGap = std::min<uint64_t>(effectiveGap, 10000ULL);
            }
            uint64_t last = lastIdrRequestMs.load(std::memory_order_relaxed);
            if (last != 0 && nowMs - last < effectiveGap) return;
            if (!lastIdrRequestMs.compare_exchange_strong(last, nowMs, std::memory_order_relaxed)) return;
            if (useBackoff)
            {
                idrRetryCount.fetch_add(1, std::memory_order_relaxed);
            }
            osmium::proto::AppPacketHeader idrReq{};
            EnqueueOutbound(osmium::proto::AppPacketType::VideoIdrRequest, &idrReq, sizeof(idrReq),
                            false, false, true);
        }

        void ScheduleVideoPipelineRecovery(bool hardRebuildDecoder)
        {
            {
                std::lock_guard<std::mutex> lock(frameQueueMutex);
                frameQueue.clear();
                decodeGate.Reset();
            }
            resetReassembler.store(true, std::memory_order_release);
            const int32_t wantMode = hardRebuildDecoder ? 2 : 1;
            int32_t prev = pendingRecoverMode.load(std::memory_order_relaxed);
            while (prev < wantMode &&
                   !pendingRecoverMode.compare_exchange_weak(prev, wantMode, std::memory_order_acq_rel))
            {
            }
            idrRetryCount.store(0, std::memory_order_relaxed);
            lastIdrRequestMs.store(0, std::memory_order_relaxed);
            frameQueueCv.notify_all();
            RequestIdr(0, false);
        }

        void ResetVideoPipelineForRecovery(bool hardRebuildDecoder)
        {
            {
                std::lock_guard<std::mutex> lock(frameQueueMutex);
                frameQueue.clear();
                decodeGate.Reset();
            }
            resetReassembler.store(true, std::memory_order_release);
            decoder.RecoverCodec(hardRebuildDecoder);
            idrRetryCount.store(0, std::memory_order_relaxed);
            lastIdrRequestMs.store(0, std::memory_order_relaxed);
            RequestIdr(0, false);
        }

        void ApplyPendingSurfaceAndRecoveryOnDecodeThread()
        {
            bool applySurf = false;
#if defined(OSMIUM_MOBILE_ANDROID)
            ANativeWindow* nextWin = nullptr;
            {
                std::lock_guard<std::mutex> sl(pendingSurfaceMutex);
                if (hasPendingSurface)
                {
                    applySurf = true;
                    hasPendingSurface = false;
                    nextWin = pendingWindow;
                    pendingWindow = nullptr;
                }
            }
            if (applySurf)
            {
                decoder.SetSurface(nextWin);
                if (nextWin)
                {
                    ANativeWindow_release(nextWin);
                }
            }
#else
            int64_t nextHandle = 0;
            {
                std::lock_guard<std::mutex> sl(pendingSurfaceMutex);
                if (hasPendingSurface)
                {
                    applySurf = true;
                    hasPendingSurface = false;
                    nextHandle = pendingSurfaceHandleId;
                }
            }
            if (applySurf)
            {
                decoder.SetSurfaceHandle(nextHandle);
            }
#endif
            const int32_t recMode = pendingRecoverMode.exchange(0, std::memory_order_acq_rel);
            if (recMode > 0 && !applySurf)
            {
                decoder.RecoverCodec(recMode >= 2);
            }
        }

        void PushEvent(int32_t type, int32_t flags, const uint8_t* data, size_t len)
        {
            std::lock_guard<std::mutex> lock(eventMutex);
            if (eventQueue.size() >= 65536)
            {
                // Never evict reliable AuxData chunks (type 3) if a non-aux status event can be dropped.
                auto it = eventQueue.begin();
                while (it != eventQueue.end() && it->type == 3) ++it;
                if (it != eventQueue.end())
                {
                    eventQueue.erase(it);
                }
                else
                {
                    eventQueue.pop_front();
                }
            }
            QueuedEvent ev;
            ev.type = type;
            ev.flags = flags;
            if (data && len > 0) ev.payload.assign(data, data + len);
            eventQueue.push_back(std::move(ev));
        }

        void PushStringEvent(int32_t type, const std::string& s)
        {
            PushEvent(type, 0, reinterpret_cast<const uint8_t*>(s.data()), s.size());
        }
    };

    std::mutex g_SessionRegistryMutex;
    std::unordered_map<void*, std::shared_ptr<MobileSessionContext>> g_SessionRegistry;

    void* RegisterSessionHandle(const std::shared_ptr<MobileSessionContext>& ctx)
    {
        if (!ctx) return nullptr;
        void* key = ctx.get();
        std::lock_guard<std::mutex> lock(g_SessionRegistryMutex);
        g_SessionRegistry[key] = ctx;
        return key;
    }

    std::shared_ptr<MobileSessionContext> LookupSessionHandle(void* handle)
    {
        if (!handle) return nullptr;
        std::lock_guard<std::mutex> lock(g_SessionRegistryMutex);
        auto it = g_SessionRegistry.find(handle);
        return (it != g_SessionRegistry.end()) ? it->second : nullptr;
    }

    std::shared_ptr<MobileSessionContext> TakeSessionHandle(void* handle)
    {
        if (!handle) return nullptr;
        std::lock_guard<std::mutex> lock(g_SessionRegistryMutex);
        auto it = g_SessionRegistry.find(handle);
        if (it == g_SessionRegistry.end()) return nullptr;
        auto ptr = std::move(it->second);
        g_SessionRegistry.erase(it);
        return ptr;
    }

    std::vector<std::shared_ptr<MobileSessionContext>> SnapshotActiveSessions()
    {
        std::vector<std::shared_ptr<MobileSessionContext>> out;
        std::lock_guard<std::mutex> lock(g_SessionRegistryMutex);
        out.reserve(g_SessionRegistry.size());
        for (const auto& kv : g_SessionRegistry)
        {
            if (kv.second) out.push_back(kv.second);
        }
        return out;
    }

    void SendLoop(MobileSessionContext* ctx)
    {
        SetCurrentThreadRealtimePriority(-6);
        std::vector<OutboundPacket> batch;
        batch.reserve(16);
        while (!ctx->stopFlag.load(std::memory_order_acquire))
        {
            batch.clear();
            {
                std::unique_lock<std::mutex> ql(ctx->sendQueueMutex);
                ctx->sendQueueCv.wait_for(
                    ql,
                    std::chrono::milliseconds(50),
                    [ctx]()
                    {
                        return ctx->stopFlag.load(std::memory_order_acquire) || !ctx->sendQueue.empty();
                    });
                if (ctx->stopFlag.load(std::memory_order_acquire)) break;
                while (!ctx->sendQueue.empty() && batch.size() < 32)
                {
                    batch.push_back(std::move(ctx->sendQueue.front()));
                    ctx->sendQueue.pop_front();
                }
            }
            if (!ctx->transport) continue;
            for (auto& ob : batch)
            {
                if (ctx->stopFlag.load(std::memory_order_acquire)) break;
                if (ob.mustExecute)
                {
                    ctx->SendMustExecuteActionDirect(ob.type, ob.payload.data(), ob.payload.size());
                }
                else
                {
                    ctx->transport->SendEncrypted(ob.type, ob.payload.data(), ob.payload.size());
                    if (ob.duplicateIfUnreliable &&
                        !ctx->transport->IsKcpActive() &&
                        ctx->transport->GetRoute() != static_cast<int32_t>(TransportRoute::CloudRelay))
                    {
                        ctx->transport->SendEncrypted(ob.type, ob.payload.data(), ob.payload.size());
                    }
                }
            }
        }
    }

    void RecvLoop(MobileSessionContext* ctx)
    {
        SetCurrentThreadRealtimePriority(-10);
        uint64_t lastPingMs = 0;
        uint64_t lastReportedRttSeq = 0;
        uint64_t lastStatsMs = MobileTransport::NowMillis();
        uint64_t lastStalePurgeMs = lastStatsMs;
        uint64_t lastKeyNackCheckMs = lastStatsMs;
        uint64_t lastRxMs = lastStatsMs;
        ctx->lastRenderedMs.store(lastStatsMs, std::memory_order_relaxed);
        std::vector<uint8_t> plain;
        
        if (!ctx->auxOnlyMode.load(std::memory_order_acquire))
        {
            ctx->RequestIdr(0, false);
        }

        while (!ctx->stopFlag.load(std::memory_order_acquire))
        {
            if (ctx->resetReassembler.exchange(false, std::memory_order_acq_rel))
            {
                ctx->reassembler.Reset();
            }

            uint64_t nowMs = MobileTransport::NowMillis();
            const bool isAuxOnly = ctx->auxOnlyMode.load(std::memory_order_acquire);
            const int inputRecvWaitMs = isAuxOnly ? 12 : ctx->RetransmitPendingInputs(nowMs);
            if (!isAuxOnly)
            {
                ctx->MaybeSendInputStateSync(nowMs);
            }

            if (!isAuxOnly &&
                nowMs - lastKeyNackCheckMs >= 15ULL &&
                ctx->transport->GetRoute() != static_cast<int32_t>(TransportRoute::CloudRelay))
            {
                lastKeyNackCheckMs = nowMs;
                osmium::proto::VideoKeyChunkNackPayload nack{};
                bool firstAttempt = false;
                const uint32_t rttMs = ctx->transport->GetRttMs();
                const size_t nackBytes = ctx->reassembler.CollectKeyframeNack(nowMs, rttMs, nack, firstAttempt);
                if (nackBytes > 0)
                {
                    ctx->transport->SendEncrypted(osmium::proto::AppPacketType::VideoKeyChunkNack, &nack, nackBytes);
                    if (firstAttempt)
                    {
                        const uint64_t effRtt = (rttMs > 0) ? static_cast<uint64_t>(rttMs) : 250ULL;
                        ctx->activeKeyNackUntilMs.store(
                            nowMs + std::clamp<uint64_t>(effRtt * 2ULL + 300ULL, 350ULL, 6000ULL),
                            std::memory_order_relaxed);
                    }
                }
            }

            // Send Ping every 250ms; only attach RTT when a fresh Pong updated it so
            // transient Wi-Fi stalls are never echoed multiple times to Host congestion control.
            if (nowMs - lastPingMs >= 250ULL)
            {
                const uint32_t lossX100 = ctx->transport->GetPacketLossPercentX100();
                const uint8_t lossSteps = static_cast<uint8_t>(std::min<uint32_t>(63U, (lossX100 + 19U) / 20U));
                const uint64_t rttSeq = ctx->transport->GetRttSampleSeq();
                const bool hasFreshRtt = (rttSeq != lastReportedRttSeq);
                if (hasFreshRtt) lastReportedRttSeq = rttSeq;
                osmium::proto::PingPongPayload ping{};
                ping.hdr.type = static_cast<uint8_t>(osmium::proto::AppPacketType::Ping);
                if (hasFreshRtt || lossSteps > 0)
                {
                    ping.hdr.flags = osmium::proto::kPingFlagHasTelemetry | static_cast<uint8_t>(lossSteps << 1);
                    ping.hdr.reserved = hasFreshRtt
                        ? static_cast<uint16_t>(std::min<uint32_t>(65535U, ctx->transport->GetRttMs()))
                        : 0;
                }
                ping.timestampUs = MobileTransport::NowMicros();
                ctx->transport->SendEncrypted(osmium::proto::AppPacketType::Ping, &ping, sizeof(ping));
                lastPingMs = nowMs;
            }

            // Update 1-second stats window
            if (nowMs - lastStatsMs >= 1000ULL)
            {
                uint64_t dtMs = std::max<uint64_t>(1, nowMs - lastStatsMs);
                uint64_t bytes = ctx->bytesRecvWindow.exchange(0, std::memory_order_relaxed);
                uint32_t rendered = ctx->renderedFramesWindow.exchange(0, std::memory_order_relaxed);
                ctx->bitrateKbps.store(static_cast<uint32_t>((bytes * 8ULL) / dtMs), std::memory_order_relaxed);
                ctx->fps.store(static_cast<uint32_t>((rendered * 1000ULL) / dtMs), std::memory_order_relaxed);
                lastStatsMs = nowMs;
            }

            // Detect peer timeout: clients send Ping every 250ms; 15s (direct) / 22s (relay)
            // tolerates transient roams while preventing 42s zombie stalls.
            const uint64_t transportAuthRxMs = ctx->transport->GetLastAuthRxMs();
            const uint64_t effectiveRxMs =
                (transportAuthRxMs > lastRxMs && transportAuthRxMs <= nowMs) ? transportAuthRxMs : lastRxMs;
            const uint64_t peerTimeoutMs =
                (ctx->transport->GetRoute() == static_cast<int32_t>(TransportRoute::CloudRelay))
                    ? 22000ULL
                    : 15000ULL;
            if (ctx->transport->ShouldAbortForNetworkSwitch(nowMs, effectiveRxMs))
            {
                ctx->sessionActive.store(false, std::memory_order_release);
                ctx->PushStringEvent(4, "Network changed - reconnecting");
                break;
            }
            if (nowMs >= effectiveRxMs && nowMs - effectiveRxMs > peerTimeoutMs)
            {
                ctx->sessionActive.store(false, std::memory_order_release);
                ctx->PushStringEvent(4, "Connection timed out");
                break;
            }

            int r = ctx->transport->ReceiveEncrypted(plain, inputRecvWaitMs);
            if (r < 0)
            {
                ctx->sessionActive.store(false, std::memory_order_release);
                ctx->PushStringEvent(4, "Transport closed");
                break;
            }

            nowMs = MobileTransport::NowMillis();
            if (!isAuxOnly && nowMs - lastStalePurgeMs >= 40ULL)
            {
                lastStalePurgeMs = nowMs;
                if (ctx->reassembler.PurgeStale(nowMs, ctx->transport->GetRttMs()))
                {
                    ctx->droppedFrames.fetch_add(1, std::memory_order_relaxed);
                }
            }

            if (r == 0 || plain.size() < sizeof(osmium::proto::AppPacketHeader)) continue;

            // Drain up to 32 immediately available packets per burst with zero poll()/clock syscalls.
            bool ended = false;
            for (int burst = 0; burst < 32 && !ctx->stopFlag.load(std::memory_order_acquire); ++burst)
            {
                if (burst > 0)
                {
                    if (ctx->resetReassembler.exchange(false, std::memory_order_acq_rel))
                    {
                        ctx->reassembler.Reset();
                    }
                    r = ctx->transport->ReceiveEncrypted(plain, 0);
                    if (r < 0)
                    {
                        ctx->sessionActive.store(false, std::memory_order_release);
                        ctx->PushStringEvent(4, "Transport closed");
                        ended = true;
                        break;
                    }
                    if (r == 0 || plain.size() < sizeof(osmium::proto::AppPacketHeader)) break;
                }

                lastRxMs = nowMs;
                ctx->bytesRecvWindow.fetch_add(plain.size(), std::memory_order_relaxed);

                auto type = static_cast<osmium::proto::AppPacketType>(plain[0]);
                if (type == osmium::proto::AppPacketType::ControlFeedback &&
                    plain.size() >= sizeof(osmium::proto::ControlFeedbackPayload))
                {
                    ctx->HandleControlFeedback(
                        *reinterpret_cast<const osmium::proto::ControlFeedbackPayload*>(plain.data()));
                    continue;
                }

                const bool isVideoData = type == osmium::proto::AppPacketType::VideoChunk &&
                    plain.size() > sizeof(osmium::proto::VideoChunkHeader);
                const bool isVideoParity = type == osmium::proto::AppPacketType::VideoFecChunk &&
                    plain.size() > sizeof(osmium::proto::VideoFecHeader);
                if (isVideoData || isVideoParity)
                {
                    if (isAuxOnly) continue;
                    ctx->lastVideoChunkMs.store(nowMs, std::memory_order_relaxed);
                    AssembledVideoFrame frame;
                    const bool assembled = isVideoData
                        ? ctx->reassembler.PushChunk(
                              reinterpret_cast<const osmium::proto::VideoChunkHeader*>(plain.data()),
                              plain.data() + sizeof(osmium::proto::VideoChunkHeader),
                              plain.size() - sizeof(osmium::proto::VideoChunkHeader),
                              nowMs,
                              frame)
                        : ctx->reassembler.PushParity(
                              reinterpret_cast<const osmium::proto::VideoFecHeader*>(plain.data()),
                              plain.data() + sizeof(osmium::proto::VideoFecHeader),
                              plain.size() - sizeof(osmium::proto::VideoFecHeader),
                              nowMs,
                              frame);
                    if (assembled)
                    {
                        ctx->receivedFrames.fetch_add(1, std::memory_order_relaxed);
                        ctx->colorFlags.store(frame.colorFlags, std::memory_order_relaxed);
                        uint32_t queueDropped;
                        {
                            std::lock_guard<std::mutex> ql(ctx->frameQueueMutex);
                            queueDropped = ctx->decodeGate.Enqueue(ctx->frameQueue, std::move(frame));
                        }
                        if (queueDropped)
                        {
                            ctx->droppedFrames.fetch_add(queueDropped, std::memory_order_relaxed);
                        }
                        ctx->frameQueueCv.notify_one();
                    }
                }
                else if (type == osmium::proto::AppPacketType::HostStatusJson &&
                         plain.size() > sizeof(osmium::proto::AppPacketHeader))
                {
                    if (isAuxOnly) continue;
                    const char* jsonPtr = reinterpret_cast<const char*>(
                        plain.data() + sizeof(osmium::proto::AppPacketHeader));
                    const size_t jsonLen = plain.size() - sizeof(osmium::proto::AppPacketHeader);
                    std::string_view sv(jsonPtr, jsonLen);
                    if (sv.find("\"smartFullscreenEngaged\":true") != std::string_view::npos)
                    {
                        ctx->hasLastAbsMouse.store(false, std::memory_order_relaxed);
                        ctx->lastAbsMouseReliableSent.store(false, std::memory_order_relaxed);
                    }
                    ctx->PushEvent(
                        2,
                        0,
                        plain.data() + sizeof(osmium::proto::AppPacketHeader),
                        jsonLen);
                }
                else if (type == osmium::proto::AppPacketType::HostTextFocus &&
                         plain.size() >= sizeof(osmium::proto::HostTextFocusPayload))
                {
                    if (isAuxOnly) continue;
                    ctx->PushEvent(
                        6,
                        0,
                        plain.data() + sizeof(osmium::proto::AppPacketHeader),
                        sizeof(osmium::proto::HostTextFocusPayload) - sizeof(osmium::proto::AppPacketHeader));
                }
                else if (type == osmium::proto::AppPacketType::Pong &&
                         plain.size() >= sizeof(osmium::proto::PingPongPayload))
                {
                    const auto* pong = reinterpret_cast<const osmium::proto::PingPongPayload*>(plain.data());
                    uint64_t nowUs = MobileTransport::NowMicros();
                    if (nowUs >= pong->timestampUs)
                    {
                        const uint64_t rttUs = nowUs - pong->timestampUs;
                        ctx->transport->RecordRttMs(static_cast<uint32_t>(rttUs / 1000ULL));
                        if (pong->hostTimeUs > 0)
                        {
                            const int64_t midClientUs = static_cast<int64_t>(pong->timestampUs + (rttUs / 2ULL));
                            ctx->audio.RecordClockOffset(
                                midClientUs - static_cast<int64_t>(pong->hostTimeUs),
                                static_cast<uint32_t>(std::min<uint64_t>(rttUs, UINT32_MAX)));
                        }
                    }
                }
                else if (type == osmium::proto::AppPacketType::AuxData &&
                         plain.size() > sizeof(osmium::proto::AppPacketHeader))
                {
                    ctx->PushEvent(
                        3,
                        0,
                        plain.data() + sizeof(osmium::proto::AppPacketHeader),
                        plain.size() - sizeof(osmium::proto::AppPacketHeader));
                }
                else if (type == osmium::proto::AppPacketType::AudioFrame &&
                         plain.size() >= sizeof(osmium::proto::AudioFrameHeader))
                {
                    if (isAuxOnly) continue;
                    // Fallback audio delivery over main transport when independent audio channel is unavailable.
                    if (!ctx->audioMuted.load(std::memory_order_acquire))
                    {
                        const auto* hdr = reinterpret_cast<const osmium::proto::AudioFrameHeader*>(plain.data());
                        const size_t primaryEnd = sizeof(osmium::proto::AudioFrameHeader) + hdr->payloadBytes;
                        if (plain.size() >= primaryEnd)
                        {
                            const uint8_t* redPtr = nullptr;
                            uint16_t redLen = 0;
                            if ((hdr->hdr.flags & osmium::proto::kAudioFlagHasPrevRedundant) != 0 &&
                                hdr->redundantBytes > 0 &&
                                plain.size() >= primaryEnd + hdr->redundantBytes)
                            {
                                redPtr = plain.data() + primaryEnd;
                                redLen = hdr->redundantBytes;
                            }
                            ctx->audio.PushOpusFrame(
                                plain.data() + sizeof(osmium::proto::AudioFrameHeader),
                                hdr->payloadBytes,
                                hdr->sampleRate,
                                hdr->channels,
                                hdr->sampleCount,
                                hdr->sequence,
                                hdr->captureTimeUs,
                                hdr->hdr.flags,
                                redPtr,
                                redLen);
                        }
                    }
                }
                else if (type == osmium::proto::AppPacketType::Disconnect)
                {
                    ctx->sessionActive.store(false, std::memory_order_release);
                    ctx->PushStringEvent(4, "Host disconnected");
                    ended = true;
                    break;
                }
            }
            if (ended) break;
        }
    }

    void AudioRecvLoop(MobileSessionContext* ctx, std::shared_ptr<MobileTransport> audioTransport)
    {
        if (!ctx || !audioTransport) return;
        // Strictly below video RecvLoop (-10) and DecodeLoop (-6) so audio can NEVER starve video.
        SetCurrentThreadRealtimePriority(-4);
        std::vector<uint8_t> plain;
        uint64_t lastAudioPingMs = 0;

        while (!ctx->stopFlag.load(std::memory_order_acquire))
        {
            if (ctx->GetAudioTransport().get() != audioTransport.get()) break;

            const uint64_t nowMs = MobileTransport::NowMillis();
            if (nowMs - lastAudioPingMs >= 300ULL)
            {
                lastAudioPingMs = nowMs;
                uint16_t lossPermille = 0, jitterMs = 0, bufferMs = 0;
                ctx->audio.GetAudioTelemetry(lossPermille, jitterMs, bufferMs);

                osmium::proto::AudioPingPongPayload ping{};
                ping.hdr.flags = osmium::proto::kAudioPingFlagHasTelemetry;
                ping.hdr.reserved = jitterMs;
                ping.clientTimeUs = MobileTransport::NowMicros();
                ping.hostTimeUs = 0;
                ping.audioLossPermille = lossPermille;
                ping.playoutBufferMs = bufferMs;
                audioTransport->SendEncrypted(osmium::proto::AppPacketType::AudioPing, &ping, sizeof(ping));
            }

            int r = audioTransport->ReceiveEncrypted(plain, 15);
            if (r < 0)
            {
                // Independent audio channel error/close NEVER terminates the video session!
                LOGW("Mobile independent audio channel ended; video session remains active");
                break;
            }
            if (r == 0 || plain.size() < sizeof(osmium::proto::AppPacketHeader)) continue;

            for (int burst = 0; burst < 32 && !ctx->stopFlag.load(std::memory_order_acquire); ++burst)
            {
                if (burst > 0)
                {
                    r = audioTransport->ReceiveEncrypted(plain, 0);
                    if (r <= 0 || plain.size() < sizeof(osmium::proto::AppPacketHeader)) break;
                }

                auto type = static_cast<osmium::proto::AppPacketType>(plain[0]);
                if (type == osmium::proto::AppPacketType::AudioFrame &&
                    plain.size() >= sizeof(osmium::proto::AudioFrameHeader))
                {
                    if (!ctx->audioMuted.load(std::memory_order_acquire))
                    {
                        const auto* hdr = reinterpret_cast<const osmium::proto::AudioFrameHeader*>(plain.data());
                        const size_t primaryEnd = sizeof(osmium::proto::AudioFrameHeader) + hdr->payloadBytes;
                        if (plain.size() >= primaryEnd)
                        {
                            const uint8_t* redPtr = nullptr;
                            uint16_t redLen = 0;
                            if ((hdr->hdr.flags & osmium::proto::kAudioFlagHasPrevRedundant) != 0 &&
                                hdr->redundantBytes > 0 &&
                                plain.size() >= primaryEnd + hdr->redundantBytes)
                            {
                                redPtr = plain.data() + primaryEnd;
                                redLen = hdr->redundantBytes;
                            }
                            ctx->audio.PushOpusFrame(
                                plain.data() + sizeof(osmium::proto::AudioFrameHeader),
                                hdr->payloadBytes,
                                hdr->sampleRate,
                                hdr->channels,
                                hdr->sampleCount,
                                hdr->sequence,
                                hdr->captureTimeUs,
                                hdr->hdr.flags,
                                redPtr,
                                redLen);
                        }
                    }
                }
                else if (type == osmium::proto::AppPacketType::AudioPong &&
                         plain.size() >= sizeof(osmium::proto::AudioPingPongPayload))
                {
                    const auto* pong = reinterpret_cast<const osmium::proto::AudioPingPongPayload*>(plain.data());
                    const uint64_t nowUs = MobileTransport::NowMicros();
                    if (nowUs >= pong->clientTimeUs)
                    {
                        const uint64_t rttUs = nowUs - pong->clientTimeUs;
                        audioTransport->RecordRttMs(static_cast<uint32_t>(rttUs / 1000ULL));
                        if (pong->hostTimeUs > 0)
                        {
                            const int64_t midClientUs = static_cast<int64_t>(pong->clientTimeUs + (rttUs / 2ULL));
                            ctx->audio.RecordClockOffset(
                                midClientUs - static_cast<int64_t>(pong->hostTimeUs),
                                static_cast<uint32_t>(std::min<uint64_t>(rttUs, UINT32_MAX)));
                        }
                    }
                }
                else if (type == osmium::proto::AppPacketType::Disconnect)
                {
                    return;
                }
            }
        }
    }

    void DecodeLoop(MobileSessionContext* ctx)
    {
        SetCurrentThreadRealtimePriority(-6);
        uint64_t lastWatchdogRecoverMs = 0;
        uint32_t watchdogRecoverCount = 0;
        uint64_t lastSurfaceRebindReqMs = 0;
        uint64_t lastBacklogIdrMs = 0;

        auto onRendered = [&](uint32_t rendered, uint32_t decUs, uint64_t renderedCaptureUs, bool resetIdrBackoff)
        {
            if (rendered == 0) return;
            const uint64_t nowUs = MobileTransport::NowMicros();
            if (renderedCaptureUs > 0)
            {
                ctx->audio.NotifyVideoFrameRendered(renderedCaptureUs, nowUs);
            }
            const uint64_t nowMs = nowUs / 1000ULL;
            ctx->lastRenderedMs.store(nowMs, std::memory_order_relaxed);
            if (resetIdrBackoff)
            {
                ctx->idrRetryCount.store(0, std::memory_order_relaxed);
            }
            watchdogRecoverCount = 0;
            ctx->decodeTimeUs.store(decUs, std::memory_order_relaxed);
            ctx->renderedFramesWindow.fetch_add(rendered, std::memory_order_relaxed);
            if (!ctx->firstFrameRendered.exchange(true, std::memory_order_acq_rel))
            {
                ctx->PushEvent(1, 0, nullptr, 0);
            }
        };

        while (!ctx->stopFlag.load(std::memory_order_acquire))
        {
            ctx->ApplyPendingSurfaceAndRecoveryOnDecodeThread();

            AssembledVideoFrame frame;
            bool hasFrame = false;
            bool gateWaiting = false;
            size_t queuedAfterPop = 0;
            uint64_t queueSpanMs = 0;
            uint32_t gateDropped = 0;
            const uint64_t rttMs = static_cast<uint64_t>(ctx->transport->GetRttMs());
            const uint64_t reorderGraceMs =
                std::clamp<uint64_t>(rttMs / 2ULL + 25ULL, 25ULL, 140ULL);
            const int waitMs = ctx->decoder.HasInFlightFrames() ? 4 : 30;
            {
                std::unique_lock<std::mutex> lock(ctx->frameQueueMutex);
                ctx->frameQueueCv.wait_for(
                    lock,
                    std::chrono::milliseconds(waitMs),
                    [ctx]
                    {
                        if (ctx->stopFlag.load(std::memory_order_acquire)) return true;
                        if (ctx->pendingRecoverMode.load(std::memory_order_acquire) != 0) return true;
                        {
                            std::lock_guard<std::mutex> sl(ctx->pendingSurfaceMutex);
                            if (ctx->hasPendingSurface) return true;
                        }
                        if (ctx->frameQueue.empty()) return false;
                        // Avoid 1000Hz busy-spin when waitingForKeyframe with only P-frames queued
                        if (ctx->decodeGate.waitingForKeyframe)
                        {
                            for (const auto& f : ctx->frameQueue)
                            {
                                if (f.isKeyFrame) return true;
                            }
                            return false;
                        }
                        return true;
                    });
                if (ctx->stopFlag.load(std::memory_order_acquire)) break;
                hasFrame = ctx->decodeGate.SelectNext(
                    ctx->frameQueue, MobileTransport::NowMillis(), gateDropped, frame, reorderGraceMs);
                gateWaiting = ctx->decodeGate.waitingForKeyframe;
                queuedAfterPop = ctx->frameQueue.size();
                if (ctx->frameQueue.size() >= 2 &&
                    ctx->frameQueue.back().captureTimeUs > ctx->frameQueue.front().captureTimeUs)
                {
                    queueSpanMs =
                        (ctx->frameQueue.back().captureTimeUs - ctx->frameQueue.front().captureTimeUs) / 1000ULL;
                }
            }
            ctx->ApplyPendingSurfaceAndRecoveryOnDecodeThread();
            if (gateDropped != 0)
            {
                ctx->droppedFrames.fetch_add(gateDropped, std::memory_order_relaxed);
            }

            const bool bgPaused = ctx->backgroundPaused.load(std::memory_order_acquire);
            if (!bgPaused && (ctx->decoder.IsSurfaceStale() || !ctx->decoder.HasSurface()))
            {
                const uint64_t nowMs = MobileTransport::NowMillis();
                if (nowMs - lastSurfaceRebindReqMs >= 1000ULL)
                {
                    lastSurfaceRebindReqMs = nowMs;
                    LOGW("Video surface missing/stale; requesting SurfaceProducer rebind");
                    ctx->PushEvent(7, 0, nullptr, 0);
                }
            }

            // Trigger backlog-catchup IDR only on genuine time-span latency buildup (>= 250ms) or
            // near-full queue, with a long cooldown so high-FPS hosts (e.g. 120/240fps) never
            // self-trigger continuous IDR storms when the phone display runs at 60-120Hz.
            const bool severeBacklog =
                !bgPaused &&
                !gateWaiting &&
                ((queueSpanMs >= 250ULL && queuedAfterPop >= 12) ||
                    queuedAfterPop >= (osmium::kVideoMaxQueuedFrames * 3) / 4);
            if (severeBacklog)
            {
                const uint64_t nowMs = MobileTransport::NowMillis();
                const uint64_t backlogCooldownMs = std::max<uint64_t>(1500ULL, rttMs * 4ULL);
                if (lastBacklogIdrMs == 0 || (nowMs - lastBacklogIdrMs) >= backlogCooldownMs)
                {
                    lastBacklogIdrMs = nowMs;
                    ctx->RequestIdr(350);
                }
            }

            auto checkZeroFpsWatchdog = [&]() -> bool
            {
                if (ctx->backgroundPaused.load(std::memory_order_acquire))
                {
                    return false;
                }
                const uint64_t nowMs = MobileTransport::NowMillis();
                const uint64_t lastChunk = ctx->lastVideoChunkMs.load(std::memory_order_relaxed);
                const uint64_t lastRender = ctx->lastRenderedMs.load(std::memory_order_relaxed);
                const bool hasAssembledAny = ctx->receivedFrames.load(std::memory_order_relaxed) > 0;
                const uint64_t stallWindowMs = hasAssembledAny
                                                   ? std::max<uint64_t>(2200ULL, rttMs * 3ULL + 800ULL)
                                                   : std::clamp<uint64_t>(rttMs * 4ULL + 2500ULL, 6000ULL, 18000ULL);
                if (!hasAssembledAny && nowMs < ctx->activeKeyNackUntilMs.load(std::memory_order_relaxed))
                {
                    return false;
                }
                if (lastChunk != 0 &&
                    (nowMs - lastChunk) < 2000ULL &&
                    (nowMs - lastRender) >= stallWindowMs &&
                    (nowMs - lastWatchdogRecoverMs) >= stallWindowMs)
                {
                    lastWatchdogRecoverMs = nowMs;
                    watchdogRecoverCount++;
                    const bool hardRebuild = (watchdogRecoverCount >= 2);
                    LOGW("0-FPS watchdog triggered (video arriving, assembled=%d, no render for %llu ms, attempt=%u, hard=%d)",
                         hasAssembledAny ? 1 : 0, static_cast<unsigned long long>(nowMs - lastRender),
                         watchdogRecoverCount, hardRebuild ? 1 : 0);
                    ctx->ResetVideoPipelineForRecovery(hardRebuild);
                    if (watchdogRecoverCount >= 2 && (nowMs - lastSurfaceRebindReqMs) >= 1500ULL)
                    {
                        lastSurfaceRebindReqMs = nowMs;
                        ctx->PushEvent(7, 0, nullptr, 0);
                    }
                    return true;
                }
                return false;
            };

            if (!hasFrame)
            {
                // Drain hardware-pipelined decoded frames immediately so we never sit idle
                // for 30ms while a decoded frame is already waiting inside AMediaCodec.
                uint32_t drainDecUs = 0;
                uint64_t drainCaptureUs = 0;
                uint32_t drained = ctx->decoder.DrainPendingOutput(drainDecUs, &drainCaptureUs);
                if (drained > 0)
                {
                    onRendered(drained, drainDecUs, drainCaptureUs, !gateWaiting && queuedAfterPop <= osmium::kVideoMaxOrderedBacklog);
                }

                if (checkZeroFpsWatchdog())
                {
                    continue;
                }

                const uint64_t lastChunk = ctx->lastVideoChunkMs.load(std::memory_order_relaxed);
                if (!ctx->firstFrameRendered.load(std::memory_order_relaxed))
                {
                    if (lastChunk == 0)
                    {
                        ctx->RequestIdr(250, false);
                    }
                    else
                    {
                        ctx->RequestIdr(350, true);
                    }
                }
                else if (gateWaiting)
                {
                    ctx->RequestIdr(220);
                }
                if (queuedAfterPop > 0) std::this_thread::sleep_for(std::chrono::milliseconds(1));
                continue;
            }

            uint32_t decUs = 0;
            uint64_t renderedCaptureUs = 0;
            const uint32_t rendered = ctx->decoder.DecodeAndRender(
                frame, decUs, queuedAfterPop > 0, &renderedCaptureUs);
            if (rendered != 0)
            {
                const bool resetBackoff = frame.isKeyFrame ||
                    (!gateWaiting && queuedAfterPop <= osmium::kVideoMaxOrderedBacklog);
                onRendered(rendered, decUs, renderedCaptureUs > 0 ? renderedCaptureUs : frame.captureTimeUs, resetBackoff);
            }
            else
            {
                if (ctx->decoder.IsWaitingForKeyFrame())
                {
                    {
                        std::lock_guard<std::mutex> lock(ctx->frameQueueMutex);
                        ctx->decodeGate.waitingForKeyframe = true;
                    }
                    ctx->RequestIdr(220);
                }
                checkZeroFpsWatchdog();
            }
        }
    }
}

#if defined(OSMIUM_MOBILE_ANDROID)
// ---------------------------------------------------------------------------
// JNI Surface Bridge (called from Kotlin VideoSurfaceBridge.kt)
// ---------------------------------------------------------------------------
extern "C" JNIEXPORT jlong JNICALL
Java_com_osmium_osmium_1mobile_VideoSurfaceBridge_nativeRegisterSurface(
    JNIEnv* env,
    jobject /*thiz*/,
    jobject surface)
{
    if (!surface) return 0;
    ANativeWindow* window = ANativeWindow_fromSurface(env, surface);
    if (!window) return 0;
    std::lock_guard<std::mutex> lock(g_SurfaceMutex);
    int64_t id = g_NextSurfaceId++;
    g_Surfaces[id] = window;
    LOGI("Registered ANativeWindow id=%lld (%dx%d)",
         static_cast<long long>(id),
         ANativeWindow_getWidth(window),
         ANativeWindow_getHeight(window));
    return id;
}

extern "C" JNIEXPORT void JNICALL
Java_com_osmium_osmium_1mobile_VideoSurfaceBridge_nativeUnregisterSurface(
    JNIEnv* /*env*/,
    jobject /*thiz*/,
    jlong handleId)
{
    ANativeWindow* window = nullptr;
    {
        std::lock_guard<std::mutex> lock(g_SurfaceMutex);
        auto it = g_Surfaces.find(handleId);
        if (it != g_Surfaces.end())
        {
            window = it->second;
            g_Surfaces.erase(it);
        }
    }
    if (window)
    {
        ANativeWindow_release(window);
        LOGI("Unregistered ANativeWindow id=%lld", static_cast<long long>(handleId));
    }
}
#endif

// ---------------------------------------------------------------------------
// Pure C ABI for Dart FFI
// ---------------------------------------------------------------------------
extern "C"
{
    int32_t OsmiumMobile_GenerateKeyPair(
        uint8_t* outPubSpkiDer,
        int32_t* ioPubLen,
        void** outKeyHandle)
    {
        if (!outPubSpkiDer || !ioPubLen || !outKeyHandle) return 0;
        auto* pair = new EcdhKeyPair();
        if (!GenerateEcdhP256KeyPair(*pair))
        {
            delete pair;
            return 0;
        }
        int32_t needed = static_cast<int32_t>(pair->pubSpkiDer.size());
        if (*ioPubLen < needed)
        {
            *ioPubLen = needed;
            delete pair;
            return 0;
        }
        std::memcpy(outPubSpkiDer, pair->pubSpkiDer.data(), pair->pubSpkiDer.size());
        *ioPubLen = needed;
        *outKeyHandle = pair;
        return 1;
    }

    int32_t OsmiumMobile_DeriveSessionMaterial(
        void* keyHandle,
        const uint8_t* peerPubSpkiDer,
        int32_t peerPubLen,
        const uint8_t* sessionToken16,
        const uint8_t* challengeNonce,
        int32_t nonceLen,
        const char* accessCodeUtf8,
        uint8_t* outAesKey32,
        uint8_t* outAuthTag32)
    {
        if (!keyHandle || peerPubLen <= 0 || nonceLen < 0) return 0;
        auto* pair = static_cast<EcdhKeyPair*>(keyHandle);
        return DeriveSessionMaterial(
                   *pair,
                   peerPubSpkiDer,
                   static_cast<size_t>(peerPubLen),
                   sessionToken16,
                   challengeNonce,
                   static_cast<size_t>(nonceLen),
                   accessCodeUtf8,
                   outAesKey32,
                   outAuthTag32)
                   ? 1
                   : 0;
    }

    void OsmiumMobile_DestroyKeyPair(void* keyHandle)
    {
        delete static_cast<EcdhKeyPair*>(keyHandle);
    }

    int32_t OsmiumMobile_DeriveAudioKey(const uint8_t* aesKey32, uint8_t* outAudioKey32)
    {
        if (!aesKey32 || !outAudioKey32) return 0;
        return DeriveDirectionalSubkey(aesKey32, "OSM2-AUDIO-KEY", outAudioKey32) ? 1 : 0;
    }

    int32_t OsmiumMobile_CreateTransportEx(
        const char* stunHost,
        uint16_t stunPort,
        int32_t preferTailscale,
        void** outTransport,
        char* outCandidatesJson,
        int32_t jsonCap)
    {
        if (!outTransport) return 0;
        auto t = std::make_shared<MobileTransport>();
        t->SetPreferTailscale(preferTailscale != 0);
        std::string json;
        if (!stunHost && stunPort == 0)
        {
            json = "[]";
        }
        else if (!t->InitializeAndProbeStun(stunHost, stunPort, json))
        {
            return 0;
        }
        if (outCandidatesJson && jsonCap > 0)
        {
            std::strncpy(outCandidatesJson, json.c_str(), static_cast<size_t>(jsonCap - 1));
            outCandidatesJson[jsonCap - 1] = '\0';
        }
        *outTransport = RegisterTransportHandle(t);
        return 1;
    }

    int32_t OsmiumMobile_CreateTransport(
        const char* stunHost,
        uint16_t stunPort,
        void** outTransport,
        char* outCandidatesJson,
        int32_t jsonCap)
    {
        return OsmiumMobile_CreateTransportEx(stunHost, stunPort, 1, outTransport, outCandidatesJson, jsonCap);
    }

    int32_t OsmiumMobile_RefreshCandidates(
        void* transport,
        char* outCandidatesJson,
        int32_t jsonCap)
    {
        auto t = LookupTransportHandle(transport);
        if (!t || !outCandidatesJson || jsonCap <= 0) return 0;
        std::string json;
        if (!t->RefreshCandidates(json)) return 0;
        std::strncpy(outCandidatesJson, json.c_str(), static_cast<size_t>(jsonCap - 1));
        outCandidatesJson[jsonCap - 1] = '\0';
        return 1;
    }

    int32_t OsmiumMobile_ConnectPeerP2P(
        void* transport,
        const uint8_t* sessionToken16,
        const char* peerCandidatesJson,
        int32_t timeoutMs,
        int32_t* outRoute,
        char* outEndpoint,
        int32_t epCap)
    {
        auto t = LookupTransportHandle(transport);
        if (!t || !sessionToken16) return 0;
        int32_t route = 0;
        std::string ep;
        if (!t->ConnectPeerP2P(sessionToken16, peerCandidatesJson, timeoutMs, route, ep))
        {
            return 0;
        }
        if (outRoute) *outRoute = route;
        if (outEndpoint && epCap > 0)
        {
            std::strncpy(outEndpoint, ep.c_str(), static_cast<size_t>(epCap - 1));
            outEndpoint[epCap - 1] = '\0';
        }
        return 1;
    }

    int32_t OsmiumMobile_EnableRelay(
        void* transport,
        const uint8_t* sessionToken16,
        const char* label)
    {
        auto t = LookupTransportHandle(transport);
        if (!t || !sessionToken16) return 0;
        return t->EnableRelay(sessionToken16, label) ? 1 : 0;
    }

    int32_t OsmiumMobile_PushRelayBatch(
        void* transport,
        const uint8_t* batch,
        int32_t len)
    {
        auto t = LookupTransportHandle(transport);
        if (!t || !batch || len <= 0) return 0;
        t->PushRelayBatch(batch, static_cast<size_t>(len));
        return 1;
    }

    int32_t OsmiumMobile_PollRelayOutgoing(
        void* transport,
        uint8_t* outBuf,
        int32_t bufCap,
        int32_t* outIsDroppable)
    {
        auto t = LookupTransportHandle(transport);
        if (!t || !outBuf || bufCap <= 0) return 0;
        return t->PollRelayOutgoing(outBuf, bufCap, outIsDroppable);
    }

    int32_t OsmiumMobile_SetTransportKey(void* transport, const uint8_t* aesKey32)
    {
        auto t = LookupTransportHandle(transport);
        if (!t || !aesKey32) return 0;
        return t->SetSessionKey(aesKey32) ? 1 : 0;
    }

    int32_t OsmiumMobile_SetTransportEncryption(void* transport, int32_t enabled)
    {
        auto t = LookupTransportHandle(transport);
        if (!t) return 0;
        t->SetEncryptionEnabled(enabled != 0);
        return 1;
    }

    int32_t OsmiumMobile_SetTransportKcpEnabled(void* transport, int32_t enabled)
    {
        auto t = LookupTransportHandle(transport);
        if (!t) return 0;
        t->SetKcpEnabled(enabled != 0);
        return 1;
    }

    int32_t OsmiumMobile_AuthenticateClient(
        void* transport,
        const uint8_t* authTag32,
        const OsmiumMobileClientConfig* profile,
        int32_t timeoutMs,
        char* outErrorMsg,
        int32_t errorCap)
    {
        auto t = LookupTransportHandle(transport);
        if (!t || !profile) return 0;
        std::string err;
        int32_t status = t->AuthenticateClient(
            authTag32,
            profile->desiredWidth,
            profile->desiredHeight,
            profile->desiredFps,
            profile->desiredBitrateKbps,
            profile->codecPreference,
            profile->enableHdr,
            timeoutMs,
            err);
        if (status <= 0 && outErrorMsg && errorCap > 0)
        {
            std::strncpy(outErrorMsg, err.c_str(), static_cast<size_t>(errorCap - 1));
            outErrorMsg[errorCap - 1] = '\0';
        }
        return status;
    }

    void OsmiumMobile_CloseTransport(void* transport)
    {
        auto t = LookupTransportHandle(transport);
        if (!t) return;
        // Non-blocking cancel so calling CloseTransport from UI/WS callbacks never blocks on KcpPumpThread.
        t->CancelIo();
    }

    void OsmiumMobile_DestroyTransport(void* transport)
    {
        auto t = TakeTransportHandle(transport);
        if (!t) return;
        t->CancelIo();
        GetCleanupWorker().Post([t = std::move(t)]() mutable
        {
            t->Close();
            t.reset();
        });
    }

    int32_t OsmiumMobile_StartSession(
        void* transport,
        int64_t surfaceHandleId,
        const OsmiumMobileClientConfig* cfg,
        void** outSession)
    {
        auto tx = LookupTransportHandle(transport);
        if (!tx || !cfg || !outSession) return 0;
        auto ctx = std::make_shared<MobileSessionContext>();
        ctx->transport = tx;
        ctx->config = *cfg;

#if defined(OSMIUM_MOBILE_ANDROID)
        ANativeWindow* win = AcquireSurfaceById(surfaceHandleId);
        if (win)
        {
            std::lock_guard<std::mutex> sl(ctx->pendingSurfaceMutex);
            ctx->pendingWindow = win;
            ctx->hasPendingSurface = true;
        }
#else
        if (surfaceHandleId > 0)
        {
            std::lock_guard<std::mutex> sl(ctx->pendingSurfaceMutex);
            ctx->pendingSurfaceHandleId = surfaceHandleId;
            ctx->hasPendingSurface = true;
        }
#endif

        const bool isAuxOnly = (surfaceHandleId == 0 && cfg->desiredWidth == 320 && cfg->desiredHeight == 180 &&
                                cfg->desiredFps > 0 && cfg->desiredFps <= 2);
        ctx->auxOnlyMode.store(isAuxOnly, std::memory_order_release);

        ctx->audioMuted.store(cfg->enableAudio == 0 || isAuxOnly, std::memory_order_release);
        ctx->audio.SetMuted(cfg->enableAudio == 0 || isAuxOnly);
        if (isAuxOnly && ctx->transport)
        {
            // Backward compatibility for older Windows hosts without Osmium_StartHostAuxOnly:
            // pause video & audio immediately; next-2.18+ aux-only hosts simply ignore these.
            osmium::proto::ControlVideoParamsPayload vp{};
            vp.targetWidth = 320;
            vp.targetHeight = 180;
            vp.fps = 2;
            vp.bitrateKbps = 64;
            vp.enableHdr = 0;
            vp.enableYuv444 = 0;
            ctx->EnqueueOutbound(osmium::proto::AppPacketType::ControlVideoParams, &vp, sizeof(vp), false);

            osmium::proto::AudioControlPayload ac{};
            ac.muted = 1;
            ctx->EnqueueOutbound(osmium::proto::AppPacketType::AudioControl, &ac, sizeof(ac), false);
        }
        ctx->sendThread = std::thread(SendLoop, ctx.get());
        ctx->recvThread = std::thread(RecvLoop, ctx.get());
        if (!isAuxOnly)
        {
            ctx->decodeThread = std::thread(DecodeLoop, ctx.get());
        }
        *outSession = RegisterSessionHandle(ctx);
        LOGI("Mobile session started (surface=%lld, auxOnly=%d)",
             static_cast<long long>(surfaceHandleId), isAuxOnly ? 1 : 0);
        return 1;
    }

    int32_t OsmiumMobile_AttachAudioTransport(void* session, void* audioTransport)
    {
        auto ctx = LookupSessionHandle(session);
        auto at = LookupTransportHandle(audioTransport);
        if (!ctx || !at) return 0;
        std::lock_guard<std::mutex> lock(ctx->audioAttachMutex);
        if (ctx->stopFlag.load(std::memory_order_acquire)) return 0;

        auto prev = ctx->ExchangeAudioTransport(nullptr);
        if (prev && prev.get() != at.get())
        {
            prev->CancelIo();
        }
        if (ctx->audioRecvThread.joinable())
        {
            ctx->audioRecvThread.join();
        }

        at->SetKcpEnabled(false);
        ctx->ExchangeAudioTransport(at);

        osmium::proto::AudioControlPayload ctrl{};
        ctrl.muted = ctx->audioMuted.load(std::memory_order_acquire) ? 1 : 0;
        at->SendEncrypted(osmium::proto::AppPacketType::AudioControl, &ctrl, sizeof(ctrl));

        ctx->audioRecvThread = std::thread(AudioRecvLoop, ctx.get(), at);
        LOGI("Mobile independent audio transport attached (route=%d)", at->GetRoute());
        return 1;
    }

    void OsmiumMobile_SetBackgroundPaused(void* session, int32_t paused)
    {
        auto ctx = LookupSessionHandle(session);
        if (!ctx) return;
        const bool wantPause = (paused != 0);
        const bool wasPaused = ctx->backgroundPaused.exchange(wantPause, std::memory_order_acq_rel);
        if (wantPause && !wasPaused)
        {
            // Immediately release any held mouse buttons or keyboard keys before backgrounding.
            ctx->ReleaseHeldInputInternal(true, false);
        }
        else if (!wantPause && wasPaused)
        {
            // Coming back to foreground: refresh timestamps and ask for 1 fresh keyframe.
            ctx->lastRenderedMs.store(MobileTransport::NowMillis(), std::memory_order_release);
            if (!ctx->auxOnlyMode.load(std::memory_order_acquire))
            {
                ctx->RequestIdr(0);
            }
        }
    }

    void OsmiumMobile_NotifyNetworkChanged(void* session)
    {
        auto ctx = LookupSessionHandle(session);
        if (!ctx || ctx->stopFlag.load(std::memory_order_acquire)) return;
        if (ctx->transport)
        {
            ctx->transport->NotifyNetworkChanged();
        }
        if (auto at = ctx->GetAudioTransport())
        {
            at->NotifyNetworkChanged();
        }
        // Enqueue a lightweight Ping probe on the background sendThread so once RecvLoop
        // rebinds the UDP socket onto the new interface, the Windows host adopts our new
        // IP:port immediately without waiting for the 250ms heartbeat tick.
        osmium::proto::PingPongPayload ping{};
        ping.hdr.type = static_cast<uint8_t>(osmium::proto::AppPacketType::Ping);
        ping.timestampUs = MobileTransport::NowMicros();
        ctx->EnqueueOutbound(osmium::proto::AppPacketType::Ping, &ping, sizeof(ping), false);
    }

    void OsmiumMobile_StopSession(void* session)
    {
        auto ctx = TakeSessionHandle(session);
        if (!ctx) return;

        // Mark stopped BEFORE releasing held input & sending Disconnect so no new packets
        // enter sendQueue and background loops unwind immediately.
        ctx->stopFlag.store(true, std::memory_order_release);
        ctx->sessionActive.store(false, std::memory_order_release);

        // Synchronously enqueue held-input releases + final Disconnect onto transport so
        // Cloud Relay's m_RelayHighSendQueue has the Disconnect packet ready for Dart's
        // immediate _flushRelayOutgoing(), with ZERO sleep_for() or thread joins on UI thread!
        ctx->ReleaseHeldInputInternal(true, true);
        if (auto at = ctx->GetAudioTransport())
        {
            osmium::proto::AppPacketHeader disc{};
            at->SendEncrypted(osmium::proto::AppPacketType::Disconnect, &disc, sizeof(disc));
            at->CancelIo();
        }
        if (ctx->transport)
        {
            const bool isRelay = (ctx->transport->GetRoute() == static_cast<int32_t>(TransportRoute::CloudRelay));
            osmium::proto::AppPacketHeader disc{};
            ctx->transport->SendEncrypted(osmium::proto::AppPacketType::Disconnect, &disc, sizeof(disc));
            if (!isRelay)
            {
                ctx->transport->SendEncrypted(osmium::proto::AppPacketType::Disconnect, &disc, sizeof(disc));
            }
            // CancelIo wakes poll() / relay recv immediately while preserving m_RelayHighSendQueue.
            ctx->transport->CancelIo();
        }

        ctx->sendQueueCv.notify_all();
        ctx->frameQueueCv.notify_all();

        // Offload thread joins, AAudioStream_close, and AMediaCodec/VideoToolbox release to
        // the dedicated background cleanup worker so StopSession returns in <0.1ms and NEVER
        // causes UI-thread ANR or iOS Watchdog (0x8badf00d) crashes!
        GetCleanupWorker().Post([ctx = std::move(ctx)]() mutable
        {
            ctx->audio.StopMicCapture();
            {
                std::lock_guard<std::mutex> lock(ctx->audioAttachMutex);
                auto at = ctx->ExchangeAudioTransport(nullptr);
                if (at) at->CancelIo();
                if (ctx->audioRecvThread.joinable()) ctx->audioRecvThread.join();
            }
            if (ctx->sendThread.joinable()) ctx->sendThread.join();
            if (ctx->recvThread.joinable()) ctx->recvThread.join();
            if (ctx->decodeThread.joinable()) ctx->decodeThread.join();

            ctx->audio.StopAll();
            ctx->decoder.Release();
            if (ctx->transport)
            {
                ctx->transport->Close();
            }
            ctx.reset();
            LOGI("Mobile session stopped cleanly on cleanup worker");
        });
    }

    void OsmiumMobile_UpdateSurface(void* session, int64_t surfaceHandleId)
    {
        auto ctx = LookupSessionHandle(session);
        if (!ctx || ctx->stopFlag.load(std::memory_order_acquire)) return;
        bool bound = false;
#if defined(OSMIUM_MOBILE_ANDROID)
        ANativeWindow* win = AcquireSurfaceById(surfaceHandleId);
        ANativeWindow* oldPending = nullptr;
        {
            std::lock_guard<std::mutex> sl(ctx->pendingSurfaceMutex);
            oldPending = ctx->pendingWindow;
            ctx->pendingWindow = win;
            ctx->hasPendingSurface = true;
        }
        if (oldPending)
        {
            ANativeWindow_release(oldPending);
        }
        bound = (win != nullptr);
#else
        {
            std::lock_guard<std::mutex> sl(ctx->pendingSurfaceMutex);
            ctx->pendingSurfaceHandleId = surfaceHandleId;
            ctx->hasPendingSurface = true;
        }
        bound = (surfaceHandleId > 0);
#endif
        if (bound)
        {
            {
                std::lock_guard<std::mutex> lock(ctx->frameQueueMutex);
                ctx->frameQueue.clear();
                ctx->decodeGate.Reset();
            }
            ctx->resetReassembler.store(true, std::memory_order_release);
            ctx->idrRetryCount.store(0, std::memory_order_relaxed);
            ctx->lastIdrRequestMs.store(0, std::memory_order_relaxed);
            if (!ctx->auxOnlyMode.load(std::memory_order_acquire))
            {
                ctx->RequestIdr(0, false);
            }
        }
        ctx->frameQueueCv.notify_all();
    }

    int32_t OsmiumMobile_GetStats(void* session, OsmiumMobileStats* outStats)
    {
        auto ctx = LookupSessionHandle(session);
        if (!ctx || !outStats) return 0;
        std::memset(outStats, 0, sizeof(*outStats));
        outStats->fps = ctx->fps.load(std::memory_order_relaxed);
        outStats->rttMs = ctx->transport ? ctx->transport->GetRttMs() : 0;
        outStats->bitrateKbps = ctx->bitrateKbps.load(std::memory_order_relaxed);
        outStats->packetLossPercentX100 = ctx->transport ? ctx->transport->GetPacketLossPercentX100() : 0;
        outStats->decodeTimeUs = ctx->decodeTimeUs.load(std::memory_order_relaxed);
        outStats->videoWidth = ctx->decoder.GetWidth();
        outStats->videoHeight = ctx->decoder.GetHeight();
        outStats->codecId = ctx->decoder.GetCodecId();
        outStats->colorFlags = ctx->colorFlags.load(std::memory_order_relaxed);
        outStats->transportRoute = ctx->transport ? ctx->transport->GetRoute() : 0;
        outStats->receivedFrames = ctx->receivedFrames.load(std::memory_order_relaxed);
        outStats->droppedFrames = ctx->droppedFrames.load(std::memory_order_relaxed);
        outStats->firstFrameRendered = ctx->firstFrameRendered.load(std::memory_order_relaxed) ? 1 : 0;
        outStats->sessionActive = ctx->sessionActive.load(std::memory_order_relaxed) ? 1 : 0;
        {
            std::lock_guard<std::mutex> pl(ctx->pendingInputMutex);
            outStats->pendingInputCount = static_cast<uint32_t>(ctx->pendingInputs.size());
            outStats->lastInputAckAgeMs = ctx->pendingInputs.empty() ? 0 :
                static_cast<uint32_t>(MobileTransport::NowMillis() - ctx->pendingInputs.front().firstSendMs);
        }
        outStats->inputActionsSubmitted = ctx->inputActionsSubmitted.load(std::memory_order_relaxed);
        outStats->inputActionsAcked = ctx->inputActionsAcked.load(std::memory_order_relaxed);
        outStats->surfaceBufferWidth = ctx->decoder.GetSurfaceBufferWidth();
        outStats->surfaceBufferHeight = ctx->decoder.GetSurfaceBufferHeight();
        outStats->cropLeft = ctx->decoder.GetCropLeft();
        outStats->cropTop = ctx->decoder.GetCropTop();
        outStats->cropWidth = ctx->decoder.GetCropWidth();
        outStats->cropHeight = ctx->decoder.GetCropHeight();
        return 1;
    }

    int32_t OsmiumMobile_PollEvent(
        void* session,
        OsmiumMobileEvent* outEvent,
        uint8_t* outPayloadBuf,
        int32_t payloadCap)
    {
        auto ctx = LookupSessionHandle(session);
        if (!ctx || !outEvent) return 0;
        std::lock_guard<std::mutex> lock(ctx->eventMutex);
        if (ctx->eventQueue.empty()) return 0;

        const auto& front = ctx->eventQueue.front();
        int32_t len = static_cast<int32_t>(front.payload.size());
        outEvent->type = front.type;
        outEvent->flags = front.flags;
        outEvent->payloadLen = len;
        if (len > payloadCap)
        {
            return -1;
        }
        if (len > 0 && outPayloadBuf)
        {
            std::memcpy(outPayloadBuf, front.payload.data(), static_cast<size_t>(len));
        }
        ctx->eventQueue.pop_front();
        return 1;
    }

    void OsmiumMobile_SendMouseMove(void* session, int32_t isAbsolute, float xOrDx, float yOrDy)
    {
        auto ctx = LookupSessionHandle(session);
        if (!ctx || ctx->stopFlag.load(std::memory_order_acquire)) return;
        const bool reliableAbs = (isAbsolute == 2);
        const bool absMode = (isAbsolute != 0);
        if (absMode)
        {
            ctx->lastAbsMouseX.store(xOrDx, std::memory_order_relaxed);
            ctx->lastAbsMouseY.store(yOrDy, std::memory_order_relaxed);
            ctx->hasLastAbsMouse.store(true, std::memory_order_relaxed);
            ctx->lastAbsMouseReliableSent.store(reliableAbs, std::memory_order_relaxed);
        }
        else
        {
            ctx->hasLastAbsMouse.store(false, std::memory_order_relaxed);
            ctx->lastAbsMouseReliableSent.store(false, std::memory_order_relaxed);
        }
        osmium::proto::InputMouseMovePayload pkt{};
        pkt.isAbsolute = absMode ? 1 : 0;
        pkt.xOrDeltaX = xOrDx;
        pkt.yOrDeltaY = yOrDy;
        ctx->EnqueueOutbound(
            osmium::proto::AppPacketType::InputMouseMove,
            &pkt,
            sizeof(pkt),
            reliableAbs,
            !reliableAbs);
    }

    void OsmiumMobile_SendMouseButton(void* session, uint8_t button, int32_t isDown)
    {
        auto ctx = LookupSessionHandle(session);
        if (!ctx || ctx->stopFlag.load(std::memory_order_acquire)) return;
        std::vector<OutboundPacket> batch;
        batch.reserve(2);
        {
            std::lock_guard<std::mutex> il(ctx->inputStateMutex);
            if (button >= 1 && button <= 8)
            {
                const uint8_t bit = static_cast<uint8_t>(1U << (button - 1));
                if (isDown)
                {
                    if ((ctx->heldMouseButtons & bit) != 0) return;
                    ctx->heldMouseButtons |= bit;
                }
                else
                {
                    if ((ctx->heldMouseButtons & bit) == 0) return;
                    ctx->heldMouseButtons &= static_cast<uint8_t>(~bit);
                    ctx->ScheduleInputSyncBurstLocked();
                }
            }
            if (ctx->hasLastAbsMouse.load(std::memory_order_relaxed) &&
                (isDown || !ctx->lastAbsMouseReliableSent.load(std::memory_order_relaxed)))
            {
                // Send pre-click and pre-drag-release absolute position reliably over KCP control
                // channel right ahead of InputMouseButton so taps and drag drops always land on
                // exact cursor coordinates under UDP loss or reordering.
                osmium::proto::InputMouseMovePayload mv{};
                mv.isAbsolute = 1;
                mv.xOrDeltaX = ctx->lastAbsMouseX.load(std::memory_order_relaxed);
                mv.yOrDeltaY = ctx->lastAbsMouseY.load(std::memory_order_relaxed);
                OutboundPacket obMv;
                obMv.type = osmium::proto::AppPacketType::InputMouseMove;
                obMv.payload.assign(reinterpret_cast<const uint8_t*>(&mv),
                                    reinterpret_cast<const uint8_t*>(&mv) + sizeof(mv));
                obMv.mustExecute = true;
                batch.push_back(std::move(obMv));
                ctx->lastAbsMouseReliableSent.store(true, std::memory_order_relaxed);
            }
            osmium::proto::InputMouseButtonPayload pkt{};
            pkt.button = button;
            pkt.isDown = isDown ? 1 : 0;
            OutboundPacket obBtn;
            obBtn.type = osmium::proto::AppPacketType::InputMouseButton;
            obBtn.payload.assign(reinterpret_cast<const uint8_t*>(&pkt),
                                 reinterpret_cast<const uint8_t*>(&pkt) + sizeof(pkt));
            obBtn.mustExecute = true;
            batch.push_back(std::move(obBtn));
        }
        ctx->EnqueueOutboundBatch(std::move(batch));
    }

    void OsmiumMobile_SendMouseWheel(void* session, int16_t dx, int16_t dy)
    {
        auto ctx = LookupSessionHandle(session);
        if (!ctx || ctx->stopFlag.load(std::memory_order_acquire)) return;
        std::vector<OutboundPacket> batch;
        batch.reserve(2);
        {
            std::lock_guard<std::mutex> il(ctx->inputStateMutex);
            if (ctx->hasLastAbsMouse.load(std::memory_order_relaxed) &&
                !ctx->lastAbsMouseReliableSent.load(std::memory_order_relaxed))
            {
                // Ensure host cursor is reliably positioned under the finger before the first
                // wheel tick of a scroll gesture (raw-UDP move could otherwise trail KCP wheel).
                osmium::proto::InputMouseMovePayload mv{};
                mv.isAbsolute = 1;
                mv.xOrDeltaX = ctx->lastAbsMouseX.load(std::memory_order_relaxed);
                mv.yOrDeltaY = ctx->lastAbsMouseY.load(std::memory_order_relaxed);
                OutboundPacket obMv;
                obMv.type = osmium::proto::AppPacketType::InputMouseMove;
                obMv.payload.assign(reinterpret_cast<const uint8_t*>(&mv),
                                    reinterpret_cast<const uint8_t*>(&mv) + sizeof(mv));
                obMv.mustExecute = true;
                batch.push_back(std::move(obMv));
                ctx->lastAbsMouseReliableSent.store(true, std::memory_order_relaxed);
            }
            osmium::proto::InputMouseWheelPayload pkt{};
            pkt.deltaX = dx;
            pkt.deltaY = dy;
            OutboundPacket obWh;
            obWh.type = osmium::proto::AppPacketType::InputMouseWheel;
            obWh.payload.assign(reinterpret_cast<const uint8_t*>(&pkt),
                                reinterpret_cast<const uint8_t*>(&pkt) + sizeof(pkt));
            obWh.mustExecute = true;
            batch.push_back(std::move(obWh));
        }
        ctx->EnqueueOutboundBatch(std::move(batch));
    }

    void OsmiumMobile_SendKey(void* session, uint16_t vk, uint16_t scan, int32_t isDown, int32_t isExtended)
    {
        auto ctx = LookupSessionHandle(session);
        if (!ctx || ctx->stopFlag.load(std::memory_order_acquire)) return;
        osmium::proto::InputKeyPayload pkt{};
        pkt.vkCode = vk;
        pkt.scanCode = scan;
        pkt.isDown = isDown ? 1 : 0;
        pkt.isExtended = isExtended ? 1 : 0;
        {
            std::lock_guard<std::mutex> il(ctx->inputStateMutex);
            if (vk < 256)
            {
                uint8_t& byte = ctx->heldKeys[vk >> 3];
                const uint8_t bit = static_cast<uint8_t>(1U << (vk & 7));
                if (isDown)
                {
                    byte |= bit;
                    ctx->heldKeyScan[vk] = scan;
                    ctx->heldKeyExt[vk] = pkt.isExtended;
                }
                else
                {
                    if ((byte & bit) == 0) return;
                    byte &= static_cast<uint8_t>(~bit);
                    ctx->ScheduleInputSyncBurstLocked();
                }
            }
        }
        ctx->EnqueueOutbound(osmium::proto::AppPacketType::InputKey, &pkt, sizeof(pkt), true);
    }

    void OsmiumMobile_ReleaseHeldInput(void* session, int32_t includeKeys)
    {
        auto ctx = LookupSessionHandle(session);
        if (!ctx) return;
        ctx->ReleaseHeldInputInternal(includeKeys != 0, false);
    }

    void OsmiumMobile_SendUnicodeText(void* session, const char* utf8Text, int32_t len)
    {
        auto ctx = LookupSessionHandle(session);
        if (!ctx || !utf8Text || len <= 0) return;
        if (!ctx->transport || ctx->stopFlag.load(std::memory_order_acquire)) return;

        // Chunk on UTF-8 codepoint boundaries (<= 900 bytes) matching Windows client
        // so long dictations/pastes never exceed UDP/recv buffer limits.
        constexpr size_t kMaxChunkBytes = 900;
        const size_t total = static_cast<size_t>(len);
        size_t offset = 0;
        while (offset < total)
        {
            size_t take = std::min<size_t>(kMaxChunkBytes, total - offset);
            if (offset + take < total)
            {
                while (take > 1 && (static_cast<uint8_t>(utf8Text[offset + take]) & 0xC0U) == 0x80U)
                {
                    --take;
                }
            }
            std::vector<uint8_t> buf(sizeof(osmium::proto::AppPacketHeader) + take, 0);
            std::memcpy(buf.data() + sizeof(osmium::proto::AppPacketHeader), utf8Text + offset, take);
            ctx->SendMustExecuteAction(osmium::proto::AppPacketType::InputUnicodeText, buf.data(), buf.size());
            offset += take;
        }
    }

    void OsmiumMobile_SendGamepad(void* session, const OsmiumMobileGamepadState* state)
    {
        auto ctx = LookupSessionHandle(session);
        if (!ctx || !state || ctx->stopFlag.load(std::memory_order_acquire)) return;
        osmium::proto::InputGamepadPayload pkt{};
        pkt.controllerIndex = state->controllerIndex;
        pkt.connected = state->connected;
        pkt.buttonsMask = state->buttonsMask;
        pkt.leftTrigger = state->leftTrigger;
        pkt.rightTrigger = state->rightTrigger;
        pkt.leftThumbX = state->leftThumbX;
        pkt.leftThumbY = state->leftThumbY;
        pkt.rightThumbX = state->rightThumbX;
        pkt.rightThumbY = state->rightThumbY;
        ctx->EnqueueOutbound(osmium::proto::AppPacketType::InputGamepad, &pkt, sizeof(pkt), false, true);
    }

    void OsmiumMobile_SendTouch(void* session, uint16_t seq, const uint8_t* contacts, int32_t count)
    {
        auto ctx = LookupSessionHandle(session);
        if (!ctx || count < 0 || (count > 0 && !contacts) || ctx->stopFlag.load(std::memory_order_acquire)) return;
        osmium::proto::InputTouchPayload pkt{};
        pkt.count = static_cast<uint8_t>(std::min<int32_t>(count, osmium::proto::kMaxTouchContacts));
        pkt.seq = seq;
        if (pkt.count > 0)
        {
            std::memcpy(pkt.contacts, contacts, pkt.count * sizeof(osmium::proto::InputTouchContact));
        }
        const size_t len = osmium::proto::kInputTouchHeaderSize + pkt.count * sizeof(osmium::proto::InputTouchContact);

        bool edge = pkt.count == 0;
        for (uint8_t i = 0; i < pkt.count && !edge; ++i)
        {
            edge = pkt.contacts[i].phase != static_cast<uint8_t>(osmium::proto::TouchPhase::Move);
        }
        ctx->EnqueueOutbound(
            osmium::proto::AppPacketType::InputTouch,
            &pkt,
            len,
            false,
            !edge,
            edge);
    }

    void OsmiumMobile_SwitchDisplay(void* session, int32_t displayIndex)
    {
        auto ctx = LookupSessionHandle(session);
        if (!ctx) return;
        osmium::proto::ControlSwitchDisplayPayload pkt{};
        pkt.displayIndex = displayIndex;
        ctx->SendMustExecuteAction(osmium::proto::AppPacketType::ControlSwitchDisplay, &pkt, sizeof(pkt));
    }

    void OsmiumMobile_ConfigureVirtualDisplay(
        void* session,
        int32_t enabled,
        int32_t makePrimary,
        int32_t width,
        int32_t height,
        int32_t refreshRate,
        int32_t dpiScalePercent,
        int32_t orientation)
    {
        auto ctx = LookupSessionHandle(session);
        if (!ctx) return;
        osmium::proto::ControlVirtualDisplayPayload pkt{};
        // Preserve packed topology bits matching Windows client & Host OsmiumEngine:
        // bit 0 = makePrimary (1=primary, 0=secondary extended display)
        // bits 1..2 = projectionMode (0=VirtualOnly, 1=Clone/Mirror, 2=Extend)
        // => 1: VirtualOnly, 3: Mirror, 5: ExtendPrimary, 4: ExtendedSecondScreen
        const uint8_t packedFlags = static_cast<uint8_t>(makePrimary & 0x07);
        pkt.enabled = enabled ? 1 : 0;
        pkt.makePrimary = packedFlags;
        pkt.isolateInput = (enabled && ((packedFlags & 0x01) != 0)) ? 1 : 0;
        pkt.orientation = static_cast<uint8_t>(std::clamp<int32_t>(orientation, 0, 3));
        pkt.width = width > 0 ? width : 1920;
        pkt.height = height > 0 ? height : 1080;
        pkt.refreshRate = refreshRate > 0 ? refreshRate : 60;
        pkt.dpiScalePercent = dpiScalePercent > 0 ? dpiScalePercent : 100;
        ctx->SendMustExecuteAction(osmium::proto::AppPacketType::ControlVirtualDisplay, &pkt, sizeof(pkt));
    }

    void OsmiumMobile_UpdateVideoParams(
        void* session,
        int32_t w,
        int32_t h,
        int32_t fps,
        int32_t bitrateKbps,
        int32_t hdr,
        int32_t yuv444)
    {
        auto ctx = LookupSessionHandle(session);
        if (!ctx) return;
        osmium::proto::ControlVideoParamsPayload pkt{};
        pkt.targetWidth = w;
        pkt.targetHeight = h;
        pkt.fps = fps;
        pkt.bitrateKbps = bitrateKbps;
        pkt.enableHdr = hdr;
        pkt.enableYuv444 = yuv444;
        ctx->SendMustExecuteAction(osmium::proto::AppPacketType::ControlVideoParams, &pkt, sizeof(pkt));
    }

    void OsmiumMobile_SetMouseMode(void* session, int32_t mouseMode, int32_t hideHostCursor)
    {
        auto ctx = LookupSessionHandle(session);
        if (!ctx) return;
        if (mouseMode == 1)
        {
            ctx->hasLastAbsMouse.store(false, std::memory_order_relaxed);
        }
        osmium::proto::ControlMouseModePayload pkt{};
        pkt.mouseMode = mouseMode;
        pkt.hideHostCursor = hideHostCursor;
        ctx->SendMustExecuteAction(osmium::proto::AppPacketType::ControlMouseMode, &pkt, sizeof(pkt));
    }

    void OsmiumMobile_SetTextFocusTracking(void* session, int32_t enabled)
    {
        auto ctx = LookupSessionHandle(session);
        if (!ctx) return;
        osmium::proto::ControlTextFocusPayload pkt{};
        pkt.enabled = enabled;
        ctx->SendMustExecuteAction(osmium::proto::AppPacketType::ControlTextFocus, &pkt, sizeof(pkt));
    }

    void OsmiumMobile_SetAudioMute(void* session, int32_t muted)
    {
        auto ctx = LookupSessionHandle(session);
        if (!ctx) return;
        const bool isMuted = (muted != 0);
        ctx->audioMuted.store(isMuted, std::memory_order_release);
        ctx->audio.SetMuted(isMuted);

        osmium::proto::AudioControlPayload ctrl{};
        ctrl.muted = isMuted ? 1 : 0;
        if (auto audioTx = ctx->GetAudioTransport())
        {
            if (audioTx->IsConnected())
            {
                audioTx->SendEncrypted(osmium::proto::AppPacketType::AudioControl, &ctrl, sizeof(ctrl));
            }
        }
        // Also enqueue reliably over main KCP control channel so mute/unmute never desyncs on UDP loss
        ctx->EnqueueOutbound(osmium::proto::AppPacketType::AudioControl, &ctrl, sizeof(ctrl), false);
    }

    void OsmiumMobile_SetVirtualAudio(void* session, int32_t virtualSpeaker, int32_t virtualMic)
    {
        auto ctx = LookupSessionHandle(session);
        if (!ctx) return;
        osmium::proto::ControlVirtualAudioPayload pkt{};
        pkt.virtualSpeakerEnabled = virtualSpeaker;
        pkt.virtualMicEnabled = virtualMic;
        ctx->SendMustExecuteAction(osmium::proto::AppPacketType::ControlVirtualAudio, &pkt, sizeof(pkt));
    }

    int32_t OsmiumMobile_SetMicCaptureEnabled(void* session, int32_t enabled)
    {
        auto ctx = LookupSessionHandle(session);
        if (!ctx) return 0;
        if (enabled)
        {
            std::weak_ptr<MobileSessionContext> weakCtx = ctx;
            auto loggedFirstMicSend = std::make_shared<std::atomic<bool>>(false);
            auto prevMicOpus = std::make_shared<std::vector<uint8_t>>();
            auto isFirstMicFrame = std::make_shared<bool>(true);
            bool started = ctx->audio.StartMicCapture(
                [weakCtx, loggedFirstMicSend, prevMicOpus, isFirstMicFrame](
                    const uint8_t* opusData, uint16_t payloadBytes,
                    uint16_t sampleRate, uint8_t channels, uint16_t sampleCount)
                {
                    auto c = weakCtx.lock();
                    if (!c || c->stopFlag.load(std::memory_order_acquire) || !opusData || payloadBytes == 0) return;
                    auto audioTx = c->GetAudioTransport();
                    const bool firstFrame = *isFirstMicFrame;
                    *isFirstMicFrame = false;

                    const size_t redBytes = (!firstFrame && !prevMicOpus->empty() &&
                                             (static_cast<size_t>(payloadBytes) + prevMicOpus->size()) <= 1320)
                                                ? prevMicOpus->size()
                                                : 0;
                    std::vector<uint8_t> buf(sizeof(osmium::proto::AudioFrameHeader) + payloadBytes + redBytes);
                    auto* hdr = reinterpret_cast<osmium::proto::AudioFrameHeader*>(buf.data());
                    std::memset(hdr, 0, sizeof(*hdr));
                    if (firstFrame) hdr->hdr.flags |= osmium::proto::kAudioFlagStreamStart;
                    if (redBytes > 0) hdr->hdr.flags |= osmium::proto::kAudioFlagHasPrevRedundant;
                    hdr->sequence = c->micSeqCounter.fetch_add(1, std::memory_order_relaxed);
                    hdr->captureTimeUs = MobileTransport::NowMicros();
                    hdr->sampleRate = sampleRate;
                    hdr->channels = channels;
                    hdr->sampleCount = sampleCount;
                    hdr->payloadBytes = payloadBytes;
                    hdr->redundantBytes = static_cast<uint16_t>(redBytes);
                    std::memcpy(buf.data() + sizeof(osmium::proto::AudioFrameHeader), opusData, payloadBytes);
                    if (redBytes > 0)
                    {
                        std::memcpy(buf.data() + sizeof(osmium::proto::AudioFrameHeader) + payloadBytes,
                                    prevMicOpus->data(), redBytes);
                    }
                    prevMicOpus->assign(opusData, opusData + payloadBytes);

                    bool sent = false;
                    const char* via = "none";
                    if (audioTx && audioTx->IsConnected())
                    {
                        sent = audioTx->SendEncrypted(
                            osmium::proto::AppPacketType::ClientMicAudioFrame, buf.data(), buf.size());
                        via = "audio";
                    }
                    if (!sent && c->transport && c->transport->IsConnected())
                    {
                        sent = c->transport->SendEncrypted(
                            osmium::proto::AppPacketType::ClientMicAudioFrame, buf.data(), buf.size());
                        via = "main";
                    }
                    if (sent && !loggedFirstMicSend->exchange(true, std::memory_order_relaxed))
                    {
                        LOGI("Mobile sent first ClientMicAudioFrame via %s transport (seq=%u, %uHz, %uch, %uB, red=%zuB)",
                             via, hdr->sequence, sampleRate, channels, payloadBytes, redBytes);
                    }
                });
            return started ? 1 : 0;
        }
        else
        {
            ctx->audio.StopMicCapture();
            return 1;
        }
    }

    void OsmiumMobile_SendSystemAction(void* session, int32_t action)
    {
        auto ctx = LookupSessionHandle(session);
        if (!ctx) return;
        osmium::proto::ControlSystemActionPayload pkt{};
        pkt.action = action;
        ctx->SendMustExecuteAction(osmium::proto::AppPacketType::ControlSystemAction, &pkt, sizeof(pkt));
    }

    void OsmiumMobile_RequestIdr(void* session)
    {
        auto ctx = LookupSessionHandle(session);
        if (!ctx) return;
        // Schedule non-blocking full recovery on DecodeLoop so manual refresh never blocks UI thread.
        ctx->ScheduleVideoPipelineRecovery(true);
    }

    int32_t OsmiumMobile_SendAuxData(void* session, const uint8_t* data, int32_t len)
    {
        auto ctx = LookupSessionHandle(session);
        if (!ctx || !ctx->transport || ctx->stopFlag.load(std::memory_order_acquire) ||
            !data || len <= 0 || static_cast<size_t>(len) > osmium::proto::kMaxAuxDataPayload)
        {
            return 0;
        }
        std::vector<uint8_t> buf(sizeof(osmium::proto::AppPacketHeader) + static_cast<size_t>(len), 0);
        std::memcpy(buf.data() + sizeof(osmium::proto::AppPacketHeader), data, static_cast<size_t>(len));
        return ctx->transport->SendEncrypted(osmium::proto::AppPacketType::AuxData, buf.data(), buf.size()) ? 1 : 0;
    }

    // -------------------------------------------------------------------------
    // Android Host Mode (PC -> Phone / Phone -> Phone)
    // -------------------------------------------------------------------------

    struct MobileHostEventItem
    {
        int32_t type = 0;
        int32_t flags = 0;
        std::vector<uint8_t> payload;
    };

    struct MobileHostContext
    {
        std::shared_ptr<MobileTransport> transport;
        uint8_t expectedAuthTag[32]{};
        std::atomic<int32_t> width{720};
        std::atomic<int32_t> height{1600};
        std::atomic<int32_t> fps{30};
        std::atomic<bool> stopFlag{false};
        std::atomic<bool> authenticated{false};
        std::atomic<uint32_t> frameIdCounter{1};
        std::atomic<uint64_t> lastIdrReqMs{0};

        std::mutex spsMutex;
        std::vector<uint8_t> spsPpsCache;

        std::mutex eventMutex;
        std::deque<MobileHostEventItem> eventQueue;

        uint16_t seenSeqs[64]{};
        size_t seenSeqCursor = 0;

        std::thread recvThread;

        void PushEvent(int32_t type, const void* data = nullptr, size_t len = 0, int32_t flags = 0)
        {
            std::lock_guard<std::mutex> lock(eventMutex);
            if (eventQueue.size() > 512) eventQueue.pop_front();
            MobileHostEventItem ev;
            ev.type = type;
            ev.flags = flags;
            if (data && len > 0)
            {
                const auto* b = static_cast<const uint8_t*>(data);
                ev.payload.assign(b, b + len);
            }
            eventQueue.push_back(std::move(ev));
        }

        void PushEventStr(int32_t type, const std::string& s)
        {
            PushEvent(type, s.data(), s.size());
        }

        bool IsDuplicateActionSeq(uint16_t seq)
        {
            if (seq == 0) return false;
            for (uint16_t s : seenSeqs)
            {
                if (s == seq) return true;
            }
            seenSeqs[seenSeqCursor] = seq;
            seenSeqCursor = (seenSeqCursor + 1) % 64;
            return false;
        }

        void SendControlFeedback(uint16_t actionSeq)
        {
            if (actionSeq == 0 || !transport || !transport->IsConnected()) return;
            osmium::proto::ControlFeedbackPayload fb{};
            fb.actionSeq = actionSeq;
            fb.status = 1;
            transport->SendEncrypted(osmium::proto::AppPacketType::ControlFeedback, &fb, sizeof(fb));
        }

        void SendHostStatus()
        {
            if (!transport || !transport->IsConnected()) return;
            const int32_t w = width.load(std::memory_order_relaxed);
            const int32_t h = height.load(std::memory_order_relaxed);
            const int32_t f = fps.load(std::memory_order_relaxed);
            char json[512];
            int n = std::snprintf(
                json, sizeof(json),
                "{\"activeDisplayIndex\":0,\"nativeWidth\":%d,\"nativeHeight\":%d,"
                "\"streamWidth\":%d,\"streamHeight\":%d,\"fps\":%d,\"bitrateKbps\":4000,"
                "\"touchInput\":true,\"displays\":[{\"index\":0,\"width\":%d,\"height\":%d,"
                "\"refreshRate\":%d,\"isPrimary\":true,\"name\":\"Android Screen\",\"deviceName\":\"ANDROID0\"}]}",
                w, h, w, h, f, w, h, f);
            if (n <= 0) return;
            std::vector<uint8_t> pkt(sizeof(osmium::proto::AppPacketHeader) + static_cast<size_t>(n), 0);
            std::memcpy(pkt.data() + sizeof(osmium::proto::AppPacketHeader), json, static_cast<size_t>(n));
            transport->SendEncrypted(osmium::proto::AppPacketType::HostStatusJson, pkt.data(), pkt.size());
        }

        static std::string EscapeJson(const char* s, size_t len)
        {
            std::string out;
            out.reserve(len + 8);
            for (size_t i = 0; i < len; ++i)
            {
                unsigned char c = static_cast<unsigned char>(s[i]);
                if (c == '"' || c == '\\') { out.push_back('\\'); out.push_back(static_cast<char>(c)); }
                else if (c == '\n') out += "\\n";
                else if (c == '\r') out += "\\r";
                else if (c == '\t') out += "\\t";
                else if (c >= 0x20) out.push_back(static_cast<char>(c));
            }
            return out;
        }

        static bool ContainsSpsNal(const uint8_t* data, size_t len)
        {
            for (size_t i = 0; i + 4 < len; ++i)
            {
                if (data[i] == 0 && data[i + 1] == 0)
                {
                    if (data[i + 2] == 1 && i + 3 < len && (data[i + 3] & 0x1F) == 7) return true;
                    if (data[i + 2] == 0 && data[i + 3] == 1 && i + 4 < len && (data[i + 4] & 0x1F) == 7) return true;
                }
            }
            return false;
        }

        bool SendH264Frame(const uint8_t* data, size_t len, int32_t w, int32_t h, int32_t flags, uint64_t ptsUs)
        {
            if (stopFlag.load(std::memory_order_acquire) || !transport || !transport->IsConnected() || !data || len == 0)
                return false;

            if (w > 0 && h > 0)
            {
                width.store(w, std::memory_order_relaxed);
                height.store(h, std::memory_order_relaxed);
            }

            if (flags == 2)
            {
                std::lock_guard<std::mutex> lock(spsMutex);
                spsPpsCache.assign(data, data + len);
                return true;
            }

            if (!authenticated.load(std::memory_order_acquire)) return false;

            const bool isKey = (flags == 1);
            std::vector<uint8_t> combined;
            const uint8_t* payloadPtr = data;
            size_t payloadLen = len;

            if (isKey && !ContainsSpsNal(data, len))
            {
                std::lock_guard<std::mutex> lock(spsMutex);
                if (!spsPpsCache.empty())
                {
                    combined.reserve(spsPpsCache.size() + len);
                    combined.insert(combined.end(), spsPpsCache.begin(), spsPpsCache.end());
                    combined.insert(combined.end(), data, data + len);
                    payloadPtr = combined.data();
                    payloadLen = combined.size();
                }
            }

            size_t maxChunk = 1152;
            if (transport->IsRelayMode()) maxChunk = 16384;
            else if (transport->GetRoute() == static_cast<int32_t>(TransportRoute::Tailscale)) maxChunk = 1024;
            else if (transport->GetRoute() == static_cast<int32_t>(TransportRoute::LanIPv4)) maxChunk = 1380;

            const uint32_t totalChunks = static_cast<uint32_t>((payloadLen + maxChunk - 1) / maxChunk);
            if (totalChunks == 0 || totalChunks > 65535) return false;
            const uint32_t frameId = frameIdCounter.fetch_add(1, std::memory_order_relaxed);
            const uint64_t capUs = ptsUs > 0 ? ptsUs : MobileTransport::NowMicros();
            const int copies = (isKey && !transport->IsRelayMode()) ? 2 : 1;

            std::vector<uint8_t> pkt(sizeof(osmium::proto::VideoChunkHeader) + maxChunk);
            for (int copy = 0; copy < copies; ++copy)
            {
                for (uint32_t ci = 0; ci < totalChunks; ++ci)
                {
                    const size_t off = static_cast<size_t>(ci) * maxChunk;
                    const size_t sliceLen = std::min(maxChunk, payloadLen - off);
                    const size_t pktSize = sizeof(osmium::proto::VideoChunkHeader) + sliceLen;
                    auto* hdr = reinterpret_cast<osmium::proto::VideoChunkHeader*>(pkt.data());
                    std::memset(hdr, 0, sizeof(*hdr));
                    hdr->frameId = frameId;
                    hdr->chunkIndex = static_cast<uint16_t>(ci);
                    hdr->totalChunks = static_cast<uint16_t>(totalChunks);
                    hdr->codecId = static_cast<uint8_t>(osmium::proto::VideoCodecId::H264);
                    hdr->isKeyFrame = isKey ? 1 : 0;
                    hdr->width = static_cast<uint16_t>(width.load(std::memory_order_relaxed));
                    hdr->height = static_cast<uint16_t>(height.load(std::memory_order_relaxed));
                    hdr->colorFlags = 0;
                    hdr->captureTimeUs = capUs;
                    std::memcpy(pkt.data() + sizeof(osmium::proto::VideoChunkHeader), payloadPtr + off, sliceLen);
                    transport->SendEncrypted(osmium::proto::AppPacketType::VideoChunk, pkt.data(), pktSize);
                }
            }
            return true;
        }

        void RecvLoop()
        {
            uint64_t lastRxMs = MobileTransport::NowMillis();
            uint64_t lastStatusMs = 0;
            std::vector<uint8_t> plain;

            while (!stopFlag.load(std::memory_order_acquire) && transport && transport->IsConnected())
            {
                const uint64_t nowMs = MobileTransport::NowMillis();
                if (authenticated.load(std::memory_order_acquire) && nowMs - lastStatusMs >= 2000ULL)
                {
                    lastStatusMs = nowMs;
                    SendHostStatus();
                }

                int rc = transport->ReceiveEncrypted(plain, 25);
                if (rc < 0)
                {
                    PushEventStr(4, "连接已断开");
                    break;
                }
                if (rc == 0)
                {
                    const uint64_t curMs = MobileTransport::NowMillis();
                    const uint64_t authRxMs = transport->GetLastAuthRxMs();
                    const uint64_t effectiveRxMs =
                        (authRxMs > lastRxMs && authRxMs <= curMs) ? authRxMs : lastRxMs;
                    const uint64_t timeoutMs =
                        (transport->GetRoute() == static_cast<int32_t>(TransportRoute::CloudRelay))
                            ? 18000ULL
                            : 12000ULL;
                    if (curMs >= effectiveRxMs && curMs - effectiveRxMs > timeoutMs)
                    {
                        PushEventStr(4, "主控端连接超时");
                        break;
                    }
                    continue;
                }
                if (plain.size() < sizeof(osmium::proto::AppPacketHeader)) continue;
                lastRxMs = MobileTransport::NowMillis();

                const auto* hdr = reinterpret_cast<const osmium::proto::AppPacketHeader*>(plain.data());
                const auto type = static_cast<osmium::proto::AppPacketType>(hdr->type);

                if (type == osmium::proto::AppPacketType::AuthRequest &&
                    plain.size() >= sizeof(osmium::proto::AuthRequestPayload))
                {
                    const auto* req = reinterpret_cast<const osmium::proto::AuthRequestPayload*>(plain.data());
                    uint8_t diff = 0;
                    for (int i = 0; i < 32; ++i) diff |= (req->authTag[i] ^ expectedAuthTag[i]);

                    osmium::proto::AuthResponsePayload resp{};
                    resp.accepted = (diff == 0) ? 1 : 0;
                    resp.errorCode = (diff == 0) ? 0 : 1;
                    std::snprintf(resp.message, sizeof(resp.message), "%s",
                                  diff == 0 ? "Authenticated" : "Invalid auth tag");
                    transport->SendEncrypted(osmium::proto::AppPacketType::AuthResponse, &resp, sizeof(resp));
                    if (!transport->IsRelayMode())
                    {
                        std::this_thread::sleep_for(std::chrono::milliseconds(2));
                        transport->SendEncrypted(osmium::proto::AppPacketType::AuthResponse, &resp, sizeof(resp));
                    }
                    if (diff == 0)
                    {
                        bool firstAuth = !authenticated.exchange(true, std::memory_order_acq_rel);
                        if (firstAuth)
                        {
                            SendHostStatus();
                            lastStatusMs = MobileTransport::NowMillis();
                            PushEvent(10); // HostAuthenticated
                            PushEvent(11); // Request initial IDR immediately
                        }
                    }
                    else
                    {
                        PushEventStr(4, "安全凭证校验失败");
                        break;
                    }
                    continue;
                }

                if (type == osmium::proto::AppPacketType::Ping &&
                    plain.size() >= sizeof(osmium::proto::PingPongPayload))
                {
                    osmium::proto::PingPongPayload pong{};
                    std::memcpy(&pong, plain.data(), sizeof(pong));
                    pong.hdr.flags = 0;
                    pong.hdr.reserved = 0;
                    pong.hostTimeUs = MobileTransport::NowMicros();
                    transport->SendEncrypted(osmium::proto::AppPacketType::Pong, &pong, sizeof(pong));
                    continue;
                }

                if (type == osmium::proto::AppPacketType::Disconnect)
                {
                    PushEventStr(4, "对方已断开连接");
                    break;
                }

                if (!authenticated.load(std::memory_order_acquire)) continue;

                if (type == osmium::proto::AppPacketType::VideoIdrRequest)
                {
                    uint64_t tNow = MobileTransport::NowMillis();
                    if (tNow - lastIdrReqMs.load(std::memory_order_relaxed) >= 250ULL)
                    {
                        lastIdrReqMs.store(tNow, std::memory_order_relaxed);
                        PushEvent(11);
                    }
                    continue;
                }

                // Reliable input feedback & deduplication
                const bool hasSeq = (hdr->flags & osmium::proto::kAppFlagHasActionSeq) != 0 && hdr->reserved != 0;
                if (hasSeq)
                {
                    SendControlFeedback(hdr->reserved);
                    if (IsDuplicateActionSeq(hdr->reserved)) continue;
                }

                char jbuf[512];
                if (type == osmium::proto::AppPacketType::InputMouseMove &&
                    plain.size() >= sizeof(osmium::proto::InputMouseMovePayload))
                {
                    const auto* p = reinterpret_cast<const osmium::proto::InputMouseMovePayload*>(plain.data());
                    int n = std::snprintf(jbuf, sizeof(jbuf),
                                          "{\"k\":\"mm\",\"a\":%u,\"x\":%.5f,\"y\":%.5f}",
                                          p->isAbsolute, p->xOrDeltaX, p->yOrDeltaY);
                    if (n > 0) PushEvent(12, jbuf, static_cast<size_t>(n));
                }
                else if (type == osmium::proto::AppPacketType::InputMouseButton &&
                         plain.size() >= sizeof(osmium::proto::InputMouseButtonPayload))
                {
                    const auto* p = reinterpret_cast<const osmium::proto::InputMouseButtonPayload*>(plain.data());
                    int n = std::snprintf(jbuf, sizeof(jbuf),
                                          "{\"k\":\"mb\",\"b\":%u,\"d\":%u}", p->button, p->isDown);
                    if (n > 0) PushEvent(12, jbuf, static_cast<size_t>(n));
                }
                else if (type == osmium::proto::AppPacketType::InputMouseWheel &&
                         plain.size() >= sizeof(osmium::proto::InputMouseWheelPayload))
                {
                    const auto* p = reinterpret_cast<const osmium::proto::InputMouseWheelPayload*>(plain.data());
                    int n = std::snprintf(jbuf, sizeof(jbuf),
                                          "{\"k\":\"mw\",\"dx\":%d,\"dy\":%d}",
                                          static_cast<int>(p->deltaX), static_cast<int>(p->deltaY));
                    if (n > 0) PushEvent(12, jbuf, static_cast<size_t>(n));
                }
                else if (type == osmium::proto::AppPacketType::InputTouch &&
                         plain.size() >= osmium::proto::kInputTouchHeaderSize)
                {
                    const uint8_t rawCount = plain.data()[sizeof(osmium::proto::AppPacketHeader)];
                    const size_t cnt = std::min<size_t>(rawCount, osmium::proto::kMaxTouchContacts);
                    if (plain.size() >= osmium::proto::kInputTouchHeaderSize + cnt * sizeof(osmium::proto::InputTouchContact))
                    {
                        const auto* cs = reinterpret_cast<const osmium::proto::InputTouchContact*>(
                            plain.data() + osmium::proto::kInputTouchHeaderSize);
                        std::string s = "{\"k\":\"tc\",\"c\":[";
                        for (size_t i = 0; i < cnt; ++i)
                        {
                            if (i > 0) s.push_back(',');
                            char item[96];
                            std::snprintf(item, sizeof(item),
                                          "{\"i\":%u,\"p\":%u,\"x\":%.5f,\"y\":%.5f}",
                                          cs[i].id, cs[i].phase, cs[i].x, cs[i].y);
                            s += item;
                        }
                        s += "]}";
                        PushEventStr(12, s);
                    }
                }
                else if (type == osmium::proto::AppPacketType::InputKey &&
                         plain.size() >= sizeof(osmium::proto::InputKeyPayload))
                {
                    const auto* p = reinterpret_cast<const osmium::proto::InputKeyPayload*>(plain.data());
                    int n = std::snprintf(jbuf, sizeof(jbuf),
                                          "{\"k\":\"ky\",\"vk\":%u,\"d\":%u}",
                                          static_cast<unsigned>(p->vkCode), p->isDown);
                    if (n > 0) PushEvent(12, jbuf, static_cast<size_t>(n));
                }
                else if (type == osmium::proto::AppPacketType::InputUnicodeText &&
                         plain.size() > sizeof(osmium::proto::AppPacketHeader))
                {
                    const char* txt = reinterpret_cast<const char*>(plain.data() + sizeof(osmium::proto::AppPacketHeader));
                    size_t txtLen = plain.size() - sizeof(osmium::proto::AppPacketHeader);
                    std::string s = "{\"k\":\"tx\",\"t\":\"" + EscapeJson(txt, txtLen) + "\"}";
                    PushEventStr(12, s);
                }
            }
        }
    };

    static std::mutex g_ActiveHostMutex;
    static std::shared_ptr<MobileHostContext> g_ActiveHostCtx;
    static std::unordered_map<void*, std::shared_ptr<MobileHostContext>> g_HostRegistry;

    std::shared_ptr<MobileHostContext> LookupHostHandle(void* handle)
    {
        if (!handle) return nullptr;
        std::lock_guard<std::mutex> lock(g_ActiveHostMutex);
        auto it = g_HostRegistry.find(handle);
        return (it != g_HostRegistry.end()) ? it->second : nullptr;
    }

    int32_t OsmiumMobile_DeriveHostSessionMaterial(
        void* keyHandle,
        const uint8_t* clientPubSpkiDer,
        int32_t clientPubLen,
        const uint8_t* sessionToken16,
        const uint8_t* challengeNonce,
        int32_t nonceLen,
        const char* accessCodeUtf8,
        uint8_t* outAesKey32,
        uint8_t* outAuthTag32)
    {
        if (!keyHandle || !clientPubSpkiDer || clientPubLen <= 0 || !sessionToken16 ||
            !outAesKey32 || !outAuthTag32)
        {
            return 0;
        }
        auto* pair = static_cast<EcdhKeyPair*>(keyHandle);
        return DeriveSessionMaterial(
                   *pair,
                   clientPubSpkiDer,
                   static_cast<size_t>(clientPubLen),
                   sessionToken16,
                   challengeNonce,
                   nonceLen > 0 ? static_cast<size_t>(nonceLen) : 0,
                   accessCodeUtf8 ? accessCodeUtf8 : "",
                   outAesKey32,
                   outAuthTag32,
                   true)
                   ? 1
                   : 0;
    }

    int32_t OsmiumMobile_SetTransportRole(void* transport, int32_t role)
    {
        auto tx = LookupTransportHandle(transport);
        if (!tx) return 0;
        tx->SetLocalRole(role == 2 ? osmium::proto::PeerRole::Host : osmium::proto::PeerRole::Client);
        return 1;
    }

    void* OsmiumMobile_StartHostSession(
        void* transport,
        const uint8_t* expectedAuthTag32,
        int32_t screenWidth,
        int32_t screenHeight,
        int32_t targetFps)
    {
        auto tx = LookupTransportHandle(transport);
        if (!tx || !expectedAuthTag32) return nullptr;
        auto ctx = std::make_shared<MobileHostContext>();
        ctx->transport = tx;
        std::memcpy(ctx->expectedAuthTag, expectedAuthTag32, 32);
        ctx->width.store(screenWidth > 0 ? screenWidth : 720, std::memory_order_relaxed);
        ctx->height.store(screenHeight > 0 ? screenHeight : 1600, std::memory_order_relaxed);
        ctx->fps.store(targetFps > 0 ? targetFps : 30, std::memory_order_relaxed);

        void* key = ctx.get();
        {
            std::lock_guard<std::mutex> lock(g_ActiveHostMutex);
            g_ActiveHostCtx = ctx;
            g_HostRegistry[key] = ctx;
        }

        ctx->recvThread = std::thread([ctxPtr = ctx.get()]() { ctxPtr->RecvLoop(); });
        return key;
    }

    void OsmiumMobile_StopHostSession(void* hostSession)
    {
        if (!hostSession) return;
        std::shared_ptr<MobileHostContext> ctx;
        {
            std::lock_guard<std::mutex> lock(g_ActiveHostMutex);
            auto it = g_HostRegistry.find(hostSession);
            if (it != g_HostRegistry.end())
            {
                ctx = std::move(it->second);
                g_HostRegistry.erase(it);
            }
            if (g_ActiveHostCtx && g_ActiveHostCtx.get() == hostSession)
            {
                g_ActiveHostCtx.reset();
            }
        }
        if (!ctx) return;
        ctx->stopFlag.store(true, std::memory_order_release);
        if (ctx->transport)
        {
            if (ctx->transport->IsConnected())
            {
                const bool isRelay = (ctx->transport->GetRoute() == static_cast<int32_t>(TransportRoute::CloudRelay));
                osmium::proto::AppPacketHeader disc{};
                ctx->transport->SendEncrypted(osmium::proto::AppPacketType::Disconnect, &disc, sizeof(disc));
                if (!isRelay)
                {
                    ctx->transport->SendEncrypted(osmium::proto::AppPacketType::Disconnect, &disc, sizeof(disc));
                }
            }
            ctx->transport->CancelIo();
        }
        GetCleanupWorker().Post([ctx = std::move(ctx)]() mutable
        {
            if (ctx->recvThread.joinable()) ctx->recvThread.join();
            if (ctx->transport) ctx->transport->Close();
            ctx.reset();
        });
    }

    void OsmiumMobile_EmergencyDisconnectAll(void)
    {
        LOGI("OsmiumMobile_EmergencyDisconnectAll invoked by OS lifecycle hook");
        const auto sessions = SnapshotActiveSessions();
        for (const auto& ctx : sessions)
        {
            if (!ctx) continue;
            ctx->stopFlag.store(true, std::memory_order_release);
            ctx->sessionActive.store(false, std::memory_order_release);
            ctx->ReleaseHeldInputInternal(true, true);
            ctx->frameQueueCv.notify_all();
            ctx->sendQueueCv.notify_all();
            if (auto at = ctx->GetAudioTransport())
            {
                osmium::proto::AppPacketHeader disc{};
                at->SendEncrypted(osmium::proto::AppPacketType::Disconnect, &disc, sizeof(disc));
                at->CancelIo();
            }
            if (ctx->transport)
            {
                const bool isRelay =
                    (ctx->transport->GetRoute() == static_cast<int32_t>(TransportRoute::CloudRelay));
                osmium::proto::AppPacketHeader disc{};
                ctx->transport->SendEncrypted(osmium::proto::AppPacketType::Disconnect, &disc, sizeof(disc));
                if (!isRelay)
                {
                    ctx->transport->SendEncrypted(osmium::proto::AppPacketType::Disconnect, &disc, sizeof(disc));
                }
                ctx->transport->CancelIo();
            }
        }
        std::shared_ptr<MobileHostContext> hostCtx;
        {
            std::lock_guard<std::mutex> lock(g_ActiveHostMutex);
            hostCtx = g_ActiveHostCtx;
        }
        if (hostCtx)
        {
            hostCtx->stopFlag.store(true, std::memory_order_release);
            if (hostCtx->transport)
            {
                if (hostCtx->transport->IsConnected())
                {
                    const bool isRelay =
                        (hostCtx->transport->GetRoute() == static_cast<int32_t>(TransportRoute::CloudRelay));
                    osmium::proto::AppPacketHeader disc{};
                    hostCtx->transport->SendEncrypted(osmium::proto::AppPacketType::Disconnect, &disc, sizeof(disc));
                    if (!isRelay)
                    {
                        hostCtx->transport->SendEncrypted(osmium::proto::AppPacketType::Disconnect, &disc, sizeof(disc));
                    }
                }
                hostCtx->transport->CancelIo();
            }
        }
    }

    int32_t OsmiumMobile_PollHostEvent(
        void* hostSession,
        OsmiumMobileEvent* outEvent,
        uint8_t* outPayload,
        int32_t payloadCap)
    {
        auto ctx = LookupHostHandle(hostSession);
        if (!ctx || !outEvent) return 0;
        std::lock_guard<std::mutex> lock(ctx->eventMutex);
        if (ctx->eventQueue.empty()) return 0;
        auto ev = std::move(ctx->eventQueue.front());
        ctx->eventQueue.pop_front();
        outEvent->type = ev.type;
        outEvent->flags = ev.flags;
        const int32_t copyLen = std::min<int32_t>(static_cast<int32_t>(ev.payload.size()), payloadCap);
        outEvent->payloadLen = copyLen;
        if (copyLen > 0 && outPayload)
        {
            std::memcpy(outPayload, ev.payload.data(), static_cast<size_t>(copyLen));
        }
        return 1;
    }

    int32_t OsmiumMobile_HostSendH264(
        void* hostSession,
        const uint8_t* data,
        int32_t len,
        int32_t width,
        int32_t height,
        int32_t flags,
        uint64_t captureTimeUs)
    {
        auto ctx = LookupHostHandle(hostSession);
        if (!ctx || !data || len <= 0) return 0;
        return ctx->SendH264Frame(data, static_cast<size_t>(len), width, height, flags, captureTimeUs) ? 1 : 0;
    }

#if defined(OSMIUM_MOBILE_ANDROID)
    JNIEXPORT jboolean JNICALL
    Java_com_osmium_osmium_1mobile_ScreenCaptureService_nativePushH264(
        JNIEnv* env,
        jclass /*clazz*/,
        jbyteArray dataArr,
        jint offset,
        jint length,
        jint width,
        jint height,
        jint flags,
        jlong ptsUs)
    {
        if (!dataArr || length <= 0 || offset < 0) return JNI_FALSE;
        std::shared_ptr<MobileHostContext> hostCtx;
        {
            std::lock_guard<std::mutex> lock(g_ActiveHostMutex);
            hostCtx = g_ActiveHostCtx;
        }
        if (!hostCtx) return JNI_FALSE;
        jbyte* elems = env->GetByteArrayElements(dataArr, nullptr);
        if (!elems) return JNI_FALSE;
        bool ok = hostCtx->SendH264Frame(
            reinterpret_cast<const uint8_t*>(elems + offset),
            static_cast<size_t>(length),
            width,
            height,
            flags,
            ptsUs > 0 ? static_cast<uint64_t>(ptsUs) : 0ULL);
        env->ReleaseByteArrayElements(dataArr, elems, JNI_ABORT);
        return ok ? JNI_TRUE : JNI_FALSE;
    }

    JNIEXPORT void JNICALL
    Java_com_osmium_osmium_1mobile_MainActivity_nativeEmergencyDisconnectAll(
        JNIEnv* /*env*/,
        jclass /*clazz*/)
    {
        OsmiumMobile_EmergencyDisconnectAll();
    }

    JNIEXPORT void JNICALL
    Java_com_osmium_osmium_1mobile_NotificationSyncService_nativeEmergencyDisconnectAll(
        JNIEnv* /*env*/,
        jclass /*clazz*/)
    {
        OsmiumMobile_EmergencyDisconnectAll();
    }
#endif
}
