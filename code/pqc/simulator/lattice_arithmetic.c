/*
 * ML-DSA 的多项式环运算（FIPS 204 §7.2）：NTT、舍入、位打包
 * Copyright (c) 2026 苏州垣易科技有限公司（YuanGrid）
 */
#include <string.h>
#include "lattice_arithmetic.h"

/* ζ^BitRev8(k) mod q，ζ = 1753，k = 0..255（k = 0 的位置不用，FIPS 204 附录 B 的表的 [0]） */
static const uint32_t zeta_table[256] = {
          0, 4808194, 3765607, 3761513, 5178923, 5496691, 5234739, 5178987,
    7778734, 3542485, 2682288, 2129892, 3764867, 7375178,  557458, 7159240,
    5010068, 4317364, 2663378, 6705802, 4855975, 7946292,  676590, 7044481,
    5152541, 1714295, 2453983, 1460718, 7737789, 4795319, 2815639, 2283733,
    3602218, 3182878, 2740543, 4793971, 5269599, 2101410, 3704823, 1159875,
     394148,  928749, 1095468, 4874037, 2071829, 4361428, 3241972, 2156050,
    3415069, 1759347, 7562881, 4805951, 3756790, 6444618, 6663429, 4430364,
    5483103, 3192354,  556856, 3870317, 2917338, 1853806, 3345963, 1858416,
    3073009, 1277625, 5744944, 3852015, 4183372, 5157610, 5258977, 8106357,
    2508980, 2028118, 1937570, 4564692, 2811291, 5396636, 7270901, 4158088,
    1528066,  482649, 1148858, 5418153, 7814814,  169688, 2462444, 5046034,
    4213992, 4892034, 1987814, 5183169, 1736313,  235407, 5130263, 3258457,
    5801164, 1787943, 5989328, 6125690, 3482206, 4197502, 7080401, 6018354,
    7062739, 2461387, 3035980,  621164, 3901472, 7153756, 2925816, 3374250,
    1356448, 5604662, 2683270, 5601629, 4912752, 2312838, 7727142, 7921254,
     348812, 8052569, 1011223, 6026202, 4561790, 6458164, 6143691, 1744507,
       1753, 6444997, 5720892, 6924527, 2660408, 6600190, 8321269, 2772600,
    1182243,   87208,  636927, 4415111, 4423672, 6084020, 5095502, 4663471,
    8352605,  822541, 1009365, 5926272, 6400920, 1596822, 4423473, 4620952,
    6695264, 4969849, 2678278, 4611469, 4829411,  635956, 8129971, 5925040,
    4234153, 6607829, 2192938, 6653329, 2387513, 4768667, 8111961, 5199961,
    3747250, 2296099, 1239911, 4541938, 3195676, 2642980, 1254190, 8368000,
    2998219,  141835, 8291116, 2513018, 7025525,  613238, 7070156, 6161950,
    7921677, 6458423, 4040196, 4908348, 2039144, 6500539, 7561656, 6201452,
    6757063, 2105286, 6006015, 6346610,  586241, 7200804,  527981, 5637006,
    6903432, 1994046, 2491325, 6987258,  507927, 7192532, 7655613, 6545891,
    5346675, 8041997, 2647994, 3009748, 5767564, 4148469,  749577, 4357667,
    3980599, 2569011, 6764887, 1723229, 1665318, 2028038, 1163598, 5011144,
    3994671, 8368538, 7009900, 3020393, 3363542,  214880,  545376, 7609976,
    3105558, 7277073,  508145, 7826699,  860144, 3430436,  140244, 6866265,
    6195333, 3123762, 2358373, 6187330, 5365997, 6663603, 2926054, 7987710,
    8077412, 3531229, 4405932, 4606686, 1900052, 7598542, 1054478, 7648983,
};

#define INVERSE_DEGREE 8347681u     /* 256^-1 mod q */

/* ---------- 多项式基本运算 ---------- */

void lattice_zero(lattice_poly *p)
{
    memset(p->c, 0, sizeof(p->c));
}

void lattice_copy(lattice_poly *dst, const lattice_poly *src)
{
    memcpy(dst->c, src->c, sizeof(dst->c));
}

void lattice_add(lattice_poly *h, const lattice_poly *f, const lattice_poly *g)
{
    unsigned int i;

    for (i = 0; i < LATTICE_DEGREE; i++)
        h->c[i] = lattice_mod_add(f->c[i], g->c[i]);
}

