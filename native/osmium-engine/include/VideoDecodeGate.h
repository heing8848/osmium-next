#pragma once

#include <algorithm>
#include <cstddef>
#include <cstdint>
#include <deque>
#include <iterator>
#include <utility>

namespace osmium
{
    inline constexpr std::uint64_t kVideoReorderGraceMs = 30;
    inline constexpr std::size_t kVideoMaxOrderedBacklog = 4;
    // Must cover the keyframe NACK repair window (key stale timeout up to 1400ms) at 180-240fps,
    // otherwise K+1.. are slid out of the queue before the repaired keyframe K arrives.
    inline constexpr std::size_t kVideoMaxQueuedFrames = 256;

    // The host emits no B-frames. Feed contiguous frame IDs to the decoder
    // and skip a missing reference only when an IDR can restart the stream.
    template <typename Frame>
    struct VideoDecodeGate
    {
        bool waitingForKeyframe = true;

        void Reset()
        {
            waitingForKeyframe = true;
            m_HasFedFrame = false;
            m_LastFedFrameId = 0;
            m_GapSinceMs = 0;
        }

        // Called under the frame queue mutex, like SelectNext.
        // Invariants:
        // 1) When waiting for a keyframe (or clearing backlog), an arriving keyframe K
        //    immediately prunes all obsolete frames with frameId < K so the queue never
        //    stays full and drops the new GOP's immediate P-frame (K+1).
        // 2) While waiting for a keyframe without one queued yet, a full queue slides
        //    forward from the front so K+1/K+2 frames that complete slightly ahead of a
        //    large multi-chunk keyframe K are preserved instead of discarded.
        std::uint32_t Enqueue(std::deque<Frame>& queue, Frame&& frame)
        {
            if (m_HasFedFrame && frame.frameId <= m_LastFedFrameId) return 1;

            const auto byId = [](const Frame& left, const Frame& right) { return left.frameId < right.frameId; };
            auto position = std::lower_bound(queue.begin(), queue.end(), frame, byId);
            if (position != queue.end() && position->frameId == frame.frameId) return 1;

            std::uint32_t dropped = 0;

            auto latestKeyIt = std::find_if(queue.rbegin(), queue.rend(),
                [](const Frame& queued) { return queued.isKeyFrame; });
            const bool hasQueuedKey = (latestKeyIt != queue.rend());
            const std::uint32_t latestQueuedKeyId = hasQueuedKey ? latestKeyIt->frameId : 0;

            // If we are waiting for a keyframe (or already over the jump threshold) and a newer
            // keyframe is already queued, discard stale pre-keyframe non-keyframes immediately.
            if (!frame.isKeyFrame && hasQueuedKey && frame.frameId < latestQueuedKeyId &&
                (waitingForKeyframe || queue.size() > kVideoMaxOrderedBacklog))
            {
                return 1;
            }

            // When an IDR arrives while waiting for a keyframe or trimming backlog, immediately
            // drop every obsolete pre-keyframe frame (< frame.frameId) while preserving any
            // frames > frame.frameId (e.g. K+1 that finished assembling right ahead of K).
            if (frame.isKeyFrame && (waitingForKeyframe || queue.size() > kVideoMaxOrderedBacklog))
            {
                if (position != queue.begin())
                {
                    dropped += static_cast<std::uint32_t>(position - queue.begin());
                    queue.erase(queue.begin(), position);
                    position = queue.begin();
                }
            }

            if (queue.size() >= kVideoMaxQueuedFrames)
            {
                // First reclaim any obsolete frames sitting in front of a queued keyframe.
                auto keyRev = std::find_if(queue.rbegin(), queue.rend(),
                    [](const Frame& queued) { return queued.isKeyFrame; });
                if (keyRev != queue.rend())
                {
                    auto keyFwd = std::prev(keyRev.base());
                    if (keyFwd != queue.begin())
                    {
                        dropped += static_cast<std::uint32_t>(keyFwd - queue.begin());
                        queue.erase(queue.begin(), keyFwd);
                        position = std::lower_bound(queue.begin(), queue.end(), frame, byId);
                    }
                }
            }

            if (queue.size() >= kVideoMaxQueuedFrames)
            {
                if (waitingForKeyframe && !frame.isKeyFrame)
                {
                    // No keyframe is queued (otherwise pre-keyframe frames were pruned above, or
                    // K is already at queue.front()). If a keyframe is at front, preserve the
                    // earliest frames after K; otherwise slide the window forward so K+1/K+2
                    // arriving right before a multi-chunk K are never dropped.
                    if (!queue.empty() && queue.front().isKeyFrame)
                    {
                        auto dependent = std::find_if(queue.rbegin(), queue.rend(),
                            [](const Frame& queued) { return !queued.isKeyFrame; });
                        if (dependent == queue.rend() || frame.frameId > dependent->frameId) return dropped + 1;
                        queue.erase(std::prev(dependent.base()));
                        dropped += 1;
                        position = std::lower_bound(queue.begin(), queue.end(), frame, byId);
                    }
                    else
                    {
                        if (position == queue.begin()) return dropped + 1;
                        queue.pop_front();
                        dropped += 1;
                        position = std::lower_bound(queue.begin(), queue.end(), frame, byId);
                    }
                }
                else
                {
                    auto dependent = std::find_if(queue.rbegin(), queue.rend(),
                        [](const Frame& queued) { return !queued.isKeyFrame; });
                    if (dependent == queue.rend())
                    {
                        if (!frame.isKeyFrame || position == queue.begin()) return dropped + 1;
                        queue.pop_front();
                    }
                    else
                    {
                        if (!frame.isKeyFrame && frame.frameId > dependent->frameId) return dropped + 1;
                        queue.erase(std::prev(dependent.base()));
                    }
                    dropped += 1;
                    position = std::lower_bound(queue.begin(), queue.end(), frame, byId);
                }
            }

            queue.insert(position, std::move(frame));
            return dropped;
        }

