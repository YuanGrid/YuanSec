/*
 * 椭圆曲线运算和 SM2 引擎内运算（GB/T 32918）
 * Copyright (c) 2026 苏州垣易科技有限公司（YuanGrid）
 */
#include <string.h>
#include "device_request.h"
#include "elliptic_curve.h"
#include "lattice_encapsulation.h"     /* secure_wipe */

typedef unsigned __int128 u128;
typedef uint64_t fe[4];                 /* 256 位整数，4 个 64 位字，fe[0] 是最低位 */

struct modulus {                        /* Montgomery 参数，R = 2^256 */
    fe m;
    uint64_t m0inv;                     /* −m⁻¹ mod 2^64 */
    fe r2;                              /* R² mod m */
};

struct curve {                          /* y² = x³ − 3x + b over F_p，基点 G 的阶为 n */
    struct modulus p, n;
    fe one;                             /* 以下都是模 p 的 Montgomery 形式：1·R、b·R、G */
    fe b;
    fe gx, gy;
};

struct point {                          /* 射影坐标 (X:Y:Z)，Montgomery 形式；无穷远点 (0:1:0) */
    fe x, y, z;
};

static const struct {
    const char *p, *n, *b, *gx, *gy;
} curve_table[] = {
    [ECC_CURVE_SM2] = {                 /* GB/T 32918.5-2017 推荐参数 */
        "FFFFFFFEFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFF00000000FFFFFFFFFFFFFFFF",
        "FFFFFFFEFFFFFFFFFFFFFFFFFFFFFFFF7203DF6B21C6052B53BBF40939D54123",
        "28E9FA9E9D9F5E344D5A9E4BCF6509A7F39789F515AB8F92DDBCBD414D940E93",
        "32C4AE2C1F1981195F9904466A39C9948FE30BBFF2660BE1715A4589334C74C7",
        "BC3736A2F4F6779C59BDCEE36B692153D0A9877CC62A474002DF32E52139F0A0",
    },
    [ECC_CURVE_P256] = {                /* FIPS 186-5 / SP 800-186 */
        "FFFFFFFF00000001000000000000000000000000FFFFFFFFFFFFFFFFFFFFFFFF",
        "FFFFFFFF00000000FFFFFFFFFFFFFFFFBCE6FAADA7179E84F3B9CAC2FC632551",
        "5AC635D8AA3A93E7B3EBBD55769886BC651D06B0CC53B0F63BCE3C3E27D2604B",
        "6B17D1F2E12C4247F8BCE6E563A440F277037D812DEB33A0F4A13945D898C296",
        "4FE342E2FE1A7F9B8EE7EB4A7C0F9E162BCE33576B315ECECBB6406837BF51F5",
    },
};

static const fe fe_one = { 1, 0, 0, 0 };

/* ---------------------------------------------------------------- 256 位整数 */

static void fe_from_bytes(fe r, const uint8_t b[32])
{
    unsigned int i, j;

    for (i = 0; i < 4; i++)
        for (r[i] = 0, j = 0; j < 8; j++)
            r[i] = (r[i] << 8) | b[(3 - i) * 8 + j];
}

static void fe_to_bytes(uint8_t b[32], const fe a)
{
    unsigned int i, j;

    for (i = 0; i < 4; i++)
        for (j = 0; j < 8; j++)
            b[(3 - i) * 8 + j] = (uint8_t)(a[i] >> (56 - 8 * j));
}

static void fe_from_hex(fe r, const char *hex)
{
    uint8_t b[32];
    unsigned int i, v, c;

    for (i = 0; i < 64; i++) {
        c = (unsigned char)hex[i];
        v = c <= '9' ? c - '0' : (c | 0x20) - 'a' + 10;
        if (i % 2 == 0)
            b[i / 2] = (uint8_t)(v << 4);
        else
            b[i / 2] |= (uint8_t)v;
    }
    fe_from_bytes(r, b);
}

static uint64_t fe_add_raw(fe r, const fe a, const fe b)
{
    u128 c = 0;
    unsigned int i;

    for (i = 0; i < 4; i++) {
        c += (u128)a[i] + b[i];
        r[i] = (uint64_t)c;
        c >>= 64;
    }
    return (uint64_t)c;
}

