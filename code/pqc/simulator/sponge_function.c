/*
 * Keccak 海绵函数：SHA3-256、SHA3-512、SHAKE128、SHAKE256（FIPS 202）
 * Copyright (c) 2026 苏州垣易科技有限公司（YuanGrid）
 */
#include <string.h>
#include "sponge_function.h"

static const uint64_t round_constant[24] = {
    0x0000000000000001ULL, 0x0000000000008082ULL, 0x800000000000808aULL, 0x8000000080008000ULL,
    0x000000000000808bULL, 0x0000000080000001ULL, 0x8000000080008081ULL, 0x8000000000008009ULL,
    0x000000000000008aULL, 0x0000000000000088ULL, 0x0000000080008009ULL, 0x000000008000000aULL,
    0x000000008000808bULL, 0x800000000000008bULL, 0x8000000000008089ULL, 0x8000000000008003ULL,
    0x8000000000008002ULL, 0x8000000000000080ULL, 0x000000000000800aULL, 0x800000008000000aULL,
    0x8000000080008081ULL, 0x8000000000008080ULL, 0x0000000080000001ULL, 0x8000000080008008ULL,
};

/* ρ 步的循环移位量和 π 步的 lane 顺序（沿 π 置换的轨迹排列） */
static const unsigned int rho_offset[24] = {
    1, 3, 6, 10, 15, 21, 28, 36, 45, 55, 2, 14, 27, 41, 56, 8, 25, 43, 62, 18, 39, 61, 20, 44,
};
static const unsigned int pi_lane[24] = {
    10, 7, 11, 17, 18, 3, 5, 16, 8, 21, 24, 4, 15, 23, 19, 13, 12, 2, 20, 14, 22, 9, 6, 1,
};

static inline uint64_t rotate_left(uint64_t x, unsigned int n)
{
    return (x << n) | (x >> (64 - n));
}

void keccak_permute(uint64_t a[25])
{
    uint64_t c[5], t;
    unsigned int round, i, j;

    for (round = 0; round < 24; round++) {
        /* θ */
        for (i = 0; i < 5; i++)
            c[i] = a[i] ^ a[i + 5] ^ a[i + 10] ^ a[i + 15] ^ a[i + 20];
        for (i = 0; i < 5; i++) {
            t = c[(i + 4) % 5] ^ rotate_left(c[(i + 1) % 5], 1);
            for (j = 0; j < 25; j += 5)
                a[j + i] ^= t;
        }
        /* ρ 和 π */
        t = a[1];
        for (i = 0; i < 24; i++) {
            j = pi_lane[i];
            c[0] = a[j];
            a[j] = rotate_left(t, rho_offset[i]);
            t = c[0];
        }
        /* χ */
        for (j = 0; j < 25; j += 5) {
            for (i = 0; i < 5; i++)
                c[i] = a[j + i];
            for (i = 0; i < 5; i++)
                a[j + i] ^= ~c[(i + 1) % 5] & c[(i + 2) % 5];
        }
        /* ι */
        a[0] ^= round_constant[round];
    }
}

/* 第 pos 个字节在 lane 里的位置：lane 按小端存放（FIPS 202 的比特顺序） */
static inline void xor_byte(struct sponge_state *s, unsigned int pos, uint8_t v)
{
    s->lane[pos / 8] ^= (uint64_t)v << (8 * (pos % 8));
}

static inline uint8_t get_byte(const struct sponge_state *s, unsigned int pos)
{
    return (uint8_t)(s->lane[pos / 8] >> (8 * (pos % 8)));
}

void sponge_init(struct sponge_state *s, unsigned int rate, uint8_t suffix)
{
    memset(s, 0, sizeof(*s));
    s->rate = rate;
    s->suffix = suffix;
}

void sponge_absorb(struct sponge_state *s, const uint8_t *in, size_t len)
{
    while (len > 0) {
        xor_byte(s, s->offset++, *in++);
        len--;
        if (s->offset == s->rate) {
            keccak_permute(s->lane);
            s->offset = 0;
        }
    }
}

void sponge_squeeze(struct sponge_state *s, uint8_t *out, size_t len)
{
    if (!s->squeezing) {
        /* 填充：后缀 + pad10*1 */
        xor_byte(s, s->offset, s->suffix);
        xor_byte(s, s->rate - 1, 0x80);
        keccak_permute(s->lane);
        s->offset = 0;
        s->squeezing = 1;
    }
    while (len > 0) {
        if (s->offset == s->rate) {
            keccak_permute(s->lane);
            s->offset = 0;
        }
        *out++ = get_byte(s, s->offset++);
        len--;
    }
}

void sponge_wipe(struct sponge_state *s)
{
    volatile uint8_t *p = (volatile uint8_t *)s;
    size_t i;

    for (i = 0; i < sizeof(*s); i++)
        p[i] = 0;
}

static void one_shot(uint8_t *out, size_t outlen, const uint8_t *in, size_t len,
                     unsigned int rate, uint8_t suffix)
{
    struct sponge_state s;

    sponge_init(&s, rate, suffix);
    sponge_absorb(&s, in, len);
    sponge_squeeze(&s, out, outlen);
    sponge_wipe(&s);
}

void sha3_256(uint8_t out[32], const uint8_t *in, size_t len)
{
    one_shot(out, 32, in, len, SPONGE_RATE_SHA3_256, 0x06);
}

void sha3_512(uint8_t out[64], const uint8_t *in, size_t len)
{
    one_shot(out, 64, in, len, SPONGE_RATE_SHA3_512, 0x06);
}

void shake256(uint8_t *out, size_t outlen, const uint8_t *in, size_t len)
{
    one_shot(out, outlen, in, len, SPONGE_RATE_SHAKE256, 0x1f);
}
