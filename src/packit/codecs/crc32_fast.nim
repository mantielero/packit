## Hardware-accelerated CRC32 (IEEE/gzip polynomial) with runtime detection.
##
## x86_64 (GCC/Clang): CRC folding with PCLMULQDQ + SSE4.1, ported from
## libdeflate's `lib/x86/crc32_pclmul_template.h` (128-bit path):
##
##   Copyright 2016 Eric Biggers
##   Permission is hereby granted, free of charge, to any person
##   obtaining a copy of this software and associated documentation
##   files (the "Software"), to deal in the Software without
##   restriction, including without limitation the rights to use, copy,
##   modify, merge, publish, distribute, sublicense, and/or sell copies
##   of the Software, and to permit persons to whom the Software is
##   furnished to do so, subject to the following conditions:
##   The above copyright notice and this permission notice shall be
##   included in all copies or substantial portions of the Software.
##   THE SOFTWARE IS PROVIDED "AS IS", WITHOUT WARRANTY OF ANY KIND,
##   EXPRESS OR IMPLIED, INCLUDING BUT NOT LIMITED TO THE WARRANTIES OF
##   MERCHANTABILITY, FITNESS FOR A PARTICULAR PURPOSE AND
##   NONINFRINGEMENT. IN NO EVENT SHALL THE AUTHORS OR COPYRIGHT
##   HOLDERS BE LIABLE FOR ANY CLAIM, DAMAGES OR OTHER LIABILITY,
##   WHETHER IN AN ACTION OF CONTRACT, TORT OR OTHERWISE, ARISING FROM,
##   OUT OF OR IN CONNECTION WITH THE SOFTWARE OR THE USE OR OTHER
##   DEALINGS IN THE SOFTWARE.
##
## The polynomial is the IEEE 802.3 one used by zip/gzip. Availability is
## checked at runtime (CPUID via `__builtin_cpu_supports`); callers must
## fall back to the portable slicing-by-8 path when this returns false.
## Other targets (ARM, MSVC, non-x86) keep the portable fallback.

const PclmulSupported = defined(amd64) and (defined(gcc) or defined(clang))