static uint64_t fe_sub_raw(fe r, const fe a, const fe b)
{
    uint64_t borrow = 0;
    u128 d;
    unsigned int i;

    for (i = 0; i < 4; i++) {
        d = (u128)a[i] - b[i] - borrow;
        r[i] = (uint64_t)d;
        borrow = (uint64_t)(d >> 64) & 1;
    }
    return borrow;
}

/* r = flag ? a : b，flag 只能是 0 或 1，没有分支 */
static void fe_select(fe r, uint64_t flag, const fe a, const fe b)
{
    uint64_t mask = 0 - flag;
    unsigned int i;

    for (i = 0; i < 4; i++)
        r[i] = (a[i] & mask) | (b[i] & ~mask);
}

static int fe_is_zero(const fe a)
{
    return (a[0] | a[1] | a[2] | a[3]) == 0;
}

static int fe_equal(const fe a, const fe b)
{
    return ((a[0] ^ b[0]) | (a[1] ^ b[1]) | (a[2] ^ b[2]) | (a[3] ^ b[3])) == 0;
}

static int fe_less(const fe a, const fe b)
{
    fe t;

    return (int)fe_sub_raw(t, a, b);
}

/* ---------------------------------------------------------------- 模运算（输入都 < m） */

static void mod_add(fe r, const fe a, const fe b, const struct modulus *m)
{
    fe t, u;
    uint64_t carry = fe_add_raw(t, a, b), borrow = fe_sub_raw(u, t, m->m);

    fe_select(r, carry | (borrow ^ 1), u, t);       /* t ≥ m（含溢出 2^256）时减 m */
}

static void mod_sub(fe r, const fe a, const fe b, const struct modulus *m)
{
    fe t, u;
    uint64_t borrow = fe_sub_raw(t, a, b);

    fe_add_raw(u, t, m->m);
    fe_select(r, borrow, u, t);                     /* 不够减时加 m */
}

/* a < 2m 时 r = a mod m（SM2 里的 e mod n、x₁ mod n） */
static void mod_reduce_once(fe r, const fe a, const struct modulus *m)
{
    fe t;
    uint64_t borrow = fe_sub_raw(t, a, m->m);

    fe_select(r, borrow, a, t);
}

/* Montgomery 模乘 r = a·b·R⁻¹ mod m（CIOS，逐字乘加后逐字约减）；a·b < m·R 时结果 < m */
static void mont_mul(fe r, const fe a, const fe b, const struct modulus *m)
{
    uint64_t t[6] = { 0 }, q, borrow;
    u128 c;
    unsigned int i, j;
    fe u;

    for (i = 0; i < 4; i++) {
        c = 0;
        for (j = 0; j < 4; j++) {
            c += (u128)a[j] * b[i] + t[j];
            t[j] = (uint64_t)c;
            c >>= 64;
        }
        c += t[4];
        t[4] = (uint64_t)c;
        t[5] = (uint64_t)(c >> 64);

        q = t[0] * m->m0inv;
        c = ((u128)q * m->m[0] + t[0]) >> 64;
        for (j = 1; j < 4; j++) {
            c += (u128)q * m->m[j] + t[j];
            t[j - 1] = (uint64_t)c;
            c >>= 64;
        }
        c += t[4];
        t[3] = (uint64_t)c;
        t[4] = t[5] + (uint64_t)(c >> 64);
    }
    /* 结果 t < 2m：t[4] 是第 256 位；t ≥ m 时减 m */
    borrow = fe_sub_raw(u, t, m->m);
    fe_select(r, t[4] | (borrow ^ 1), u, t);
}

static void to_mont(fe r, const fe a, const struct modulus *m)
{
    mont_mul(r, a, m->r2, m);
}

static void from_mont(fe r, const fe a, const struct modulus *m)
{
    mont_mul(r, a, fe_one, m);
}

/* 普通形式的模乘 r = a·b mod m（模 n 的标量运算用） */
static void mod_mul(fe r, const fe a, const fe b, const struct modulus *m)
{
    mont_mul(r, a, b, m);
    mont_mul(r, r, m->r2, m);
}