        bool SelectNext(std::deque<Frame>& queue, std::uint64_t nowMs, std::uint32_t& dropped, Frame& outFrame,
                        std::uint64_t reorderGraceMs = kVideoReorderGraceMs)
        {
            if (queue.empty()) return false;

            if (waitingForKeyframe && m_HasFedFrame && queue.front().frameId == m_LastFedFrameId + 1)
            {
                // The delayed frame arrived before a replacement keyframe; the reference chain is intact again.
                waitingForKeyframe = false;
                m_GapSinceMs = 0;
            }

            if (!waitingForKeyframe && queue.front().frameId != m_LastFedFrameId + 1)
            {
                if (m_GapSinceMs == 0) m_GapSinceMs = nowMs;
                // A complete keyframe at the head already replaces the missing reference.
                if (!queue.front().isKeyFrame && nowMs - m_GapSinceMs < reorderGraceMs) return false;
                waitingForKeyframe = true;
            }

            if (waitingForKeyframe || queue.size() > kVideoMaxOrderedBacklog)
            {
                auto key = std::find_if(queue.rbegin(), queue.rend(),
                    [](const Frame& queued) { return queued.isKeyFrame; });
                if (key != queue.rend())
                {
                    auto next = std::prev(key.base());
                    dropped += static_cast<std::uint32_t>(next - queue.begin());
                    queue.erase(queue.begin(), next);
                }
                else if (waitingForKeyframe)
                {
                    return false;
                }
            }

            outFrame = std::move(queue.front());
            queue.pop_front();
            m_HasFedFrame = true;
            m_LastFedFrameId = outFrame.frameId;
            m_GapSinceMs = 0;
            waitingForKeyframe = false;
            return true;
        }

        bool HasFedFrame() const { return m_HasFedFrame; }
        std::uint32_t LastFedFrameId() const { return m_LastFedFrameId; }
        std::uint64_t GapSinceMs() const { return m_GapSinceMs; }

    private:
        bool m_HasFedFrame = false;
        std::uint32_t m_LastFedFrameId = 0;
        std::uint64_t m_GapSinceMs = 0;
    };
}