when PclmulSupported:
  {.emit: """
#include <stdint.h>
#include <stddef.h>
#include <emmintrin.h>
#include <smmintrin.h>
#include <wmmintrin.h>
#include <immintrin.h>

#define CRC32_X159_MODG 0xae689191
#define CRC32_X95_MODG  0xccaa009e
#define CRC32_X287_MODG 0xf1da05aa
#define CRC32_X223_MODG 0x81256527
#define CRC32_X543_MODG 0x8f352d95
#define CRC32_X479_MODG 0x1d9513d7
#define CRC32_X1055_MODG 0x33fff533
#define CRC32_X991_MODG  0x910eeec1
#define CRC32_BARRETT_CONSTANT_1 0xb4e5b025f7011641ULL
#define CRC32_BARRETT_CONSTANT_2 0x00000001db710641ULL

static const uint8_t packit_crc_shift_tab[48] = {
    0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff,
    0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff,
    0x00, 0x01, 0x02, 0x03, 0x04, 0x05, 0x06, 0x07,
    0x08, 0x09, 0x0a, 0x0b, 0x0c, 0x0d, 0x0e, 0x0f,
    0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff,
    0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff,
};

static __attribute__((target("pclmul,sse4.1"))) __m128i
packit_crc_fold(__m128i src, __m128i dst, __m128i mults)
{
    dst = _mm_xor_si128(dst, _mm_clmulepi64_si128(src, mults, 0x00));
    dst = _mm_xor_si128(dst, _mm_clmulepi64_si128(src, mults, 0x11));
    return dst;
}

static __attribute__((target("pclmul,sse4.1"))) __m128i
packit_crc_fold_lessthan16(__m128i x, const uint8_t *p, size_t len, __m128i mults)
{
    __m128i lshift = _mm_loadu_si128((const void *)&packit_crc_shift_tab[len]);
    __m128i rshift = _mm_loadu_si128((const void *)&packit_crc_shift_tab[len + 16]);
    __m128i x0 = _mm_shuffle_epi8(x, lshift);
    __m128i x1 = _mm_blendv_epi8(_mm_shuffle_epi8(x, rshift),
                                _mm_loadu_si128((const void *)(p + len - 16)),
                                rshift);
    return packit_crc_fold(x0, x1, mults);
}

/* Precondition: len >= 16 (the Nim caller guards it); p != NULL. */
static __attribute__((target("pclmul,sse4.1"))) uint32_t
packit_crc32_pclmul_impl(uint32_t crc, const uint8_t *p, size_t len)
{
    const __m128i mults_8v = _mm_set_epi64x(CRC32_X991_MODG, CRC32_X1055_MODG);
    const __m128i mults_4v = _mm_set_epi64x(CRC32_X479_MODG, CRC32_X543_MODG);
    const __m128i mults_2v = _mm_set_epi64x(CRC32_X223_MODG, CRC32_X287_MODG);
    const __m128i mults_1v = _mm_set_epi64x(CRC32_X95_MODG, CRC32_X159_MODG);
    const __m128i mults_128b = _mm_set_epi64x(CRC32_X95_MODG, CRC32_X159_MODG);
    const __m128i barrett = _mm_set_epi64x(CRC32_BARRETT_CONSTANT_2,
                                          CRC32_BARRETT_CONSTANT_1);
    __m128i v0, v1, v2, v3, v4, v5, v6, v7;
    __m128i x0 = _mm_cvtsi32_si128((int)crc);
    __m128i x1;

    if (len < 8*16) {
        v0 = _mm_xor_si128(_mm_loadu_si128((const void *)p), x0);
        if (len < 2*16) {
            p += 16;
            goto less_than_vl_remaining;
        }
        v1 = _mm_loadu_si128((const void *)(p + 16));
        if (len < 4*16) {
            p += 32;
            goto less_than_2vl_remaining;
        }
        v2 = _mm_loadu_si128((const void *)(p + 32));
        v3 = _mm_loadu_si128((const void *)(p + 48));
        p += 64;
    } else {
        v0 = _mm_xor_si128(_mm_loadu_si128((const void *)p), x0);
        v1 = _mm_loadu_si128((const void *)(p + 16));
        v2 = _mm_loadu_si128((const void *)(p + 32));
        v3 = _mm_loadu_si128((const void *)(p + 48));
        v4 = _mm_loadu_si128((const void *)(p + 64));
        v5 = _mm_loadu_si128((const void *)(p + 80));
        v6 = _mm_loadu_si128((const void *)(p + 96));
        v7 = _mm_loadu_si128((const void *)(p + 112));
        p += 8*16;

        while (len >= 16*16) {
            v0 = packit_crc_fold(v0, _mm_loadu_si128((const void *)(p +  0)), mults_8v);
            v1 = packit_crc_fold(v1, _mm_loadu_si128((const void *)(p + 16)), mults_8v);
            v2 = packit_crc_fold(v2, _mm_loadu_si128((const void *)(p + 32)), mults_8v);
            v3 = packit_crc_fold(v3, _mm_loadu_si128((const void *)(p + 48)), mults_8v);
            v4 = packit_crc_fold(v4, _mm_loadu_si128((const void *)(p + 64)), mults_8v);
            v5 = packit_crc_fold(v5, _mm_loadu_si128((const void *)(p + 80)), mults_8v);
            v6 = packit_crc_fold(v6, _mm_loadu_si128((const void *)(p + 96)), mults_8v);
            v7 = packit_crc_fold(v7, _mm_loadu_si128((const void *)(p + 112)), mults_8v);
            p += 8*16;
            len -= 8*16;
        }

        v0 = packit_crc_fold(v0, v4, mults_4v);
        v1 = packit_crc_fold(v1, v5, mults_4v);
        v2 = packit_crc_fold(v2, v6, mults_4v);
        v3 = packit_crc_fold(v3, v7, mults_4v);
        if (len & 64) {
            v0 = packit_crc_fold(v0, _mm_loadu_si128((const void *)(p +  0)), mults_4v);
            v1 = packit_crc_fold(v1, _mm_loadu_si128((const void *)(p + 16)), mults_4v);
            v2 = packit_crc_fold(v2, _mm_loadu_si128((const void *)(p + 32)), mults_4v);
            v3 = packit_crc_fold(v3, _mm_loadu_si128((const void *)(p + 48)), mults_4v);
            p += 64;
        }
    }
    v0 = packit_crc_fold(v0, v2, mults_2v);
    v1 = packit_crc_fold(v1, v3, mults_2v);
    if (len & 32) {
        v0 = packit_crc_fold(v0, _mm_loadu_si128((const void *)(p +  0)), mults_2v);
        v1 = packit_crc_fold(v1, _mm_loadu_si128((const void *)(p + 16)), mults_2v);
        p += 32;
    }
less_than_2vl_remaining:
    v0 = packit_crc_fold(v0, v1, mults_1v);
    if (len & 16) {
        v0 = packit_crc_fold(v0, _mm_loadu_si128((const void *)p), mults_1v);
        p += 16;
    }
less_than_vl_remaining:
    x0 = v0;
    len &= 15;
    if (len)
        x0 = packit_crc_fold_lessthan16(x0, p, len, mults_128b);

    /* Multiply by x^32 and reduce modulo G(x) (Barrett). */
    x0 = _mm_xor_si128(_mm_clmulepi64_si128(x0, mults_128b, 0x10),
                      _mm_bsrli_si128(x0, 8));
    x1 = _mm_clmulepi64_si128(x0, barrett, 0x00);
    x1 = _mm_clmulepi64_si128(x1, barrett, 0x10);
    x0 = _mm_xor_si128(x0, x1);
    return (uint32_t)_mm_extract_epi32(x0, 2);
}

/* ---- VPCLMULQDQ + AVX2: 256-bit vectors (libdeflate VL == 32 variant) ---- */

#define CRC32_X2079_MODG 0xce3371cb
#define CRC32_X2015_MODG 0xe95c1271
#define CRC32_X4127_MODG 0x1072db28
#define CRC32_X4063_MODG 0x0c30f51d

#define PACKIT_VP_TARGET __attribute__((target("vpclmulqdq,pclmul,avx2")))
#define PACKIT_VP_INLINE static inline __attribute__((always_inline)) PACKIT_VP_TARGET

PACKIT_VP_INLINE __m128i
packit_crc_fold128_vp(__m128i src, __m128i dst, __m128i mults)
{
    dst = _mm_xor_si128(dst, _mm_clmulepi64_si128(src, mults, 0x00));
    dst = _mm_xor_si128(dst, _mm_clmulepi64_si128(src, mults, 0x11));
    return dst;
}

PACKIT_VP_INLINE __m256i
packit_crc_fold256_vp(__m256i src, __m256i dst, __m256i mults)
{
    return _mm256_xor_si256(
        _mm256_xor_si256(dst, _mm256_clmulepi64_epi128(src, mults, 0x00)),
        _mm256_clmulepi64_epi128(src, mults, 0x11));
}

PACKIT_VP_INLINE __m128i
packit_crc_fold_lessthan16_vp(__m128i x, const uint8_t *p, size_t len, __m128i mults)
{
    __m128i lshift = _mm_loadu_si128((const void *)&packit_crc_shift_tab[len]);
    __m128i rshift = _mm_loadu_si128((const void *)&packit_crc_shift_tab[len + 16]);
    __m128i x0 = _mm_shuffle_epi8(x, lshift);
    __m128i x1 = _mm_blendv_epi8(_mm_shuffle_epi8(x, rshift),
                                _mm_loadu_si128((const void *)(p + len - 16)),
                                rshift);
    return packit_crc_fold128_vp(x0, x1, mults);
}

#define VL32LOAD(q) _mm256_loadu_si256((const void *)(q))

/* Precondition: len >= 16; p != NULL. */
static PACKIT_VP_TARGET uint32_t
packit_crc32_vpclmul_impl(uint32_t crc, const uint8_t *p, size_t len)
{
    const __m256i mults_8v = _mm256_set_epi64x(CRC32_X2015_MODG, CRC32_X2079_MODG,
                                               CRC32_X2015_MODG, CRC32_X2079_MODG);
    const __m256i mults_4v = _mm256_set_epi64x(CRC32_X991_MODG, CRC32_X1055_MODG,
                                               CRC32_X991_MODG, CRC32_X1055_MODG);
    const __m256i mults_2v = _mm256_set_epi64x(CRC32_X479_MODG, CRC32_X543_MODG,
                                               CRC32_X479_MODG, CRC32_X543_MODG);
    const __m256i mults_1v = _mm256_set_epi64x(CRC32_X223_MODG, CRC32_X287_MODG,
                                               CRC32_X223_MODG, CRC32_X287_MODG);
    const __m128i mults_128b = _mm_set_epi64x(CRC32_X95_MODG, CRC32_X159_MODG);
    const __m128i barrett = _mm_set_epi64x(CRC32_BARRETT_CONSTANT_2,
                                          CRC32_BARRETT_CONSTANT_1);
    __m256i v0, v1, v2, v3, v4, v5, v6, v7;
    __m128i x0 = _mm_cvtsi32_si128((int)crc);
    __m128i x1;

    if (len < 8*32) {
        if (len < 32) {
            /* 16 <= len < 32: 128-bit instructions only. */
            x0 = _mm_xor_si128(_mm_loadu_si128((const void *)p), x0);
            p += 16;
            goto less_than_16_remaining;
        }
        v0 = _mm256_xor_si256(VL32LOAD(p), _mm256_zextsi128_si256(x0));
        if (len < 2*32) {
            p += 32;
            goto less_than_vl_remaining;
        }
        v1 = VL32LOAD(p + 32);
        if (len < 4*32) {
            p += 64;
            goto less_than_2vl_remaining;
        }
        v2 = VL32LOAD(p + 64);
        v3 = VL32LOAD(p + 96);
        p += 4*32;
    } else {
        if (len > 65536 && ((uintptr_t)p & 31)) {
            /* Align p to 32 bytes for large inputs. */
            size_t align = -(uintptr_t)p & 31;

            len -= align;
            x0 = _mm_xor_si128(_mm_loadu_si128((const void *)p), x0);
            p += 16;
            if (align & 15) {
                x0 = packit_crc_fold_lessthan16_vp(x0, p, align & 15, mults_128b);
                p += align & 15;
                align &= ~(size_t)15;
            }
            while (align) {
                x0 = packit_crc_fold128_vp(x0, _mm_loadu_si128((const void *)p), mults_128b);
                p += 16;
                align -= 16;
            }
            v0 = _mm256_zextsi128_si256(x0);
            v0 = _mm256_inserti128_si256(v0, _mm_loadu_si128((const void *)p), 1);
            p -= 16;
        } else {
            v0 = _mm256_xor_si256(VL32LOAD(p), _mm256_zextsi128_si256(x0));
        }
        v1 = VL32LOAD(p + 1*32);
        v2 = VL32LOAD(p + 2*32);
        v3 = VL32LOAD(p + 3*32);
        v4 = VL32LOAD(p + 4*32);
        v5 = VL32LOAD(p + 5*32);
        v6 = VL32LOAD(p + 6*32);
        v7 = VL32LOAD(p + 7*32);
        p += 8*32;

        while (len >= 16*32) {
            v0 = packit_crc_fold256_vp(v0, VL32LOAD(p + 0*32), mults_8v);
            v1 = packit_crc_fold256_vp(v1, VL32LOAD(p + 1*32), mults_8v);
            v2 = packit_crc_fold256_vp(v2, VL32LOAD(p + 2*32), mults_8v);
            v3 = packit_crc_fold256_vp(v3, VL32LOAD(p + 3*32), mults_8v);
            v4 = packit_crc_fold256_vp(v4, VL32LOAD(p + 4*32), mults_8v);
            v5 = packit_crc_fold256_vp(v5, VL32LOAD(p + 5*32), mults_8v);
            v6 = packit_crc_fold256_vp(v6, VL32LOAD(p + 6*32), mults_8v);
            v7 = packit_crc_fold256_vp(v7, VL32LOAD(p + 7*32), mults_8v);
            p += 8*32;
            len -= 8*32;
        }

        v0 = packit_crc_fold256_vp(v0, v4, mults_4v);
        v1 = packit_crc_fold256_vp(v1, v5, mults_4v);
        v2 = packit_crc_fold256_vp(v2, v6, mults_4v);
        v3 = packit_crc_fold256_vp(v3, v7, mults_4v);
        if (len & (4*32)) {
            v0 = packit_crc_fold256_vp(v0, VL32LOAD(p + 0*32), mults_4v);
            v1 = packit_crc_fold256_vp(v1, VL32LOAD(p + 1*32), mults_4v);
            v2 = packit_crc_fold256_vp(v2, VL32LOAD(p + 2*32), mults_4v);
            v3 = packit_crc_fold256_vp(v3, VL32LOAD(p + 3*32), mults_4v);
            p += 4*32;
        }
    }
    v0 = packit_crc_fold256_vp(v0, v2, mults_2v);
    v1 = packit_crc_fold256_vp(v1, v3, mults_2v);
    if (len & (2*32)) {
        v0 = packit_crc_fold256_vp(v0, VL32LOAD(p + 0*32), mults_2v);
        v1 = packit_crc_fold256_vp(v1, VL32LOAD(p + 1*32), mults_2v);
        p += 2*32;
    }
less_than_2vl_remaining:
    v0 = packit_crc_fold256_vp(v0, v1, mults_1v);
    if (len & 32) {
        v0 = packit_crc_fold256_vp(v0, VL32LOAD(p), mults_1v);
        p += 32;
    }
less_than_vl_remaining:
    x0 = packit_crc_fold128_vp(_mm256_extracti128_si256(v0, 0),
                               _mm256_extracti128_si256(v0, 1), mults_128b);
    if (len & 16) {
        x0 = packit_crc_fold128_vp(x0, _mm_loadu_si128((const void *)p), mults_128b);
        p += 16;
    }
less_than_16_remaining:
    len &= 15;
    if (len)
        x0 = packit_crc_fold_lessthan16_vp(x0, p, len, mults_128b);

    x0 = _mm_xor_si128(_mm_clmulepi64_si128(x0, mults_128b, 0x10),
                      _mm_bsrli_si128(x0, 8));
    x1 = _mm_clmulepi64_si128(x0, barrett, 0x00);
    x1 = _mm_clmulepi64_si128(x1, barrett, 0x10);
    x0 = _mm_xor_si128(x0, x1);
    return (uint32_t)_mm_extract_epi32(x0, 2);
}

uint32_t packit_crc32_vpclmul(uint32_t crc, uint8_t *p, size_t len)
{
    return packit_crc32_vpclmul_impl(crc, (const uint8_t *)p, len);
}

int packit_crc32_have_vpclmul(void)
{
    __builtin_cpu_init();
    return __builtin_cpu_supports("vpclmulqdq") && __builtin_cpu_supports("pclmul")
        && __builtin_cpu_supports("avx2");
}

/* ---- VPCLMULQDQ + AVX512VL: 512-bit vectors (libdeflate VL == 64) ---- */

#define PACKIT_VL64_TARGET __attribute__((target("vpclmulqdq,pclmul,avx512bw,avx512vl")))
#define PACKIT_VL64_INLINE static inline __attribute__((always_inline)) PACKIT_VL64_TARGET

PACKIT_VL64_INLINE __m128i
packit_crc_fold128_vl64(__m128i src, __m128i dst, __m128i mults)
{
    dst = _mm_xor_si128(dst, _mm_clmulepi64_si128(src, mults, 0x00));
    dst = _mm_xor_si128(dst, _mm_clmulepi64_si128(src, mults, 0x11));
    return dst;
}

PACKIT_VL64_INLINE __m256i
packit_crc_fold256_vl64(__m256i src, __m256i dst, __m256i mults)
{
    return _mm256_ternarylogic_epi32(
            _mm256_clmulepi64_epi128(src, mults, 0x00),
            _mm256_clmulepi64_epi128(src, mults, 0x11),
            dst,
            0x96);
}

PACKIT_VL64_INLINE __m512i
packit_crc_fold512_vl64(__m512i src, __m512i dst, __m512i mults)
{
    return _mm512_ternarylogic_epi32(
            _mm512_clmulepi64_epi128(src, mults, 0x00),
            _mm512_clmulepi64_epi128(src, mults, 0x11),
            dst,
            0x96);
}

PACKIT_VL64_INLINE __m128i
packit_crc_fold_lessthan16_vl64(__m128i x, const uint8_t *p, size_t len, __m128i mults)
{
    __m128i lshift = _mm_loadu_si128((const void *)&packit_crc_shift_tab[len]);
    __m128i rshift = _mm_loadu_si128((const void *)&packit_crc_shift_tab[len + 16]);
    __m128i x0 = _mm_shuffle_epi8(x, lshift);
    __m128i x1 = _mm_blendv_epi8(_mm_shuffle_epi8(x, rshift),
                                _mm_loadu_si128((const void *)(p + len - 16)),
                                rshift);
    return packit_crc_fold128_vl64(x0, x1, mults);
}

#define VL64LOAD(q) _mm512_loadu_si512((const void *)(q))

/* Precondition: len >= 16; p != NULL. */
static PACKIT_VL64_TARGET uint32_t
packit_crc32_vpclmul512_impl(uint32_t crc, const uint8_t *p, size_t len)
{
    const __m512i mults_8v = _mm512_set_epi64(CRC32_X4063_MODG, CRC32_X4127_MODG,
                                              CRC32_X4063_MODG, CRC32_X4127_MODG,
                                              CRC32_X4063_MODG, CRC32_X4127_MODG,
                                              CRC32_X4063_MODG, CRC32_X4127_MODG);
    const __m512i mults_4v = _mm512_set_epi64(CRC32_X2015_MODG, CRC32_X2079_MODG,
                                              CRC32_X2015_MODG, CRC32_X2079_MODG,
                                              CRC32_X2015_MODG, CRC32_X2079_MODG,
                                              CRC32_X2015_MODG, CRC32_X2079_MODG);
    const __m512i mults_2v = _mm512_set_epi64(CRC32_X991_MODG, CRC32_X1055_MODG,
                                              CRC32_X991_MODG, CRC32_X1055_MODG,
                                              CRC32_X991_MODG, CRC32_X1055_MODG,
                                              CRC32_X991_MODG, CRC32_X1055_MODG);
    const __m512i mults_1v = _mm512_set_epi64(CRC32_X479_MODG, CRC32_X543_MODG,
                                              CRC32_X479_MODG, CRC32_X543_MODG,
                                              CRC32_X479_MODG, CRC32_X543_MODG,
                                              CRC32_X479_MODG, CRC32_X543_MODG);
    const __m128i mults_128b = _mm_set_epi64x(CRC32_X95_MODG, CRC32_X159_MODG);
    const __m128i barrett = _mm_set_epi64x(CRC32_BARRETT_CONSTANT_2,
                                          CRC32_BARRETT_CONSTANT_1);
    __m512i v0, v1, v2, v3, v4, v5, v6, v7;
    __m256i y0;
    __m128i x0 = _mm_cvtsi32_si128((int)crc);
    __m128i x1;

    if (len < 8*64) {
        if (len < 64) {
            if (len < 16) {
                /* Caller guards len >= 16; keep the function self-contained. */
                return crc;
            }
            x0 = _mm_xor_si128(_mm_loadu_si128((const void *)p), x0);
            if (len >= 32) {
                x0 = packit_crc_fold128_vl64(x0, _mm_loadu_si128((const void *)(p + 16)),
                                              mults_128b);
                if (len >= 48)
                    x0 = packit_crc_fold128_vl64(x0, _mm_loadu_si128((const void *)(p + 32)),
                                                  mults_128b);
            }
            p += len & ~(size_t)15;
            goto less_than_16_remaining;
        }
        v0 = _mm512_xor_si512(VL64LOAD(p), _mm512_zextsi128_si512(x0));
        if (len < 2*64) {
            p += 64;
            goto less_than_vl_remaining;
        }
        v1 = VL64LOAD(p + 64);
        if (len < 4*64) {
            p += 2*64;
            goto less_than_2vl_remaining;
        }
        v2 = VL64LOAD(p + 2*64);
        v3 = VL64LOAD(p + 3*64);
        p += 4*64;
    } else {
        if (len > 65536 && ((uintptr_t)p & 63)) {
            size_t align = -(uintptr_t)p & 63;

            len -= align;
            x0 = _mm_xor_si128(_mm_loadu_si128((const void *)p), x0);
            p += 16;
            if (align & 15) {
                x0 = packit_crc_fold_lessthan16_vl64(x0, p, align & 15, mults_128b);
                p += align & 15;
                align &= ~(size_t)15;
            }
            while (align) {
                x0 = packit_crc_fold128_vl64(x0, _mm_loadu_si128((const void *)p), mults_128b);
                p += 16;
                align -= 16;
            }
            v0 = _mm512_zextsi128_si512(x0);
            v0 = _mm512_inserti32x4(v0, _mm_loadu_si128((const void *)p), 1);
            v0 = _mm512_inserti64x4(v0, _mm256_loadu_si256((const void *)(p + 16)), 1);
            p -= 16;
        } else {
            v0 = _mm512_xor_si512(VL64LOAD(p), _mm512_zextsi128_si512(x0));
        }
        v1 = VL64LOAD(p + 1*64);
        v2 = VL64LOAD(p + 2*64);
        v3 = VL64LOAD(p + 3*64);
        v4 = VL64LOAD(p + 4*64);
        v5 = VL64LOAD(p + 5*64);
        v6 = VL64LOAD(p + 6*64);
        v7 = VL64LOAD(p + 7*64);
        p += 8*64;

        while (len >= 16*64) {
            v0 = packit_crc_fold512_vl64(v0, VL64LOAD(p + 0*64), mults_8v);
            v1 = packit_crc_fold512_vl64(v1, VL64LOAD(p + 1*64), mults_8v);
            v2 = packit_crc_fold512_vl64(v2, VL64LOAD(p + 2*64), mults_8v);
            v3 = packit_crc_fold512_vl64(v3, VL64LOAD(p + 3*64), mults_8v);
            v4 = packit_crc_fold512_vl64(v4, VL64LOAD(p + 4*64), mults_8v);
            v5 = packit_crc_fold512_vl64(v5, VL64LOAD(p + 5*64), mults_8v);
            v6 = packit_crc_fold512_vl64(v6, VL64LOAD(p + 6*64), mults_8v);
            v7 = packit_crc_fold512_vl64(v7, VL64LOAD(p + 7*64), mults_8v);
            p += 8*64;
            len -= 8*64;
        }

        v0 = packit_crc_fold512_vl64(v0, v4, mults_4v);
        v1 = packit_crc_fold512_vl64(v1, v5, mults_4v);
        v2 = packit_crc_fold512_vl64(v2, v6, mults_4v);
        v3 = packit_crc_fold512_vl64(v3, v7, mults_4v);
        if (len & (4*64)) {
            v0 = packit_crc_fold512_vl64(v0, VL64LOAD(p + 0*64), mults_4v);
            v1 = packit_crc_fold512_vl64(v1, VL64LOAD(p + 1*64), mults_4v);
            v2 = packit_crc_fold512_vl64(v2, VL64LOAD(p + 2*64), mults_4v);
            v3 = packit_crc_fold512_vl64(v3, VL64LOAD(p + 3*64), mults_4v);
            p += 4*64;
        }
    }
    v0 = packit_crc_fold512_vl64(v0, v2, mults_2v);
    v1 = packit_crc_fold512_vl64(v1, v3, mults_2v);
    if (len & (2*64)) {
        v0 = packit_crc_fold512_vl64(v0, VL64LOAD(p + 0*64), mults_2v);
        v1 = packit_crc_fold512_vl64(v1, VL64LOAD(p + 1*64), mults_2v);
        p += 2*64;
    }
less_than_2vl_remaining:
    v0 = packit_crc_fold512_vl64(v0, v1, mults_1v);
    if (len & 64) {
        v0 = packit_crc_fold512_vl64(v0, VL64LOAD(p), mults_1v);
        p += 64;
    }
less_than_vl_remaining:
    {
        const __m256i mults_256b = _mm256_set_epi64x(CRC32_X223_MODG, CRC32_X287_MODG,
                                                     CRC32_X223_MODG, CRC32_X287_MODG);
        y0 = packit_crc_fold256_vl64(_mm512_extracti64x4_epi64(v0, 0),
                                     _mm512_extracti64x4_epi64(v0, 1),
                                     mults_256b);
        if (len & 32) {
            y0 = packit_crc_fold256_vl64(y0, _mm256_loadu_si256((const void *)p),
                                         mults_256b);
            p += 32;
        }
        x0 = packit_crc_fold128_vl64(_mm256_extracti128_si256(y0, 0),
                                     _mm256_extracti128_si256(y0, 1), mults_128b);
        if (len & 16) {
            x0 = packit_crc_fold128_vl64(x0, _mm_loadu_si128((const void *)p), mults_128b);
            p += 16;
        }
    }
less_than_16_remaining:
    len &= 15;
    if (len)
        x0 = packit_crc_fold_lessthan16_vl64(x0, p, len, mults_128b);

    x0 = _mm_xor_si128(_mm_clmulepi64_si128(x0, mults_128b, 0x10),
                      _mm_bsrli_si128(x0, 8));
    x1 = _mm_clmulepi64_si128(x0, barrett, 0x00);
    x1 = _mm_clmulepi64_si128(x1, barrett, 0x10);
    x0 = _mm_xor_si128(x0, x1);
    return (uint32_t)_mm_extract_epi32(x0, 2);
}

uint32_t packit_crc32_vpclmul512(uint32_t crc, uint8_t *p, size_t len)
{
    return packit_crc32_vpclmul512_impl(crc, (const uint8_t *)p, len);
}

int packit_crc32_have_vpclmul512(void)
{
    __builtin_cpu_init();
    return __builtin_cpu_supports("vpclmulqdq") && __builtin_cpu_supports("pclmul")
        && __builtin_cpu_supports("avx512f") && __builtin_cpu_supports("avx512bw")
        && __builtin_cpu_supports("avx512vl");
}

/* Non-const parameter to match Nim's `ptr byte` importc declaration. */
uint32_t packit_crc32_pclmul(uint32_t crc, uint8_t *p, size_t len)
{
    return packit_crc32_pclmul_impl(crc, (const uint8_t *)p, len);
}

int packit_crc32_have_pclmul(void)
{
#if defined(__GNUC__) || defined(__clang__)
    __builtin_cpu_init();
    return __builtin_cpu_supports("pclmul") && __builtin_cpu_supports("sse4.1");
#else
    return 0;
#endif
}
""".}

  proc packitCrc32HavePclmul(): cint {.importc: "packit_crc32_have_pclmul".}
  proc packitCrc32Pclmul(crc: uint32; p: ptr byte; len: csize_t): uint32
    {.importc: "packit_crc32_pclmul".}

  proc packitCrc32HaveVpclmul(): cint {.importc: "packit_crc32_have_vpclmul".}
  proc packitCrc32Vpclmul(crc: uint32; p: ptr byte; len: csize_t): uint32
    {.importc: "packit_crc32_vpclmul".}

  proc packitCrc32HaveVpclmul512(): cint {.importc: "packit_crc32_have_vpclmul512".}
  proc packitCrc32Vpclmul512(crc: uint32; p: ptr byte; len: csize_t): uint32
    {.importc: "packit_crc32_vpclmul512".}

  let pclmulReady = packitCrc32HavePclmul() != 0
  let vpclmulReady = pclmulReady and packitCrc32HaveVpclmul() != 0
  let vpclmul512Ready = vpclmulReady and packitCrc32HaveVpclmul512() != 0

