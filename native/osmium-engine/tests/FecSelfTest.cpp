// Build: cl /nologo /O2 /std:c++20 /EHsc /I..\include FecSelfTest.cpp
#include "OsmiumFec.h"

#include <chrono>
#include <cstdio>
#include <random>
#include <vector>

int main()
{
    std::mt19937 rng(12345);
    int failures = 0;
    int trials = 0;
    for (int iter = 0; iter < 4000; ++iter)
    {
        const int k = 1 + static_cast<int>(rng() % 160);
        const int m = static_cast<int>(rng() % std::min(64, osmium::fec::kMaxBlockShards - k + 1));
        const size_t len = 1 + rng() % 1400;
        std::vector<std::vector<uint8_t>> shards(k + m, std::vector<uint8_t>(len));
        for (int i = 0; i < k; ++i)
            for (auto& b : shards[i]) b = static_cast<uint8_t>(rng());
        std::vector<const uint8_t*> dataPtrs(k);
        std::vector<uint8_t*> parityPtrs(m);
        for (int i = 0; i < k; ++i) dataPtrs[i] = shards[i].data();
        for (int j = 0; j < m; ++j) parityPtrs[j] = shards[k + j].data();
        osmium::fec::Encode(dataPtrs.data(), k, parityPtrs.data(), m, len);

        const auto original = shards;
        std::vector<uint8_t> present(k + m, 1);
        const int erase = m == 0 ? 0 : static_cast<int>(rng() % (m + 1));
        for (int n = 0; n < erase; ++n)
        {
            int idx = static_cast<int>(rng() % (k + m));
            while (!present[idx]) idx = (idx + 1) % (k + m);
            present[idx] = 0;
            std::fill(shards[idx].begin(), shards[idx].end(), static_cast<uint8_t>(0xCD));
        }
        std::vector<uint8_t*> all(k + m);
        for (int i = 0; i < k + m; ++i) all[i] = shards[i].data();
        ++trials;
        if (!osmium::fec::Reconstruct(all.data(), present.data(), k, m, len))
        {
            ++failures;
            std::printf("reconstruct failed k=%d m=%d erase=%d\n", k, m, erase);
            continue;
        }
        for (int i = 0; i < k; ++i)
        {
            if (shards[i] != original[i])
            {
                ++failures;
                std::printf("mismatch k=%d m=%d erase=%d shard=%d\n", k, m, erase, i);
                break;
            }
        }

        // One erasure beyond the parity budget must be reported, not silently "recovered".
        if (m > 0 && m < k)
        {
            std::vector<uint8_t> tooMany(k + m, 1);
            for (int i = 0; i <= m; ++i) tooMany[i] = 0;
            if (osmium::fec::Reconstruct(all.data(), tooMany.data(), k, m, len))
            {
                ++failures;
                std::printf("over-budget erasure not rejected k=%d m=%d\n", k, m);
            }
        }
    }

    // Throughput: a 137 KB WAN keyframe split into 2 blocks of 60 data + 15 parity shards.
    const int k = 60, m = 15;
    const size_t len = 1152;
    std::vector<std::vector<uint8_t>> blk(k + m, std::vector<uint8_t>(len));
    for (int i = 0; i < k; ++i)
        for (auto& b : blk[i]) b = static_cast<uint8_t>(rng());
    std::vector<const uint8_t*> d(k);
    std::vector<uint8_t*> p(m), all(k + m);
    for (int i = 0; i < k; ++i) d[i] = blk[i].data();
    for (int j = 0; j < m; ++j) p[j] = blk[k + j].data();
    for (int i = 0; i < k + m; ++i) all[i] = blk[i].data();
    const auto t0 = std::chrono::steady_clock::now();
    for (int rep = 0; rep < 200; ++rep) osmium::fec::Encode(d.data(), k, p.data(), m, len);
    const auto t1 = std::chrono::steady_clock::now();
    std::vector<uint8_t> present(k + m, 1);
    for (int i = 0; i < m; ++i) present[i * 4] = 0;
    for (int rep = 0; rep < 200; ++rep) osmium::fec::Reconstruct(all.data(), present.data(), k, m, len);
    const auto t2 = std::chrono::steady_clock::now();

    std::printf("ssse3=%d trials=%d failures=%d encode=%.1fus/block decode15=%.1fus/block\n",
                osmium::fec::detail::T().ssse3 ? 1 : 0, trials, failures,
                std::chrono::duration<double, std::micro>(t1 - t0).count() / 200.0,
                std::chrono::duration<double, std::micro>(t2 - t1).count() / 200.0);
    return failures == 0 ? 0 : 1;
}