void lattice_subtract(lattice_poly *h, const lattice_poly *f, const lattice_poly *g)
{
    unsigned int i;

    for (i = 0; i < LATTICE_DEGREE; i++)
        h->c[i] = lattice_mod_sub(f->c[i], g->c[i]);
}

/* Algorithm 41：从 len = 128 开始，蝶形运算的 zetas 按 k 递增取用 */
void lattice_ntt(lattice_poly *p)
{
    unsigned int len, start, j, k = 1;
    uint32_t z, t;

    for (len = 128; len >= 1; len /= 2) {
        for (start = 0; start < LATTICE_DEGREE; start += 2 * len) {
            z = zeta_table[k++];
            for (j = start; j < start + len; j++) {
                t = lattice_mod_mul(z, p->c[j + len]);
                p->c[j + len] = lattice_mod_sub(p->c[j], t);
                p->c[j] = lattice_mod_add(p->c[j], t);
            }
        }
    }
}

/* Algorithm 42：zetas 倒序取，最后乘 256^-1 */
void lattice_inverse_ntt(lattice_poly *p)
{
    unsigned int len, start, j, k = 255;
    uint32_t z, t;

    for (len = 1; len < LATTICE_DEGREE; len *= 2) {
        for (start = 0; start < LATTICE_DEGREE; start += 2 * len) {
            z = LATTICE_MODULUS - zeta_table[k--];
            for (j = start; j < start + len; j++) {
                t = p->c[j];
                p->c[j] = lattice_mod_add(t, p->c[j + len]);
                p->c[j + len] = lattice_mod_mul(z, lattice_mod_sub(t, p->c[j + len]));
            }
        }
    }
    for (j = 0; j < LATTICE_DEGREE; j++)
        p->c[j] = lattice_mod_mul(p->c[j], INVERSE_DEGREE);
}

void lattice_multiply_ntt(lattice_poly *h, const lattice_poly *f, const lattice_poly *g)
{
    unsigned int i;

    for (i = 0; i < LATTICE_DEGREE; i++)
        h->c[i] = lattice_mod_mul(f->c[i], g->c[i]);
}

void lattice_scale_power2(lattice_poly *p)
{
    unsigned int i;

    for (i = 0; i < LATTICE_DEGREE; i++)
        p->c[i] = (p->c[i] << LATTICE_D_BITS) % LATTICE_MODULUS;
}

/* ---------- 舍入和 hint ---------- */

void lattice_power2_round(uint32_t r, uint32_t *r1, uint32_t *r0)
{
    uint32_t t1 = r >> LATTICE_D_BITS;
    uint32_t t0 = r - (t1 << LATTICE_D_BITS);
    uint32_t mask = lattice_lt_mask(1u << (LATTICE_D_BITS - 1), t0);   /* t0 > 2^12 */

    /* mask 置位时 r0 = t0 − 2^13（即 q + t0 − 2^13，负数用模 q 表示）、r1 = t1 + 1 */
    *r0 = lattice_mod_sub(t0, mask & (1u << LATTICE_D_BITS));
    *r1 = t1 + (mask & 1u);
}

uint32_t lattice_high_bits(uint32_t r, uint32_t gamma2)
{
    uint32_t r1 = (r + 127) >> 7;

    if (gamma2 == (LATTICE_MODULUS - 1) / 32) {
        r1 = (r1 * 1025 + (1u << 21)) >> 22;
        return r1 & 15;
    }
    r1 = (r1 * 11275 + (1u << 23)) >> 24;
    /* r < q 时 r1 最大到 44（2γ2 的边界那一格），44 要归 0。
     * (43 − r1) 用有符号右移取符号位：r1 = 44 时为 −1，掩码全 1，44 ^ 44 = 0；其余为 0，r1 不变。 */
    return r1 ^ (((int32_t)(43 - r1) >> 31) & r1);
}

void lattice_decompose(uint32_t r, uint32_t gamma2, uint32_t *r1, int32_t *r0)
{
    int32_t t0;

    *r1 = lattice_high_bits(r, gamma2);
    t0 = (int32_t)r - (int32_t)(*r1) * 2 * (int32_t)gamma2;
    /* t0 > (q−1)/2 时减 q：((q−1)/2 − t0) 的符号位为 1 */
    t0 -= (((int32_t)LATTICE_Q_HALF - t0) >> 31) & (int32_t)LATTICE_MODULUS;
    *r0 = t0;
}

