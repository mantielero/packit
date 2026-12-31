## Hardware-accelerated CRC-64/XZ (ECMA-182 reflected) with runtime detection.
##
## x86_64 (GCC/Clang): CLMUL folding with PCLMULQDQ + SSSE3/SSE4.1, adapted
## from XZ Utils' `src/liblzma/check/crc_x86_clmul.h` (CRC64 path):
##
##   Copyright 2025 Lasse Collin
##   Copyright 2025 Ilya Kurdyukov
##   SPDX-License-Identifier: 0BSD
##
## Permission to use, copy, modify, and/or distribute this software for any
## purpose with or without fee is hereby granted.
##
## THE SOFTWARE IS PROVIDED "AS IS" AND THE AUTHOR DISCLAIMS ALL WARRANTIES
## WITH REGARD TO THIS SOFTWARE INCLUDING ALL IMPLIED WARRANTIES OF
## MERCHANTABILITY AND FITNESS.
##
## The function accepts and returns the same raw unfinalized state convention
## as `crc64Feed` (the public liblzma entry point complements once on entry
## and exit). Availability is checked at runtime; callers fall back to the
## portable slicing-by-8 path for short inputs or when unavailable. Other
## targets (ARM, MSVC, non-x86) keep the portable fallback.

const Crc64ClmulSupported* = defined(amd64) and (defined(gcc) or defined(clang))