/* Montgomery 形式的求逆：a^(m−2)，指数是公开常数，运算序列和 a 无关 */
static void mod_inv(fe r, const fe a, const struct modulus *m)
{
    static const fe two = { 2, 0, 0, 0 };
    fe e, acc;
    int i;

    fe_sub_raw(e, m->m, two);
    to_mont(acc, fe_one, m);
    for (i = 255; i >= 0; i--) {
        mont_mul(acc, acc, acc, m);
        if ((e[i / 64] >> (i % 64)) & 1)
            mont_mul(acc, acc, a, m);
    }
    memcpy(r, acc, sizeof(fe));
}

static void modulus_init(struct modulus *m, const char *hex)
{
    uint64_t x;
    fe r = { 1, 0, 0, 0 };
    unsigned int i;

    fe_from_hex(m->m, hex);
    x = m->m[0];                        /* 牛顿迭代求 m⁻¹ mod 2^64：3 → 6 → … → 96 位 */
    for (i = 0; i < 5; i++)
        x *= 2 - m->m[0] * x;
    m->m0inv = 0 - x;
    for (i = 0; i < 512; i++)           /* R² = 2^512 mod m：从 1 开始倍加 512 次 */
        mod_add(r, r, r, m);
    memcpy(m->r2, r, sizeof(fe));
}

static void curve_load(struct curve *c, enum ecc_curve_id id)
{
    fe t;

    modulus_init(&c->p, curve_table[id].p);
    modulus_init(&c->n, curve_table[id].n);
    to_mont(c->one, fe_one, &c->p);
    fe_from_hex(t, curve_table[id].b);
    to_mont(c->b, t, &c->p);
    fe_from_hex(t, curve_table[id].gx);
    to_mont(c->gx, t, &c->p);
    fe_from_hex(t, curve_table[id].gy);
    to_mont(c->gy, t, &c->p);
}

/* ---------------------------------------------------------------- 点运算 */

#define FMUL(r, a, b)   mont_mul(r, a, b, &c->p)
#define FADD(r, a, b)   mod_add(r, a, b, &c->p)
#define FSUB(r, a, b)   mod_sub(r, a, b, &c->p)

/* 完备加法（eprint 2015/1060 算法 4，a = −3）：12M + 2m_b + 29a，r 可以和 p1 / p2 重叠 */
static void point_add(const struct curve *c, struct point *r, const struct point *p1, const struct point *p2)
{
    fe t0, t1, t2, t3, t4, x3, y3, z3;

    FMUL(t0, p1->x, p2->x);
    FMUL(t1, p1->y, p2->y);
    FMUL(t2, p1->z, p2->z);
    FADD(t3, p1->x, p1->y);
    FADD(t4, p2->x, p2->y);
    FMUL(t3, t3, t4);
    FADD(t4, t0, t1);
    FSUB(t3, t3, t4);
    FADD(t4, p1->y, p1->z);
    FADD(x3, p2->y, p2->z);
    FMUL(t4, t4, x3);
    FADD(x3, t1, t2);
    FSUB(t4, t4, x3);
    FADD(x3, p1->x, p1->z);
    FADD(y3, p2->x, p2->z);
    FMUL(x3, x3, y3);
    FADD(y3, t0, t2);
    FSUB(y3, x3, y3);
    FMUL(z3, c->b, t2);
    FSUB(x3, y3, z3);
    FADD(z3, x3, x3);
    FADD(x3, x3, z3);
    FSUB(z3, t1, x3);
    FADD(x3, t1, x3);
    FMUL(y3, c->b, y3);
    FADD(t1, t2, t2);
    FADD(t2, t1, t2);
    FSUB(y3, y3, t2);
    FSUB(y3, y3, t0);
    FADD(t1, y3, y3);
    FADD(y3, t1, y3);
    FADD(t1, t0, t0);
    FADD(t0, t1, t0);
    FSUB(t0, t0, t2);
    FMUL(t1, t4, y3);
    FMUL(t2, t0, y3);
    FMUL(y3, x3, z3);
    FADD(y3, y3, t2);
    FMUL(x3, x3, t3);
    FSUB(x3, x3, t1);
    FMUL(z3, z3, t4);
    FMUL(t1, t3, t0);
    FADD(z3, z3, t1);
    memcpy(r->x, x3, sizeof(fe));
    memcpy(r->y, y3, sizeof(fe));
    memcpy(r->z, z3, sizeof(fe));
}