int32_t lattice_low_bits(uint32_t r, uint32_t gamma2)
{
    uint32_t r1;
    int32_t r0;

    lattice_decompose(r, gamma2, &r1, &r0);
    return r0;
}

/*
 * Sign 里 h = MakeHint(w − w′, w, γ2)（FIPS 204 Algorithm 39）：w′ = w − c·s2 + c·t0 是验签方算出来的
 * A·z − c·t1·2^d，h 告诉验签方 LowBits(w′) 要不要往哪个方向拨一格才能回到 HighBits(w)。
 */
uint32_t lattice_make_hint(uint32_t ct0, uint32_t cs2, uint32_t gamma2, uint32_t w)
{
    uint32_t w_prime = lattice_mod_add(lattice_mod_sub(w, cs2), ct0);

    return (lattice_high_bits(w, gamma2) != lattice_high_bits(w_prime, gamma2));
}

uint32_t lattice_use_hint(uint32_t hint, uint32_t r, uint32_t gamma2)
{
    uint32_t r1;
    int32_t r0;

    lattice_decompose(r, gamma2, &r1, &r0);
    if (hint == 0)
        return r1;
    if (gamma2 == (LATTICE_MODULUS - 1) / 32)
        return r0 > 0 ? (r1 + 1) & 15 : (r1 + 15) & 15;
    if (r0 > 0)
        return r1 == 43 ? 0 : r1 + 1;
    return r1 == 0 ? 43 : r1 - 1;
}

uint32_t lattice_max_abs(const lattice_poly *p)
{
    uint32_t mx = 0, v;
    unsigned int i;

    for (i = 0; i < LATTICE_DEGREE; i++) {
        /* |c| mod q：c > (q−1)/2 时取 q − c */
        v = p->c[i];
        v = (v > LATTICE_Q_HALF) ? LATTICE_MODULUS - v : v;
        mx = v > mx ? v : mx;
    }
    return mx;
}

uint32_t lattice_count_ones(const lattice_poly *p)
{
    uint32_t n = 0;
    unsigned int i;

    for (i = 0; i < LATTICE_DEGREE; i++)
        n += p->c[i] != 0;
    return n;
}

/* ---------- 位打包 ---------- */

/* 模 q 表示的系数还原成有符号值（int32） */
static int32_t signed_coeff(uint32_t c)
{
    return c > LATTICE_Q_HALF ? (int32_t)c - (int32_t)LATTICE_MODULUS : (int32_t)c;
}

/* 通用 LSB-first 位流：每次放 <= 32 位，系数必须是 0..2^bits-1 */
struct bit_writer {
    uint8_t *out;
    uint64_t acc;
    unsigned int have;          /* acc 里的有效位数 */
};

static void put_bits(struct bit_writer *w, uint32_t v, unsigned int bits)
{
    w->acc |= (uint64_t)v << w->have;
    w->have += bits;
    while (w->have >= 8) {
        *w->out++ = (uint8_t)w->acc;
        w->acc >>= 8;
        w->have -= 8;
    }
}

static void put_flush(struct bit_writer *w)
{
    if (w->have > 0)
        *w->out++ = (uint8_t)w->acc;
    w->acc = 0;
    w->have = 0;
}

struct bit_reader {
    const uint8_t *in;
    uint64_t acc;
    unsigned int have;
};

static uint32_t get_bits(struct bit_reader *r, unsigned int bits)
{
    uint32_t v;

    while (r->have < bits) {
        r->acc |= (uint64_t)*r->in++ << r->have;
        r->have += 8;
    }
    v = (uint32_t)(r->acc & (((uint64_t)1 << bits) - 1));
    r->acc >>= bits;
    r->have -= bits;
    return v;
}

void lattice_pack_t1(uint8_t *out, const lattice_poly *t1)
{
    struct bit_writer w = { out, 0, 0 };
    unsigned int i;

    for (i = 0; i < LATTICE_DEGREE; i++)
        put_bits(&w, t1->c[i], 10);
    put_flush(&w);
}

void lattice_unpack_t1(lattice_poly *t1, const uint8_t *in)
{
    struct bit_reader r = { in, 0, 0 };
    unsigned int i;

    for (i = 0; i < LATTICE_DEGREE; i++)
        t1->c[i] = get_bits(&r, 10);
}

