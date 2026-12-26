/*
 * ML-DSA（FIPS 204）：KeyGen_internal、Sign_internal、Verify_internal
 *
 * 算法编号和 FIPS 204 一一对应（Algorithm 6 / 7 / 8、29–34），追求可读和可对照，不追求速度。
 * 常数时间：比较结果用掩码，秘密相关分支只在签名拒绝循环里出现（FIPS 204 §7.3 明确允许），
 * 秘密中间量一律 secure_wipe。
 * Copyright (c) 2026 苏州垣易科技有限公司（YuanGrid）
 */
#include <stdlib.h>
#include <string.h>
#include "device_request.h"
#include "lattice_encapsulation.h"
#include "lattice_signature.h"
#include "sponge_function.h"

#define DSA_GAMMA2_DIV88    ((LATTICE_MODULUS - 1) / 88)
#define DSA_GAMMA2_DIV32    ((LATTICE_MODULUS - 1) / 32)
#define DSA_GAMMA1_2_17     (1u << 17)
#define DSA_GAMMA1_2_19     (1u << 19)
#define DSA_POLY_SECRET(eta) ((eta) == 4 ? 128u : 96u)
#define DSA_POLY_Z(g1)      ((g1) == DSA_GAMMA1_2_19 ? 640u : 576u)
#define DSA_POLY_W1(g2)     ((g2) == DSA_GAMMA2_DIV88 ? 192u : 128u)

static const struct dsa_params dsa_params_table[] = {
    /* alg, name, k, l, η, τ, β, ω, γ1, γ2, λ, bits, security-bits, category, pk, sk, σ */
    { YPQC_ALG_ML_DSA_44, "ML-DSA-44", 4, 4, 2, 39, 78, 80, DSA_GAMMA1_2_17, DSA_GAMMA2_DIV88,
      128, 8 * 1312, 128, 2, 1312, 2560, 2420 },
    { YPQC_ALG_ML_DSA_65, "ML-DSA-65", 6, 5, 4, 49, 196, 55, DSA_GAMMA1_2_19, DSA_GAMMA2_DIV32,
      192, 8 * 1952, 192, 3, 1952, 4032, 3309 },
    { YPQC_ALG_ML_DSA_87, "ML-DSA-87", 8, 7, 2, 60, 120, 75, DSA_GAMMA1_2_19, DSA_GAMMA2_DIV32,
      256, 8 * 2592, 256, 5, 2592, 4896, 4627 },
};

const struct dsa_params *dsa_params_for(unsigned int alg)
{
    size_t i;

    for (i = 0; i < sizeof(dsa_params_table) / sizeof(dsa_params_table[0]); i++)
        if (dsa_params_table[i].alg == alg)
            return &dsa_params_table[i];
    return NULL;
}

/* ---------- 采样（Algorithm 29–34） ---------- */

/* Algorithm 14 / 30：RejNTTPoly，SHAKE128，每 168 字节块出 56 个 3 字节候选 */
static void sample_ntt(lattice_poly *a, const uint8_t seed[34])
{
    struct sponge_state s;
    uint8_t block[SPONGE_RATE_SHAKE128];
    unsigned int i = 0, j;
    uint32_t v;

    sponge_init(&s, SPONGE_RATE_SHAKE128, 0x1f);
    sponge_absorb(&s, seed, 34);
    while (i < LATTICE_DEGREE) {
        sponge_squeeze(&s, block, sizeof(block));
        for (j = 0; j + 3 <= sizeof(block) && i < LATTICE_DEGREE; j += 3) {
            v = (uint32_t)block[j] | ((uint32_t)block[j + 1] << 8) | ((uint32_t)(block[j + 2] & 0x7f) << 16);
            if (v < LATTICE_MODULUS)
                a->c[i++] = v;
        }
    }
    sponge_wipe(&s);
}

