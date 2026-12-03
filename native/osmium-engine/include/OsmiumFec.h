#pragma once

#include <cstddef>
#include <cstdint>
#include <cstring>
#include <utility>
#include <vector>

#if defined(_M_X64) || defined(__x86_64__) || defined(_M_IX86) || defined(__i386__)
#define OSMIUM_FEC_X86 1
#include <immintrin.h>
#if defined(_MSC_VER)
#include <intrin.h>
#define OSMIUM_FEC_TARGET_SSSE3
#else
#include <cpuid.h>
#define OSMIUM_FEC_TARGET_SSSE3 __attribute__((target("ssse3")))
#endif
#endif

namespace osmium::fec
{
    // Systematic Reed-Solomon erasure code over GF(2^8) with a Cauchy parity matrix (the same
    // construction family Sunshine/Moonlight use via nanors). Any k of the k+m shards of a block
    // rebuild its k data shards, so up to m losses per block are repaired on the receiver without
    // waiting a retransmit round trip. Every square submatrix of a Cauchy matrix is invertible,
    // which is what makes "any k of k+m" hold for every erasure pattern.
    constexpr int kMaxBlockShards = 255;

    namespace detail
    {
        struct Tables
        {
            uint8_t exp[512];
            uint8_t log[256];
            uint8_t inv[256];
            uint8_t mul[256][256];
            alignas(16) uint8_t lo[256][16];
            alignas(16) uint8_t hi[256][16];
            bool ssse3 = false;

            Tables()
            {
                unsigned x = 1;
                for (int i = 0; i < 255; ++i)
                {
                    exp[i] = static_cast<uint8_t>(x);
                    log[x] = static_cast<uint8_t>(i);
                    x <<= 1;
                    if (x & 0x100U) x ^= 0x11DU;
                }
                for (int i = 255; i < 512; ++i) exp[i] = exp[i - 255];
                log[0] = 0;
                inv[0] = 0;
                for (int a = 1; a < 256; ++a) inv[a] = exp[255 - log[a]];
                for (int a = 0; a < 256; ++a)
                {
                    for (int b = 0; b < 256; ++b)
                    {
                        mul[a][b] = (a != 0 && b != 0) ? exp[log[a] + log[b]] : 0;
                    }
                }
                for (int c = 0; c < 256; ++c)
                {
                    for (int n = 0; n < 16; ++n)
                    {
                        lo[c][n] = mul[c][n];
                        hi[c][n] = mul[c][n << 4];
                    }
                }
#if OSMIUM_FEC_X86
#if defined(_MSC_VER)
                int regs[4] = {};
                __cpuid(regs, 1);
                ssse3 = (regs[2] & (1 << 9)) != 0;
#else
                unsigned a = 0, b = 0, c = 0, d = 0;
                ssse3 = __get_cpuid(1, &a, &b, &c, &d) && (c & (1U << 9)) != 0;
#endif
#endif
            }
        };

        inline const Tables& T()
        {
            static const Tables tables;
            return tables;
        }

#if OSMIUM_FEC_X86
        OSMIUM_FEC_TARGET_SSSE3 inline size_t MulAddSsse3(uint8_t* dst, const uint8_t* src, const uint8_t* loTbl,
                                                          const uint8_t* hiTbl, size_t len)
        {
            const __m128i lo = _mm_load_si128(reinterpret_cast<const __m128i*>(loTbl));
            const __m128i hi = _mm_load_si128(reinterpret_cast<const __m128i*>(hiTbl));
            const __m128i mask = _mm_set1_epi8(0x0F);
            size_t i = 0;
            for (; i + 16 <= len; i += 16)
            {
                const __m128i s = _mm_loadu_si128(reinterpret_cast<const __m128i*>(src + i));
                const __m128i l = _mm_and_si128(s, mask);
                const __m128i h = _mm_and_si128(_mm_srli_epi64(s, 4), mask);
                const __m128i p = _mm_xor_si128(_mm_shuffle_epi8(lo, l), _mm_shuffle_epi8(hi, h));
                const __m128i d = _mm_loadu_si128(reinterpret_cast<const __m128i*>(dst + i));
                _mm_storeu_si128(reinterpret_cast<__m128i*>(dst + i), _mm_xor_si128(d, p));
            }
            return i;
        }
#endif