void lattice_pack_w1(uint8_t *out, const lattice_poly *w1, uint32_t gamma2)
{
    struct bit_writer w = { out, 0, 0 };
    unsigned int bits = gamma2 == (LATTICE_MODULUS - 1) / 88 ? 6 : 4;
    unsigned int i;

    for (i = 0; i < LATTICE_DEGREE; i++)
        put_bits(&w, w1->c[i], bits);
    put_flush(&w);
}

void lattice_pack_z(uint8_t *out, const lattice_poly *z, uint32_t gamma1)
{
    struct bit_writer w = { out, 0, 0 };
    unsigned int bits = gamma1 == (1u << 17) ? 18 : 20;
    unsigned int i;

    for (i = 0; i < LATTICE_DEGREE; i++)
        put_bits(&w, gamma1 - (uint32_t)signed_coeff(z->c[i]), bits);     /* v = γ1 − z */
    put_flush(&w);
}

void lattice_unpack_z(lattice_poly *z, const uint8_t *in, uint32_t gamma1)
{
    struct bit_reader r = { in, 0, 0 };
    unsigned int bits = gamma1 == (1u << 17) ? 18 : 20;
    unsigned int i;

    for (i = 0; i < LATTICE_DEGREE; i++)
        z->c[i] = lattice_mod_sub(gamma1, get_bits(&r, bits));
}

void lattice_pack_secret(uint8_t *out, const lattice_poly *s, unsigned int eta)
{
    struct bit_writer w = { out, 0, 0 };
    unsigned int bits = eta == 4 ? 4 : 3;
    unsigned int i;

    for (i = 0; i < LATTICE_DEGREE; i++)
        put_bits(&w, eta - (uint32_t)signed_coeff(s->c[i]), bits);        /* v = η − s */
    put_flush(&w);
}

/* 解码时 nibble / 3 位组必须在 [0, 2η]，否则编码非法（FIPS 204 Algorithm 19） */
int lattice_unpack_secret(lattice_poly *s, const uint8_t *in, unsigned int eta)
{
    struct bit_reader r = { in, 0, 0 };
    unsigned int bits = eta == 4 ? 4 : 3;
    unsigned int i;
    uint32_t v;

    for (i = 0; i < LATTICE_DEGREE; i++) {
        v = get_bits(&r, bits);
        if (v > 2 * eta)
            return 0;
        s->c[i] = lattice_mod_sub(eta, v);
    }
    return 1;
}

void lattice_pack_t0(uint8_t *out, const lattice_poly *t0)
{
    struct bit_writer w = { out, 0, 0 };
    unsigned int i;

    for (i = 0; i < LATTICE_DEGREE; i++)
        put_bits(&w, (1u << 12) - (uint32_t)signed_coeff(t0->c[i]), 13);  /* v = 2^12 − t0 */
    put_flush(&w);
}

void lattice_unpack_t0(lattice_poly *t0, const uint8_t *in)
{
    struct bit_reader r = { in, 0, 0 };
    unsigned int i;

    for (i = 0; i < LATTICE_DEGREE; i++)
        t0->c[i] = lattice_mod_sub(1u << 12, get_bits(&r, 13));
}

void lattice_pack_hint(uint8_t *out, const lattice_poly *hint, unsigned int k, unsigned int omega)
{
    unsigned int i, j, n = 0;

    memset(out, 0, omega + k);
    for (i = 0; i < k; i++) {
        for (j = 0; j < LATTICE_DEGREE; j++)
            if (hint[i].c[j] != 0)
                out[n++] = (uint8_t)j;
        out[omega + i] = (uint8_t)n;
    }
}

int lattice_unpack_hint(lattice_poly *hint, const uint8_t *in, unsigned int k, unsigned int omega)
{
    const uint8_t *limits = in + omega;
    unsigned int i, n = 0, idx;
    int last;

    for (i = 0; i < k; i++) {
        if (limits[i] < n || limits[i] > omega)
            return 0;
        last = -1;
        memset(hint[i].c, 0, sizeof(hint[i].c));
        while (n < limits[i]) {
            idx = in[n++];
            if (last >= 0 && (int)idx <= last)    /* 严格递增 */
                return 0;
            last = (int)idx;
            hint[i].c[idx] = 1;
        }
    }
    for (; n < omega; n++)
        if (in[n] != 0)                            /* 尾部必须是 0 */
            return 0;
    return 1;
}