/* Algorithm 15 / 31：RejBoundedPoly，SHAKE256，每个字节的两个半字节依次用（低的在前） */
static void sample_bounded(lattice_poly *a, const uint8_t seed[66], unsigned int eta)
{
    struct sponge_state s;
    uint8_t block[SPONGE_RATE_SHAKE256];
    unsigned int i = 0, j, k, limit = eta == 4 ? 9 : 15;
    uint32_t nibble;

    sponge_init(&s, SPONGE_RATE_SHAKE256, 0x1f);
    sponge_absorb(&s, seed, 66);
    while (i < LATTICE_DEGREE) {
        sponge_squeeze(&s, block, sizeof(block));
        for (j = 0; j < sizeof(block) && i < LATTICE_DEGREE; j++) {
            for (k = 0; k < 2 && i < LATTICE_DEGREE; k++) {
                nibble = k == 0 ? (block[j] & 0x0f) : (block[j] >> 4);
                if (nibble < limit) {
                    /* η = 4：4 − z；η = 2：2 − (z mod 5) */
                    a->c[i++] = lattice_mod_sub(eta, eta == 4 ? nibble : nibble % 5);
                }
            }
        }
    }
    sponge_wipe(&s);
}

/* Algorithm 29：SampleInBall，前 8 字节小端是符号位，之后每次抽一个 ≤ end 的索引 */
static void sample_in_ball(lattice_poly *c, const uint8_t *seed, size_t seed_len, unsigned int tau)
{
    struct sponge_state s;
    uint8_t block[SPONGE_RATE_SHAKE256];
    uint64_t signs;
    unsigned int end, offset = 8, i;
    uint32_t index;

    sponge_init(&s, SPONGE_RATE_SHAKE256, 0x1f);
    sponge_absorb(&s, seed, seed_len);
    sponge_squeeze(&s, block, sizeof(block));
    for (signs = 0, i = 0; i < 8; i++)
        signs |= (uint64_t)block[i] << (8 * i);

    lattice_zero(c);
    for (end = LATTICE_DEGREE - tau; end < LATTICE_DEGREE; end++) {
        do {
            if (offset == sizeof(block)) {
                sponge_squeeze(&s, block, sizeof(block));
                offset = 0;
            }
            index = block[offset++];
        } while (index > end);
        /* 把末尾位置原来的系数换到 index：已经写进去的值不能丢（Durstenfeld 洗牌） */
        c->c[end] = c->c[index];
        c->c[index] = lattice_mod_sub(1, (uint32_t)(signs & 1) * 2);
        signs >>= 1;
    }
    sponge_wipe(&s);
}

/* Algorithm 32：ExpandA，A[i][j] 的种子是 ρ‖j‖i（列号在前、行号在后） */
static void expand_a(const struct dsa_params *p, lattice_poly a[DSA_MAX_K][DSA_MAX_L], const uint8_t rho[32])
{
    uint8_t seed[34];
    unsigned int i, j;

    memcpy(seed, rho, 32);
    for (i = 0; i < p->k; i++)
        for (j = 0; j < p->l; j++) {
            seed[32] = (uint8_t)j;
            seed[33] = (uint8_t)i;
            sample_ntt(&a[i][j], seed);
        }
}

/* Algorithm 33：ExpandS，ρ′‖IntegerToBytes(r, 2)，r 从 0 开始，先 s1（l 个）再 s2（k 个） */
static void expand_s(const struct dsa_params *p, lattice_poly s1[DSA_MAX_L], lattice_poly s2[DSA_MAX_K],
                     const uint8_t rho_prime[64])
{
    uint8_t seed[66];
    unsigned int i, ctr = 0;

    memcpy(seed, rho_prime, 64);
    for (i = 0; i < p->l; i++, ctr++) {
        seed[64] = (uint8_t)ctr;
        seed[65] = (uint8_t)(ctr >> 8);
        sample_bounded(&s1[i], seed, p->eta);
    }
    for (i = 0; i < p->k; i++, ctr++) {
        seed[64] = (uint8_t)ctr;
        seed[65] = (uint8_t)(ctr >> 8);
        sample_bounded(&s2[i], seed, p->eta);
    }
    secure_wipe(seed, sizeof(seed));
}