/* 完备倍点（eprint 2015/1060 算法 6，a = −3）：8M + 3S + 2m_b + 21a，r 可以和 p 重叠 */
static void point_double(const struct curve *c, struct point *r, const struct point *p)
{
    fe t0, t1, t2, t3, x3, y3, z3;

    FMUL(t0, p->x, p->x);
    FMUL(t1, p->y, p->y);
    FMUL(t2, p->z, p->z);
    FMUL(t3, p->x, p->y);
    FADD(t3, t3, t3);
    FMUL(z3, p->x, p->z);
    FADD(z3, z3, z3);
    FMUL(y3, c->b, t2);
    FSUB(y3, y3, z3);
    FADD(x3, y3, y3);
    FADD(y3, x3, y3);
    FSUB(x3, t1, y3);
    FADD(y3, t1, y3);
    FMUL(y3, x3, y3);
    FMUL(x3, x3, t3);
    FADD(t3, t2, t2);
    FADD(t2, t2, t3);
    FMUL(z3, c->b, z3);
    FSUB(z3, z3, t2);
    FSUB(z3, z3, t0);
    FADD(t3, z3, z3);
    FADD(z3, z3, t3);
    FADD(t3, t0, t0);
    FADD(t0, t3, t0);
    FSUB(t0, t0, t2);
    FMUL(t0, t0, z3);
    FADD(y3, y3, t0);
    FMUL(t0, p->y, p->z);
    FADD(t0, t0, t0);
    FMUL(z3, t0, z3);
    FSUB(x3, x3, z3);
    FMUL(z3, t0, t1);
    FADD(z3, z3, z3);
    FADD(z3, z3, z3);
    memcpy(r->x, x3, sizeof(fe));
    memcpy(r->y, y3, sizeof(fe));
    memcpy(r->z, z3, sizeof(fe));
}

static void point_cswap(struct point *a, struct point *b, uint64_t flag)
{
    uint64_t mask = 0 - flag, t;
    unsigned int i;

    for (i = 0; i < 4; i++) {
        t = (a->x[i] ^ b->x[i]) & mask;
        a->x[i] ^= t;
        b->x[i] ^= t;
        t = (a->y[i] ^ b->y[i]) & mask;
        a->y[i] ^= t;
        b->y[i] ^= t;
        t = (a->z[i] ^ b->z[i]) & mask;
        a->z[i] ^= t;
        b->z[i] ^= t;
    }
}

/*
 * Montgomery ladder：R0 = O、R1 = P，从第 255 位到第 0 位每位做一次加法和一次倍点，始终保持 R1 − R0 = P。
 * 位为 1 时先交换再交换回来，运算序列和标量无关（硬件里两次交换可以合并成按 k_i ⊕ k_(i−1) 交换）。
 */
static void scalar_ladder(const struct curve *c, struct point *out, const fe k, const struct point *p)
{
    struct point r0, r1;
    uint64_t bit;
    int i;

    memset(&r0, 0, sizeof(r0));
    memcpy(r0.y, c->one, sizeof(fe));
    r1 = *p;
    for (i = 255; i >= 0; i--) {
        bit = (k[i / 64] >> (i % 64)) & 1;
        point_cswap(&r0, &r1, bit);
        point_add(c, &r1, &r0, &r1);
        point_double(c, &r0, &r0);
        point_cswap(&r0, &r1, bit);
    }
    *out = r0;
    secure_wipe(&r0, sizeof(r0));
    secure_wipe(&r1, sizeof(r1));
}

static void base_point(const struct curve *c, struct point *p)
{
    memcpy(p->x, c->gx, sizeof(fe));
    memcpy(p->y, c->gy, sizeof(fe));
    memcpy(p->z, c->one, sizeof(fe));
}

/* 仿射坐标 (x, y) 是否满足 y² = x³ − 3x + b（Montgomery 形式） */
static int affine_on_curve(const struct curve *c, const fe x, const fe y)
{
    fe lhs, rhs, t;

    FMUL(lhs, y, y);
    FMUL(rhs, x, x);
    FMUL(rhs, rhs, x);
    FADD(t, x, x);
    FADD(t, t, x);
    FSUB(rhs, rhs, t);
    FADD(rhs, rhs, c->b);
    return fe_equal(lhs, rhs);
}