        // dst ^= c * src
        inline void MulAdd(uint8_t* dst, const uint8_t* src, uint8_t c, size_t len)
        {
            if (c == 0 || len == 0) return;
            const Tables& t = T();
            size_t i = 0;
#if OSMIUM_FEC_X86
            if (t.ssse3) i = MulAddSsse3(dst, src, t.lo[c], t.hi[c], len);
#endif
            if (c == 1)
            {
                for (; i < len; ++i) dst[i] ^= src[i];
                return;
            }
            const uint8_t* row = t.mul[c];
            for (; i < len; ++i) dst[i] ^= row[src[i]];
        }

        // Parity rows use x_j = k + j and data columns y_i = i; the sets are disjoint whenever
        // k + m <= 256, so x_j ^ y_i is never zero.
        inline uint8_t Coef(int k, int parityIndex, int dataIndex)
        {
            return T().inv[static_cast<uint8_t>((k + parityIndex) ^ dataIndex)];
        }
    }

    inline bool IsValidBlock(int k, int m)
    {
        return k >= 1 && m >= 0 && k + m <= kMaxBlockShards;
    }

    // data: k shards, parity: m output shards, all exactly len bytes.
    inline bool Encode(const uint8_t* const* data, int k, uint8_t* const* parity, int m, size_t len)
    {
        if (!IsValidBlock(k, m)) return false;
        for (int j = 0; j < m; ++j)
        {
            std::memset(parity[j], 0, len);
            for (int i = 0; i < k; ++i)
            {
                detail::MulAdd(parity[j], data[i], detail::Coef(k, j, i), len);
            }
        }
        return true;
    }

    // shards[0..k) are data, shards[k..k+m) parity; every pointer must reference len writable
    // bytes. Missing data shards (present[i] == 0) are overwritten with the recovered bytes.
    // Returns false when fewer than k shards of the block are present.
    inline bool Reconstruct(uint8_t* const* shards, const uint8_t* present, int k, int m, size_t len)
    {
        if (!IsValidBlock(k, m)) return false;
        int missing[kMaxBlockShards];
        int e = 0;
        for (int i = 0; i < k; ++i)
        {
            if (!present[i]) missing[e++] = i;
        }
        if (e == 0) return true;

        int rows[kMaxBlockShards];
        int r = 0;
        for (int j = 0; j < m && r < e; ++j)
        {
            if (present[k + j]) rows[r++] = j;
        }
        if (r < e) return false;

        const detail::Tables& t = detail::T();
        const size_t n = static_cast<size_t>(e);
        std::vector<uint8_t> a(n * n);
        std::vector<uint8_t> inv(n * n, 0);
        for (int x = 0; x < e; ++x)
        {
            for (int y = 0; y < e; ++y)
            {
                a[x * n + y] = detail::Coef(k, rows[x], missing[y]);
            }
            inv[x * n + x] = 1;
        }

        // Gauss-Jordan inversion of the e x e Cauchy submatrix.
        for (int col = 0; col < e; ++col)
        {
            int piv = col;
            while (piv < e && a[piv * n + col] == 0) ++piv;
            if (piv == e) return false;
            if (piv != col)
            {
                for (int y = 0; y < e; ++y)
                {
                    std::swap(a[piv * n + y], a[col * n + y]);
                    std::swap(inv[piv * n + y], inv[col * n + y]);
                }
            }
            const uint8_t* scale = t.mul[t.inv[a[col * n + col]]];
            for (int y = 0; y < e; ++y)
            {
                a[col * n + y] = scale[a[col * n + y]];
                inv[col * n + y] = scale[inv[col * n + y]];
            }
            for (int row = 0; row < e; ++row)
            {
                const uint8_t f = a[row * n + col];
                if (row == col || f == 0) continue;
                const uint8_t* fm = t.mul[f];
                for (int y = 0; y < e; ++y)
                {
                    a[row * n + y] ^= fm[a[col * n + y]];
                    inv[row * n + y] ^= fm[inv[col * n + y]];
                }
            }
        }

        // Syndromes: each used parity shard minus the contribution of the data shards received.
        std::vector<uint8_t> syn(n * len);
        for (int x = 0; x < e; ++x)
        {
            uint8_t* s = syn.data() + x * len;
            std::memcpy(s, shards[k + rows[x]], len);
            for (int i = 0; i < k; ++i)
            {
                if (present[i]) detail::MulAdd(s, shards[i], detail::Coef(k, rows[x], i), len);
            }
        }
        for (int y = 0; y < e; ++y)
        {
            uint8_t* out = shards[missing[y]];
            std::memset(out, 0, len);
            for (int x = 0; x < e; ++x)
            {
                detail::MulAdd(out, syn.data() + x * len, inv[y * n + x], len);
            }
        }
        return true;
    }
}