/* Algorithm 34：ExpandMask，ρ′‖IntegerToBytes(κ + i, 2) → 32·(20 或 18) 字节 */
static void expand_mask(const struct dsa_params *p, lattice_poly y[DSA_MAX_L], const uint8_t rho_prime[64],
                        unsigned int kappa)
{
    uint8_t seed[66], buf[32 * 20];
    size_t len = p->gamma1 == DSA_GAMMA1_2_19 ? 32u * 20u : 32u * 18u;
    unsigned int i, idx;

    memcpy(seed, rho_prime, 64);
    for (i = 0; i < p->l; i++) {
        idx = kappa + i;
        seed[64] = (uint8_t)idx;
        seed[65] = (uint8_t)(idx >> 8);
        shake256(buf, len, seed, sizeof(seed));
        lattice_unpack_z(&y[i], buf, p->gamma1);
    }
    secure_wipe(seed, sizeof(seed));
    secure_wipe(buf, sizeof(buf));
}

/* ---------- 向量运算 ---------- */

/* w[i] = NTT⁻¹(Σ_j A[i][j] ∘ NTT(v[j]))，A 在 NTT 域，v 在普通域 */
static void matrix_mult(const struct dsa_params *p, const lattice_poly a[DSA_MAX_K][DSA_MAX_L],
                        const lattice_poly v[DSA_MAX_L], lattice_poly w[DSA_MAX_K])
{
    lattice_poly t, vn, acc;
    unsigned int i, j;

    for (i = 0; i < p->k; i++) {
        lattice_zero(&acc);
        for (j = 0; j < p->l; j++) {
            lattice_copy(&vn, &v[j]);
            lattice_ntt(&vn);
            lattice_multiply_ntt(&t, &a[i][j], &vn);
            lattice_add(&acc, &acc, &t);
        }
        lattice_inverse_ntt(&acc);
        lattice_copy(&w[i], &acc);
    }
}

/* out[i] = NTT⁻¹(c ∘ NTT(v[i]))，c 在 NTT 域（对应 FIPS 204 里 c 乘 s1 / s2 / t0） */
static void multiply_scalar(const lattice_poly *c, const lattice_poly v[], lattice_poly out[], unsigned int n)
{
    unsigned int i;

    for (i = 0; i < n; i++) {
        lattice_copy(&out[i], &v[i]);
        lattice_ntt(&out[i]);
        lattice_multiply_ntt(&out[i], c, &out[i]);
        lattice_inverse_ntt(&out[i]);
    }
}

/* 有符号系数取绝对值上限（r0 用，低位的值以 int32 给出） */
static uint32_t max_signed(const lattice_poly *p)
{
    uint32_t mx = 0, v;
    unsigned int i;

    for (i = 0; i < LATTICE_DEGREE; i++) {
        int32_t c = (int32_t)p->c[i];

        v = c < 0 ? (uint32_t)(-(int64_t)c) : (uint32_t)c;
        mx = v > mx ? v : mx;
    }
    return mx;
}

/* ---------- KeyGen（Algorithm 6） ---------- */

