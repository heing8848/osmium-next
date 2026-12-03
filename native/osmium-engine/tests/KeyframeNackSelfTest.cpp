#include "VideoReassembler.h"

#include <cassert>
#include <vector>

int main()
{
    using namespace osmium;
    mobile::VideoReassembler reassembler;
    mobile::AssembledVideoFrame assembled;
    constexpr size_t stride = 1152;
    const std::vector<uint8_t> frame(stride * 2 + 17, 42);
    proto::VideoChunkHeader chunk{};
    chunk.frameId = 1;
    chunk.totalChunks = 3;
    chunk.isKeyFrame = 1;
    chunk.chunkIndex = 0;
    assert(!reassembler.PushChunk(&chunk, frame.data(), stride, 1000, assembled));
    chunk.chunkIndex = 2;
    assert(!reassembler.PushChunk(&chunk, frame.data() + stride * 2, 17, 1000, assembled));

    proto::VideoKeyChunkNackPayload nack{};
    bool first = false;
    assert(reassembler.CollectKeyframeNack(1050, 186, nack, first) == 0);
    assert(reassembler.CollectKeyframeNack(1120, 186, nack, first) ==
           proto::kVideoKeyChunkNackHeaderSize + sizeof(uint16_t));
    assert(first && nack.frameId == 1 && nack.missingCount == 1 && nack.missingIndices[0] == 1);
    assert(reassembler.CollectKeyframeNack(1200, 186, nack, first) == 0);

    chunk.chunkIndex = 1;
    assert(reassembler.PushChunk(&chunk, frame.data() + stride, stride, 1400, assembled));
    assert(assembled.payload == frame);
    assert(reassembler.CollectKeyframeNack(1500, 186, nack, first) == 0);
}