{.push checks: off, stacktrace: off, raises: [].}

proc crc32HardwareAvailable*(): bool {.gcsafe, inline.} =
  ## True when a hardware CRC32 path is usable on this host.
  when PclmulSupported:
    pclmulReady
  else:
    false

proc crc32HardwareFeed*(c: uint32; data: openArray[byte]): uint32
    {.gcsafe, inline.} =
  ## Continue a raw (unfinalized) CRC32 state with the hardware path.
  ## Only valid when `crc32HardwareAvailable()` is true and
  ## `data.len >= 16`; otherwise returns `c` unchanged.
  when PclmulSupported:
    if pclmulReady and data.len >= 16:
      if vpclmul512Ready:
        return packitCrc32Vpclmul512(c, unsafeAddr data[0], csize_t(data.len))
      if vpclmulReady:
        return packitCrc32Vpclmul(c, unsafeAddr data[0], csize_t(data.len))
      # Raw state in, raw state out (same convention as crc32Feed);
      # the public crc32()/crc32Update() invert around it.
      return packitCrc32Pclmul(c, unsafeAddr data[0], csize_t(data.len))
    c
  else:
    c

proc crc32HardwareFeed512*(c: uint32; data: openArray[byte]): uint32 {.gcsafe, inline.} =
  ## Forces the 512-bit VPCLMULQDQ+AVX512 kernel (tests/oracle).
  when PclmulSupported:
    if vpclmul512Ready and data.len >= 16:
      return packitCrc32Vpclmul512(c, unsafeAddr data[0], csize_t(data.len))
    c
  else:
    c