int dsa_keygen_internal(const struct dsa_params *p, uint8_t *pk, uint8_t *sk, const uint8_t xi[32])
{
    /* 大数组放堆里：模拟器也会在 ASYNC job 的协程栈（铜锁里只有 32KB）上被同步调用，
     * 而且多个工作线程会并发调用，不能再用函数内 static 数组或大栈帧 */
    const size_t na = (size_t)DSA_MAX_K * DSA_MAX_L;
    const size_t total = na + DSA_MAX_L + DSA_MAX_K + DSA_MAX_K;
    lattice_poly *mem = malloc(total * sizeof(*mem));
    lattice_poly (*a)[DSA_MAX_L];
    lattice_poly *s1, *s2, *t;
    lattice_poly t1, t0;
    uint8_t augmented[34], expanded[128];
    const uint8_t *rho = expanded, *rho_prime = expanded + 32, *kseed = expanded + 96;
    size_t enc = DSA_POLY_SECRET(p->eta);
    uint8_t *out;
    unsigned int i, j;

    if (mem == NULL)
        return 0;
    a = (lattice_poly (*)[DSA_MAX_L])mem;
    s1 = mem + na;
    s2 = s1 + DSA_MAX_L;
    t = s2 + DSA_MAX_K;

    /* (ρ, ρ′, K) = SHAKE256(ξ‖k‖l, 128)：k、l 各一个字节 */
    memcpy(augmented, xi, 32);
    augmented[32] = (uint8_t)p->k;
    augmented[33] = (uint8_t)p->l;
    shake256(expanded, sizeof(expanded), augmented, sizeof(augmented));

    expand_s(p, s1, s2, rho_prime);
    expand_a(p, a, rho);

    /* t = NTT⁻¹(A ∘ NTT(s1)) + s2 */
    matrix_mult(p, a, s1, t);
    for (i = 0; i < p->k; i++)
        lattice_add(&t[i], &t[i], &s2[i]);

    /* pk = ρ‖t1Encode；t0 写到 sk 的尾部 */
    memcpy(pk, rho, 32);
    for (i = 0; i < p->k; i++) {
        for (j = 0; j < LATTICE_DEGREE; j++)
            lattice_power2_round(t[i].c[j], &t1.c[j], &t0.c[j]);
        lattice_pack_t1(pk + 32 + 320 * i, &t1);
        lattice_pack_t0(sk + p->sk_bytes - 416 * (p->k - i), &t0);
    }

    /* sk = ρ‖K‖tr‖s1Encode‖s2Encode‖t0Encode，tr = SHAKE256(pk, 64) */
    memcpy(sk, rho, 32);
    memcpy(sk + 32, kseed, 32);
    shake256(sk + 64, 64, pk, p->pk_bytes);
    out = sk + 128;
    for (i = 0; i < p->l; i++, out += enc)
        lattice_pack_secret(out, &s1[i], p->eta);
    for (i = 0; i < p->k; i++, out += enc)
        lattice_pack_secret(out, &s2[i], p->eta);
    (void)out;

    secure_wipe(augmented, sizeof(augmented));
    secure_wipe(expanded, sizeof(expanded));
    secure_wipe(&t0, sizeof(t0));
    secure_wipe(mem, total * sizeof(*mem));
    free(mem);
    return 1;
}

/*
 * 从私钥重算公钥：sk 里的 ρ、s1、s2 → pk = ρ‖t1Encode。
 * 主机侧导入私钥时用（FIPS 204 §7.2 要把 pk 还回去），也用来校验 sk 里的 tr 是否和 pk 对得上。
 * 返回 1 成功、0 私钥编码非法（s1 / s2 的系数越界）。
 */
int dsa_public_from_private(const struct dsa_params *p, uint8_t *pk, const uint8_t *sk)
{
    const size_t na = (size_t)DSA_MAX_K * DSA_MAX_L;
    const size_t total = na + DSA_MAX_L + DSA_MAX_K + DSA_MAX_K;
    lattice_poly *mem = malloc(total * sizeof(*mem));
    lattice_poly (*a)[DSA_MAX_L];
    lattice_poly *s1, *s2, *t;
    lattice_poly t1, t0;
    const uint8_t *in = sk + 128;
    size_t enc = DSA_POLY_SECRET(p->eta);
    unsigned int i, j;
    int ok = 1;

    if (mem == NULL)
        return 0;
    a = (lattice_poly (*)[DSA_MAX_L])mem;
    s1 = mem + na;
    s2 = s1 + DSA_MAX_L;
    t = s2 + DSA_MAX_K;
    for (i = 0; i < p->l; i++, in += enc)
        ok &= lattice_unpack_secret(&s1[i], in, p->eta);
    for (i = 0; i < p->k; i++, in += enc)
        ok &= lattice_unpack_secret(&s2[i], in, p->eta);
    if (!ok) {
        secure_wipe(mem, total * sizeof(*mem));
        free(mem);
        return 0;
    }

    expand_a(p, a, sk);
    matrix_mult(p, a, s1, t);
    for (i = 0; i < p->k; i++)
        lattice_add(&t[i], &t[i], &s2[i]);

    memcpy(pk, sk, 32);
    for (i = 0; i < p->k; i++) {
        for (j = 0; j < LATTICE_DEGREE; j++)
            lattice_power2_round(t[i].c[j], &t1.c[j], &t0.c[j]);
        lattice_pack_t1(pk + 32 + 320 * i, &t1);
    }

    secure_wipe(&t0, sizeof(t0));
    secure_wipe(mem, total * sizeof(*mem));
    free(mem);
    return 1;
}

