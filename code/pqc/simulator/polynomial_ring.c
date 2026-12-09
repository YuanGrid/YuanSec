/*
 * ML-KEM 的多项式环运算（FIPS 203 第 4 节）
 * Copyright (c) 2026 苏州垣易科技有限公司（YuanGrid）
 */
#include <string.h>
#include "polynomial_ring.h"
#include "sponge_function.h"

/* ζ^BitRev7(i) mod q，ζ = 17（FIPS 203 附录 A） */
static const uint16_t zeta[128] = {
       1, 1729, 2580, 3289, 2642,  630, 1897,  848, 1062, 1919,  193,  797, 2786, 3260,  569, 1746,
     296, 2447, 1339, 1476, 3046,   56, 2240, 1333, 1426, 2094,  535, 2882, 2393, 2879, 1974,  821,
     289,  331, 3253, 1756, 1197, 2304, 2277, 2055,  650, 1977, 2513,  632, 2865,   33, 1320, 1915,
    2319, 1435,  807,  452, 1438, 2868, 1534, 2402, 2647, 2617, 1481,  648, 2474, 3110, 1227,  910,
      17, 2761,  583, 2649, 1637,  723, 2288, 1100, 1409, 2662, 3281,  233,  756, 2156, 3015, 3050,
    1703, 1651, 2789, 1789, 1847,  952, 1461, 2687,  939, 2308, 2437, 2388,  733, 2337,  268,  641,
    1584, 2298, 2037, 3220,  375, 2549, 2090, 1645, 1063,  319, 2773,  757, 2099,  561, 2466, 2594,
    2804, 1092,  403, 1026, 1143, 2150, 2775,  886, 1722, 1212, 1874, 1029, 2110, 2935,  885, 2154,
};

/* ζ^(2·BitRev7(i)+1) mod q，BaseCaseMultiply 用（FIPS 203 附录 A） */
static const uint16_t gamma_table[128] = {
      17, 3312, 2761,  568,  583, 2746, 2649,  680, 1637, 1692,  723, 2606, 2288, 1041, 1100, 2229,
    1409, 1920, 2662,  667, 3281,   48,  233, 3096,  756, 2573, 2156, 1173, 3015,  314, 3050,  279,
    1703, 1626, 1651, 1678, 2789,  540, 1789, 1540, 1847, 1482,  952, 2377, 1461, 1868, 2687,  642,
     939, 2390, 2308, 1021, 2437,  892, 2388,  941,  733, 2596, 2337,  992,  268, 3061,  641, 2688,
    1584, 1745, 2298, 1031, 2037, 1292, 3220,  109,  375, 2954, 2549,  780, 2090, 1239, 1645, 1684,
    1063, 2266,  319, 3010, 2773,  556,  757, 2572, 2099, 1230,  561, 2768, 2466,  863, 2594,  735,
    2804,  525, 1092, 2237,  403, 2926, 1026, 2303, 1143, 2186, 2150, 1179, 2775,  554,  886, 2443,
    1722, 1607, 1212, 2117, 1874, 1455, 1029, 2300, 2110, 1219, 2935,  394,  885, 2444, 2154, 1175,
};

#define INVERSE_128  3303   /* 128^-1 mod q */

/* 模 q 运算：q 是编译期常数，编译器会把 % 换成乘法和移位，不随数据变化 */
static inline uint16_t mod_add(uint32_t a, uint32_t b) { return (uint16_t)((a + b) % RING_Q); }
static inline uint16_t mod_sub(uint32_t a, uint32_t b) { return (uint16_t)((a + RING_Q - b) % RING_Q); }
static inline uint16_t mod_mul(uint32_t a, uint32_t b) { return (uint16_t)((a * b) % RING_Q); }

void ring_ntt(ring_poly *f)
{
    unsigned int len, start, j, i = 1;
    uint16_t z, t;

    for (len = 128; len >= 2; len /= 2) {
        for (start = 0; start < RING_N; start += 2 * len) {
            z = zeta[i++];
            for (j = start; j < start + len; j++) {
                t = mod_mul(z, f->c[j + len]);
                f->c[j + len] = mod_sub(f->c[j], t);
                f->c[j] = mod_add(f->c[j], t);
            }
        }
    }
}

void ring_inverse_ntt(ring_poly *f)
{
    unsigned int len, start, j, i = 127;
    uint16_t z, t;

    for (len = 2; len <= 128; len *= 2) {
        for (start = 0; start < RING_N; start += 2 * len) {
            z = zeta[i--];
            for (j = start; j < start + len; j++) {
                t = f->c[j];
                f->c[j] = mod_add(t, f->c[j + len]);
                f->c[j + len] = mod_mul(z, mod_sub(f->c[j + len], t));
            }
        }
    }
    for (j = 0; j < RING_N; j++)
        f->c[j] = mod_mul(f->c[j], INVERSE_128);
}