proc crc32HardwareFeed256*(c: uint32; data: openArray[byte]): uint32 {.gcsafe, inline.} =
  ## Forces the 256-bit VPCLMULQDQ+AVX2 kernel (tests/oracle).
  when PclmulSupported:
    if vpclmulReady and data.len >= 16:
      return packitCrc32Vpclmul(c, unsafeAddr data[0], csize_t(data.len))
    c
  else:
    c

proc crc32HardwareFeed128*(c: uint32; data: openArray[byte]): uint32 {.gcsafe, inline.} =
  ## Same as `crc32HardwareFeed` but forces the 128-bit PCLMULQDQ kernel
  ## (used by tests to cover it on hosts that prefer VPCLMULQDQ).
  when PclmulSupported:
    if pclmulReady and data.len >= 16:
      return packitCrc32Pclmul(c, unsafeAddr data[0], csize_t(data.len))
    c
  else:
    c

proc crc32VpclmulAvailable*(): bool {.gcsafe, inline.} =
  ## True when the 256-bit VPCLMULQDQ+AVX2 kernel is available.
  when PclmulSupported:
    vpclmulReady
  else:
    false

proc crc32Vpclmul512Available*(): bool {.gcsafe, inline.} =
  ## True when the 512-bit VPCLMULQDQ+AVX512 kernel is selected.
  when PclmulSupported:
    vpclmul512Ready
  else:
    false
{.pop.}