/* ---------- Sign（Algorithm 7） ---------- */

int dsa_sign_internal(const struct dsa_params *p, uint8_t *sig, const uint8_t *sk, const uint8_t *mu,
                      const uint8_t rnd[32])
{
    const size_t na = (size_t)DSA_MAX_K * DSA_MAX_L;
    const size_t total = na + DSA_MAX_L + DSA_MAX_K + DSA_MAX_K      /* s1 s2 t0 */
                         + DSA_MAX_L + DSA_MAX_L + DSA_MAX_K + DSA_MAX_K  /* y z w w1 */
                         + 1 + DSA_MAX_L + DSA_MAX_K + DSA_MAX_K + DSA_MAX_K + DSA_MAX_K; /* c cs1 cs2 ct0 hint r0 */
    lattice_poly *mem = malloc(total * sizeof(*mem));
    lattice_poly (*a)[DSA_MAX_L];
    lattice_poly *s1, *s2, *t0, *y, *z, *w, *w1, *c, *cs1, *cs2, *ct0, *hint, *r0;
    uint8_t rho_prime[64], c_tilde[64], w1_encoded[DSA_MAX_K * 192];
    const uint8_t *rho = sk, *kseed = sk + 32, *in = sk + 128;
    size_t enc = DSA_POLY_SECRET(p->eta), w1_poly = DSA_POLY_W1(p->gamma2);
    size_t w1_len = p->k * w1_poly, c_tilde_len = p->lambda / 4, z_len = DSA_POLY_Z(p->gamma1);
    unsigned int i, j, kappa = 0, attempt, ok = 0;
    uint32_t z_max, r0_max, ct0_max, ones;

    if (mem == NULL)
        return 0;
    a = (lattice_poly (*)[DSA_MAX_L])mem;
    s1 = mem + na;
    s2 = s1 + DSA_MAX_L;
    t0 = s2 + DSA_MAX_K;
    y = t0 + DSA_MAX_K;
    z = y + DSA_MAX_L;
    w = z + DSA_MAX_L;
    w1 = w + DSA_MAX_K;
    c = w1 + DSA_MAX_K;
    cs1 = c + 1;
    cs2 = cs1 + DSA_MAX_L;
    ct0 = cs2 + DSA_MAX_K;
    hint = ct0 + DSA_MAX_K;
    r0 = hint + DSA_MAX_K;
    for (i = 0; i < p->l; i++, in += enc)
        if (!lattice_unpack_secret(&s1[i], in, p->eta)) {
            secure_wipe(mem, total * sizeof(*mem));
            free(mem);
            return -1;
        }
    for (i = 0; i < p->k; i++, in += enc)
        if (!lattice_unpack_secret(&s2[i], in, p->eta)) {
            secure_wipe(mem, total * sizeof(*mem));
            free(mem);
            return -1;
        }
    for (i = 0; i < p->k; i++, in += 416)
        lattice_unpack_t0(&t0[i], in);

    expand_a(p, a, rho);
    {
        /* ρ″ = SHAKE256(K‖rnd‖μ, 64) */
        struct sponge_state s;

        sponge_init(&s, SPONGE_RATE_SHAKE256, 0x1f);
        sponge_absorb(&s, kseed, 32);
        sponge_absorb(&s, rnd, 32);
        sponge_absorb(&s, mu, 64);
        sponge_squeeze(&s, rho_prime, sizeof(rho_prime));
        sponge_wipe(&s);
    }

    for (attempt = 0; attempt < DSA_MAX_ATTEMPTS && !ok; attempt++, kappa += p->l) {
        expand_mask(p, y, rho_prime, kappa);
        matrix_mult(p, a, y, w);                        /* w = A ∘ NTT(y) */
        for (i = 0; i < p->k; i++) {
            for (j = 0; j < LATTICE_DEGREE; j++)
                w1[i].c[j] = lattice_high_bits(w[i].c[j], p->gamma2);
            lattice_pack_w1(w1_encoded + i * w1_poly, &w1[i], p->gamma2);
        }
        {
            /* c̃ = SHAKE256(μ‖w1Encode(w1), λ/4) */
            struct sponge_state s;

            sponge_init(&s, SPONGE_RATE_SHAKE256, 0x1f);
            sponge_absorb(&s, mu, 64);
            sponge_absorb(&s, w1_encoded, w1_len);
            sponge_squeeze(&s, c_tilde, c_tilde_len);
            sponge_wipe(&s);
        }
        sample_in_ball(c, c_tilde, c_tilde_len, p->tau);
        lattice_ntt(c);

        multiply_scalar(c, s1, cs1, p->l);
        multiply_scalar(c, s2, cs2, p->k);
        for (i = 0; i < p->l; i++)
            lattice_add(&z[i], &y[i], &cs1[i]);         /* z = y + c·s1 */

        /* r0 = LowBits(w − c·s2)，w 保持原值（MakeHint 还要用） */
        for (i = 0; i < p->k; i++) {
            for (j = 0; j < LATTICE_DEGREE; j++) {
                uint32_t d = lattice_mod_sub(w[i].c[j], cs2[i].c[j]);

                r0[i].c[j] = (uint32_t)lattice_low_bits(d, p->gamma2);
            }
        }

        z_max = 0;
        for (i = 0; i < p->l; i++)
            z_max = lattice_max_abs(&z[i]) > z_max ? lattice_max_abs(&z[i]) : z_max;
        r0_max = 0;
        for (i = 0; i < p->k; i++)
            r0_max = max_signed(&r0[i]) > r0_max ? max_signed(&r0[i]) : r0_max;
        ok = !(lattice_barrier(z_max >= p->gamma1 - p->beta)
               | lattice_barrier(r0_max >= p->gamma2 - p->beta));
        if (!ok)
            continue;

        multiply_scalar(c, t0, ct0, p->k);
        for (i = 0; i < p->k; i++) {
            for (j = 0; j < LATTICE_DEGREE; j++)
                hint[i].c[j] = lattice_make_hint(ct0[i].c[j], cs2[i].c[j], p->gamma2, w[i].c[j]);
        }
        ct0_max = 0;
        ones = 0;
        for (i = 0; i < p->k; i++) {
            ct0_max = lattice_max_abs(&ct0[i]) > ct0_max ? lattice_max_abs(&ct0[i]) : ct0_max;
            ones += lattice_count_ones(&hint[i]);
        }
        ok = !(lattice_barrier(ct0_max >= p->gamma2) | lattice_barrier(p->omega < ones));
    }

    if (ok) {
        size_t out = 0;

        memcpy(sig, c_tilde, c_tilde_len);
        out += c_tilde_len;
        for (i = 0; i < p->l; i++, out += z_len)
            lattice_pack_z(sig + out, &z[i], p->gamma1);
        lattice_pack_hint(sig + out, hint, p->k, p->omega);
    }

    secure_wipe(mem, total * sizeof(*mem));
    free(mem);
    secure_wipe(rho_prime, sizeof(rho_prime));
    secure_wipe(w1_encoded, sizeof(w1_encoded));
    return ok;
}