/* Algorithm 12：BaseCaseMultiply */
static inline void base_multiply(uint16_t *c0, uint16_t *c1, uint16_t a0, uint16_t a1,
                                 uint16_t b0, uint16_t b1, uint16_t g)
{
    *c0 = mod_add(mod_mul(a0, b0), mod_mul(mod_mul(a1, b1), g));
    *c1 = mod_add(mod_mul(a0, b1), mod_mul(a1, b0));
}

void ring_multiply_ntt(ring_poly *h, const ring_poly *f, const ring_poly *g)
{
    unsigned int i;

    for (i = 0; i < 128; i++)
        base_multiply(&h->c[2 * i], &h->c[2 * i + 1], f->c[2 * i], f->c[2 * i + 1],
                      g->c[2 * i], g->c[2 * i + 1], gamma_table[i]);
}

void ring_multiply_add(ring_poly *h, const ring_poly *f, const ring_poly *g)
{
    ring_poly t;

    ring_multiply_ntt(&t, f, g);
    ring_add(h, h, &t);
}

void ring_add(ring_poly *h, const ring_poly *f, const ring_poly *g)
{
    unsigned int i;

    for (i = 0; i < RING_N; i++)
        h->c[i] = mod_add(f->c[i], g->c[i]);
}

void ring_subtract(ring_poly *h, const ring_poly *f, const ring_poly *g)
{
    unsigned int i;

    for (i = 0; i < RING_N; i++)
        h->c[i] = mod_sub(f->c[i], g->c[i]);
}

void ring_sample_ntt(ring_poly *a, const uint8_t seed[34])
{
    struct sponge_state xof;
    uint8_t b[3];
    uint16_t d1, d2;
    unsigned int j = 0;

    sponge_init(&xof, SPONGE_RATE_SHAKE128, 0x1f);
    sponge_absorb(&xof, seed, 34);
    while (j < RING_N) {
        sponge_squeeze(&xof, b, 3);
        d1 = (uint16_t)(b[0] | ((b[1] & 0x0f) << 8));
        d2 = (uint16_t)((b[1] >> 4) | (b[2] << 4));
        if (d1 < RING_Q)
            a->c[j++] = d1;
        if (d2 < RING_Q && j < RING_N)
            a->c[j++] = d2;
    }
    sponge_wipe(&xof);
}

static inline unsigned int bit_at(const uint8_t *bytes, unsigned int k)
{
    return (bytes[k / 8] >> (k % 8)) & 1;
}

void ring_sample_cbd(ring_poly *f, const uint8_t *bytes, unsigned int eta)
{
    unsigned int i, j, x, y;

    for (i = 0; i < RING_N; i++) {
        x = y = 0;
        for (j = 0; j < eta; j++) {
            x += bit_at(bytes, 2 * i * eta + j);
            y += bit_at(bytes, 2 * i * eta + eta + j);
        }
        f->c[i] = mod_sub(x, y);
    }
}

void ring_compress(ring_poly *f, unsigned int d)
{
    unsigned int i;
    uint32_t x;

    /* round(2^d · x / q) mod 2^d = floor((2^(d+1) · x + q) / 2q) mod 2^d */
    for (i = 0; i < RING_N; i++) {
        x = ((uint32_t)f->c[i] << (d + 1)) + RING_Q;
        f->c[i] = (uint16_t)((x / (2 * RING_Q)) & ((1u << d) - 1));
    }
}

void ring_decompress(ring_poly *f, unsigned int d)
{
    unsigned int i;

    /* round(q · y / 2^d) = floor((q · y + 2^(d-1)) / 2^d) */
    for (i = 0; i < RING_N; i++)
        f->c[i] = (uint16_t)(((uint32_t)f->c[i] * RING_Q + (1u << (d - 1))) >> d);
}

void ring_byte_encode(uint8_t *out, const ring_poly *f, unsigned int d)
{
    unsigned int i, j, k = 0;

    memset(out, 0, 32 * d);
    for (i = 0; i < RING_N; i++)
        for (j = 0; j < d; j++, k++)
            out[k / 8] |= (uint8_t)(((f->c[i] >> j) & 1) << (k % 8));
}

void ring_byte_decode(ring_poly *f, const uint8_t *in, unsigned int d)
{
    unsigned int i, j, k = 0;
    uint32_t v;

    for (i = 0; i < RING_N; i++) {
        v = 0;
        for (j = 0; j < d; j++, k++)
            v |= (uint32_t)bit_at(in, k) << j;
        f->c[i] = (uint16_t)(d == 12 ? v % RING_Q : v);
    }
}