/* x‖y 字节串 → 射影点；坐标 ≥ p 或不在曲线上返回 -1 */
static int point_decode(const struct curve *c, struct point *p, const uint8_t in[64])
{
    fe x, y;

    fe_from_bytes(x, in);
    fe_from_bytes(y, in + 32);
    if (!fe_less(x, c->p.m) || !fe_less(y, c->p.m))
        return -1;
    to_mont(p->x, x, &c->p);
    to_mont(p->y, y, &c->p);
    memcpy(p->z, c->one, sizeof(fe));
    return affine_on_curve(c, p->x, p->y) ? 0 : -1;
}

/* 射影点 → 普通形式的仿射坐标；无穷远点返回 -1 */
static int point_affine(const struct curve *c, fe x, fe y, const struct point *p)
{
    fe zi;

    if (fe_is_zero(p->z))
        return -1;
    mod_inv(zi, p->z, &c->p);
    FMUL(x, p->x, zi);
    FMUL(y, p->y, zi);
    from_mont(x, x, &c->p);
    from_mont(y, y, &c->p);
    return 0;
}

static int point_encode(const struct curve *c, uint8_t out[64], const struct point *p)
{
    fe x, y;

    if (point_affine(c, x, y, p) != 0)
        return -1;
    fe_to_bytes(out, x);
    fe_to_bytes(out + 32, y);
    return 0;
}

static int scalar_valid(const fe k, const struct modulus *n)
{
    return !fe_is_zero(k) && fe_less(k, n->m);
}

/* ---------------------------------------------------------------- 对外接口 */

int ecc_point_mul(enum ecc_curve_id id, const uint8_t k[ECC_SCALAR_BYTES], const uint8_t *point,
                  uint8_t out[ECC_POINT_BYTES])
{
    struct curve c;
    struct point p, q;
    fe kk;
    int ret = -1;

    curve_load(&c, id);
    fe_from_bytes(kk, k);
    if (!scalar_valid(kk, &c.n))
        goto done;
    if (point == NULL)
        base_point(&c, &p);
    else if (point_decode(&c, &p, point) != 0)
        goto done;
    scalar_ladder(&c, &q, kk, &p);
    ret = point_encode(&c, out, &q);
done:
    secure_wipe(kk, sizeof(kk));
    secure_wipe(&q, sizeof(q));
    return ret;
}

int ecc_point_check(enum ecc_curve_id id, const uint8_t point[ECC_POINT_BYTES])
{
    struct curve c;
    struct point p;

    curve_load(&c, id);
    return point_decode(&c, &p, point) == 0;
}

uint32_t sm2_keygen(const uint8_t d[32], uint8_t pub[64])
{
    return ecc_point_mul(ECC_CURVE_SM2, d, NULL, pub) == 0 ? YPQC_ERR_NONE : YPQC_ERR_INPUT;
}

/*
 * GB/T 32918.2 §6.1 的 A4–A7：(x₁, y₁) = [k]G；r = (e + x₁) mod n；s = (1+d)⁻¹·(k − r·d) mod n。
 * (1+d)⁻¹ 由主机给出，引擎只核对 (1+d)·dinv ≡ 1，不做模 n 求逆。
 */