when Crc64ClmulSupported:
  {.emit: """
#include <stdint.h>
#include <stddef.h>
#include <string.h>
#include <immintrin.h>

#define PACKIT_CRC64_ATTR \
    __attribute__((__target__("ssse3,sse4.1,pclmul")))

static const uint8_t packit_crc64_vmasks[64] = {
    0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00,
    0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00,
    0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF,
    0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF,
    0x00, 0x01, 0x02, 0x03, 0x04, 0x05, 0x06, 0x07,
    0x08, 0x09, 0x0A, 0x0B, 0x0C, 0x0D, 0x0E, 0x0F,
    0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF,
    0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF,
};

static inline uint16_t packit_crc64_read16le(const uint8_t *p)
{
    uint16_t v;
    memcpy(&v, p, sizeof(v));
    return v;
}

static inline uint32_t packit_crc64_read32le(const uint8_t *p)
{
    uint32_t v;
    memcpy(&v, p, sizeof(v));
    return v;
}

static inline uint64_t packit_crc64_read64le(const uint8_t *p)
{
    uint64_t v;
    memcpy(&v, p, sizeof(v));
    return v;
}

static PACKIT_CRC64_ATTR inline __m128i
packit_crc64_load128(const uint8_t *p)
{
    return _mm_loadu_si128((const __m128i *)p);
}

static PACKIT_CRC64_ATTR inline __m128i
packit_crc64_keep_high_bytes(__m128i v, size_t count)
{
    return _mm_and_si128(packit_crc64_load128(packit_crc64_vmasks + count), v);
}

static PACKIT_CRC64_ATTR inline __m128i
packit_crc64_shift_left(__m128i v, size_t amount)
{
    return _mm_shuffle_epi8(v, packit_crc64_load128(
        packit_crc64_vmasks + 32 - amount));
}

static PACKIT_CRC64_ATTR inline __m128i
packit_crc64_shift_right(__m128i v, size_t amount)
{
    return _mm_shuffle_epi8(v, packit_crc64_load128(
        packit_crc64_vmasks + 32 + amount));
}

static PACKIT_CRC64_ATTR inline __m128i
packit_crc64_fold(__m128i v, __m128i k)
{
    __m128i a = _mm_clmulepi64_si128(v, k, 0x00);
    __m128i b = _mm_clmulepi64_si128(v, k, 0x11);
    return _mm_xor_si128(a, b);
}

static PACKIT_CRC64_ATTR inline __m128i
packit_crc64_fold_xor(__m128i v, __m128i k, const uint8_t *buf)
{
    return _mm_xor_si128(packit_crc64_load128(buf), packit_crc64_fold(v, k));
}

/* Finalized CRC64 in/out (same convention as lzma_crc64). */
static PACKIT_CRC64_ATTR uint64_t
packit_crc64_clmul_impl(uint64_t crc, const uint8_t *buf, size_t size)
{
    if (size == 0)
        return crc;

    const __m128i fold512 = _mm_set_epi64x(
        (int64_t)0x081f6054a7842df4, (int64_t)0x6ae3efbb9dd441f3);
    const __m128i fold128 = _mm_set_epi64x(
        (int64_t)0xdabe95afc7875f40, (int64_t)0xe05dd497ca393ae4);
    const __m128i mu_p = _mm_set_epi64x(
        (int64_t)0x9c3e466c172963d5, (int64_t)0x92d8af2baf0e1e84);

    __m128i v0, v1, v2, v3;

    crc = ~crc;

    if (size < 8) {
        uint64_t x = crc;
        size_t i = 0;

        if (size & 4) {
            x ^= packit_crc64_read32le(buf);
            buf += 4;
            i = 32;
        }
        if (size & 2) {
            x ^= (uint64_t)packit_crc64_read16le(buf) << i;
            buf += 2;
            i += 16;
        }
        if (size & 1)
            x ^= (uint64_t)*buf << i;

        v0 = _mm_cvtsi64_si128((int64_t)x);
        v0 = packit_crc64_shift_left(v0, 8 - size);
    } else if (size < 16) {
        v0 = _mm_cvtsi64_si128((int64_t)(crc ^ packit_crc64_read64le(buf)));
        size -= 8;
        if (size > 0) {
            const size_t padding = 8 - size;
            uint64_t high = packit_crc64_read64le(buf + size) >> (padding * 8);
            v0 = _mm_insert_epi64(v0, (int64_t)high, 1);
            v0 = packit_crc64_shift_left(v0, padding);
            v1 = _mm_srli_si128(v0, 8);
            v0 = _mm_clmulepi64_si128(v0, fold128, 0x10);
            v0 = _mm_xor_si128(v0, v1);
        }
    } else {
        v0 = _mm_cvtsi64_si128((int64_t)crc);
        v0 = _mm_xor_si128(v0, packit_crc64_load128(buf));
        buf += 16;
        size -= 16;

        if (size >= 48) {
            v1 = packit_crc64_load128(buf);
            v2 = packit_crc64_load128(buf + 16);
            v3 = packit_crc64_load128(buf + 32);
            buf += 48;
            size -= 48;

            while (size >= 64) {
                v0 = packit_crc64_fold_xor(v0, fold512, buf);
                v1 = packit_crc64_fold_xor(v1, fold512, buf + 16);
                v2 = packit_crc64_fold_xor(v2, fold512, buf + 32);
                v3 = packit_crc64_fold_xor(v3, fold512, buf + 48);
                buf += 64;
                size -= 64;
            }

            v0 = _mm_xor_si128(v1, packit_crc64_fold(v0, fold128));
            v0 = _mm_xor_si128(v2, packit_crc64_fold(v0, fold128));
            v0 = _mm_xor_si128(v3, packit_crc64_fold(v0, fold128));
        }

        while (size >= 16) {
            v0 = packit_crc64_fold_xor(v0, fold128, buf);
            buf += 16;
            size -= 16;
        }

        if (size > 0) {
            v1 = packit_crc64_load128(buf + size - 16);
            v1 = packit_crc64_keep_high_bytes(v1, size);
            v1 = _mm_or_si128(v1, packit_crc64_shift_right(v0, size));
            v0 = packit_crc64_shift_left(v0, 16 - size);
            v0 = _mm_xor_si128(v1, packit_crc64_fold(v0, fold128));
        }

        v1 = _mm_srli_si128(v0, 8);
        v0 = _mm_clmulepi64_si128(v0, fold128, 0x10);
        v0 = _mm_xor_si128(v0, v1);
    }

    v1 = _mm_clmulepi64_si128(v0, mu_p, 0x10);
    v2 = _mm_slli_si128(v1, 8);
    v1 = _mm_clmulepi64_si128(v1, mu_p, 0x00);
    v0 = _mm_xor_si128(v0, v2);
    v0 = _mm_xor_si128(v0, v1);
    return ~(uint64_t)_mm_extract_epi64(v0, 1);
}

uint64_t packit_crc64_clmul(uint64_t crc, const uint8_t *buf, size_t size)
{
    return packit_crc64_clmul_impl(crc, buf, size);
}

int packit_crc64_have_clmul(void)
{
#if defined(__GNUC__) || defined(__clang__)
    __builtin_cpu_init();
    return __builtin_cpu_supports("pclmul")
        && __builtin_cpu_supports("ssse3")
        && __builtin_cpu_supports("sse4.1");
#else
    return 0;
#endif
}
""".}

  proc packitCrc64HaveClmul(): cint {.importc: "packit_crc64_have_clmul".}
  proc packitCrc64Clmul(crc: uint64; p: ptr byte; len: csize_t): uint64
    {.importc: "packit_crc64_clmul".}

  let crc64ClmulReady = packitCrc64HaveClmul() != 0

{.push checks: off, stacktrace: off, raises: [].}

proc crc64HardwareAvailable*(): bool {.gcsafe, inline.} =
  ## True when the CLMUL CRC-64 path is usable on this host.
  when Crc64ClmulSupported:
    crc64ClmulReady
  else:
    false

proc crc64HardwareFeed*(state: uint64; data: openArray[byte]): uint64
    {.gcsafe, inline.} =
  ## Continue a raw (unfinalized) CRC-64 state with the hardware path.
  ## Only valid when `crc64HardwareAvailable()` is true and `data.len > 0`;
  ## otherwise returns `state` unchanged.
  when Crc64ClmulSupported:
    if crc64ClmulReady and data.len > 0:
      # C entry point uses the finalized convention; convert around it.
      return not packitCrc64Clmul(not state, unsafeAddr data[0],
                                  csize_t(data.len))
    state
  else:
    state
{.pop.}