/* ---------- Verify（Algorithm 8） ---------- */

int dsa_verify_internal(const struct dsa_params *p, const uint8_t *pk, const uint8_t *mu, const uint8_t *sig)
{
    const size_t na = (size_t)DSA_MAX_K * DSA_MAX_L;
    const size_t total = na + DSA_MAX_K + DSA_MAX_L + DSA_MAX_K
                         + DSA_MAX_K + DSA_MAX_K + DSA_MAX_K + 1;
    lattice_poly *mem = malloc(total * sizeof(*mem));
    lattice_poly (*a)[DSA_MAX_L];
    lattice_poly *t1, *z, *hint, *az, *ct1, *w1, *c;
    uint8_t c_tilde[64], check[64], w1_encoded[DSA_MAX_K * 192];
    size_t w1_poly = DSA_POLY_W1(p->gamma2), w1_len = p->k * w1_poly;
    size_t c_tilde_len = p->lambda / 4, z_len = DSA_POLY_Z(p->gamma1);
    const uint8_t *in = sig + c_tilde_len;
    unsigned int i, j;
    uint32_t z_max = 0, ones = 0;
    int pass = 1, result;

    if (mem == NULL)
        return 0;
    a = (lattice_poly (*)[DSA_MAX_L])mem;
    t1 = mem + na;
    z = t1 + DSA_MAX_K;
    hint = z + DSA_MAX_L;
    az = hint + DSA_MAX_K;
    ct1 = az + DSA_MAX_K;
    w1 = ct1 + DSA_MAX_K;
    c = w1 + DSA_MAX_K;

    memcpy(c_tilde, sig, c_tilde_len);
    for (i = 0; i < p->l; i++, in += z_len) {
        lattice_unpack_z(&z[i], in, p->gamma1);
        z_max = lattice_max_abs(&z[i]) > z_max ? lattice_max_abs(&z[i]) : z_max;
    }
    /* HintBitUnpack 不合法（计数不单调、索引不递增、尾部非零）按“不通过”处理，不是错误 */
    if (!lattice_unpack_hint(hint, in, p->k, p->omega))
        pass = 0;
    for (i = 0; i < p->k; i++)
        ones += lattice_count_ones(&hint[i]);
    pass &= ones <= p->omega;

    expand_a(p, a, pk);
    sample_in_ball(c, c_tilde, c_tilde_len, p->tau);
    lattice_ntt(c);

    for (i = 0; i < p->k; i++)
        lattice_unpack_t1(&t1[i], pk + 32 + 320 * i);

    /* ct1 = NTT(c) ∘ NTT(t1·2^13)；w ≈ NTT⁻¹(A ∘ NTT(z) − ct1) */
    for (i = 0; i < p->k; i++) {
        lattice_copy(&ct1[i], &t1[i]);
        lattice_scale_power2(&ct1[i]);
        lattice_ntt(&ct1[i]);
        lattice_multiply_ntt(&ct1[i], c, &ct1[i]);
        lattice_inverse_ntt(&ct1[i]);
    }
    matrix_mult(p, a, z, az);

    for (i = 0; i < p->k; i++) {
        for (j = 0; j < LATTICE_DEGREE; j++) {
            uint32_t w = lattice_mod_sub(az[i].c[j], ct1[i].c[j]);

            w1[i].c[j] = lattice_use_hint(hint[i].c[j], w, p->gamma2);
        }
        lattice_pack_w1(w1_encoded + i * w1_poly, &w1[i], p->gamma2);
    }
    {
        struct sponge_state s;

        sponge_init(&s, SPONGE_RATE_SHAKE256, 0x1f);
        sponge_absorb(&s, mu, 64);
        sponge_absorb(&s, w1_encoded, w1_len);
        sponge_squeeze(&s, check, c_tilde_len);
        sponge_wipe(&s);
    }
    result = pass && z_max < p->gamma1 - p->beta && memcmp(check, c_tilde, c_tilde_len) == 0;
    free(mem);
    return result;
}