uint32_t sm2_sign(const uint8_t d[32], const uint8_t dinv[32], const uint8_t e[32], const uint8_t k[32],
                  uint8_t sig[64])
{
    struct curve c;
    struct point g, q;
    fe dd, di, ee, kk, x1, y1, r, s, t;
    uint32_t err = YPQC_ERR_INPUT;

    curve_load(&c, ECC_CURVE_SM2);
    fe_from_bytes(dd, d);
    fe_from_bytes(di, dinv);
    fe_from_bytes(ee, e);
    fe_from_bytes(kk, k);
    if (!scalar_valid(dd, &c.n) || !scalar_valid(di, &c.n) || !scalar_valid(kk, &c.n))
        goto done;
    mod_add(t, dd, fe_one, &c.n);                   /* d = n − 1 时 1 + d ≡ 0，下面的核对自然失败 */
    mod_mul(t, t, di, &c.n);
    if (!fe_equal(t, fe_one))
        goto done;

    base_point(&c, &g);
    scalar_ladder(&c, &q, kk, &g);
    if (point_affine(&c, x1, y1, &q) != 0)
        goto done;                                  /* k ∈ [1, n−1] 时不会发生 */
    mod_reduce_once(ee, ee, &c.n);                  /* e < 2^256 < 2n */
    mod_reduce_once(x1, x1, &c.n);                  /* x₁ < p < 2n */
    mod_add(r, ee, x1, &c.n);
    mod_add(t, r, kk, &c.n);
    err = YPQC_ERR_RETRY;
    if (fe_is_zero(r) || fe_is_zero(t))
        goto done;
    mod_mul(t, r, dd, &c.n);
    mod_sub(t, kk, t, &c.n);
    mod_mul(s, di, t, &c.n);
    if (fe_is_zero(s))
        goto done;
    fe_to_bytes(sig, r);
    fe_to_bytes(sig + 32, s);
    err = YPQC_ERR_NONE;
done:
    secure_wipe(dd, sizeof(dd));
    secure_wipe(di, sizeof(di));
    secure_wipe(kk, sizeof(kk));
    secure_wipe(t, sizeof(t));
    secure_wipe(&q, sizeof(q));
    secure_wipe(x1, sizeof(x1));
    secure_wipe(y1, sizeof(y1));
    return err;
}

/* GB/T 32918.2 §7.1 的 B3–B7：t = (r + s) mod n；(x₁, y₁) = [s]G + [t]P；R = (e + x₁) mod n，R = r 则通过 */
uint32_t sm2_verify(const uint8_t pub[64], const uint8_t e[32], const uint8_t sig[64], uint8_t *valid)
{
    struct curve c;
    struct point p, g, sg, tp;
    fe ee, r, s, t, x1, y1;

    *valid = 0;
    curve_load(&c, ECC_CURVE_SM2);
    if (point_decode(&c, &p, pub) != 0)
        return YPQC_ERR_INPUT;
    fe_from_bytes(ee, e);
    fe_from_bytes(r, sig);
    fe_from_bytes(s, sig + 32);
    if (!scalar_valid(r, &c.n) || !scalar_valid(s, &c.n))
        return YPQC_ERR_NONE;
    mod_add(t, r, s, &c.n);
    if (fe_is_zero(t))
        return YPQC_ERR_NONE;
    base_point(&c, &g);
    scalar_ladder(&c, &sg, s, &g);
    scalar_ladder(&c, &tp, t, &p);
    point_add(&c, &sg, &sg, &tp);
    if (point_affine(&c, x1, y1, &sg) != 0)
        return YPQC_ERR_NONE;
    mod_reduce_once(ee, ee, &c.n);
    mod_reduce_once(x1, x1, &c.n);
    mod_add(t, ee, x1, &c.n);
    *valid = fe_equal(t, r);
    return YPQC_ERR_NONE;
}

uint32_t sm2_scalar_mul(const uint8_t k[32], const uint8_t point[64], uint8_t out[64])
{
    return ecc_point_mul(ECC_CURVE_SM2, k, point, out) == 0 ? YPQC_ERR_NONE : YPQC_ERR_INPUT;
}

uint32_t sm2_sign_setup(const uint8_t d[32], uint8_t dinv[32])
{
    struct curve c;
    fe dd, t;
    uint32_t err = YPQC_ERR_INPUT;

    curve_load(&c, ECC_CURVE_SM2);
    fe_from_bytes(dd, d);
    if (scalar_valid(dd, &c.n)) {
        mod_add(t, dd, fe_one, &c.n);
        if (!fe_is_zero(t)) {                       /* d = n − 1 不能做签名私钥 */
            to_mont(t, t, &c.n);
            mod_inv(t, t, &c.n);
            from_mont(t, t, &c.n);
            fe_to_bytes(dinv, t);
            err = YPQC_ERR_NONE;
        }
    }
    secure_wipe(dd, sizeof(dd));
    secure_wipe(t, sizeof(t));
    return err;
}
