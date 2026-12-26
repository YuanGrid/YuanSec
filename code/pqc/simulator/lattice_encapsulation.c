/*
 * ML-KEM（FIPS 203）：K-PKE 和 ML-KEM 的确定性内部函数
 * Copyright (c) 2026 苏州垣易科技有限公司（YuanGrid）
 */
#include <stdlib.h>
#include <string.h>
#include "device_request.h"
#include "lattice_encapsulation.h"
#include "polynomial_ring.h"
#include "sponge_function.h"

/* 表 2：参数集；长度见表 3 */
static const struct kem_params param_sets[] = {
    { YPQC_ALG_ML_KEM_512,  "ML-KEM-512",  2, 3, 2, 10, 4,  512, 128, 1,  800, 1632,  768 },
    { YPQC_ALG_ML_KEM_768,  "ML-KEM-768",  3, 2, 2, 10, 4,  768, 192, 3, 1184, 2400, 1088 },
    { YPQC_ALG_ML_KEM_1024, "ML-KEM-1024", 4, 2, 2, 11, 5, 1024, 256, 5, 1568, 3168, 1568 },
};

const struct kem_params *kem_params_for(unsigned int alg)
{
    size_t i;

    for (i = 0; i < sizeof(param_sets) / sizeof(param_sets[0]); i++)
        if (param_sets[i].alg == alg)
            return &param_sets[i];
    return NULL;
}

void secure_wipe(void *buf, size_t len)
{
    volatile uint8_t *p = buf;

    while (len--)
        *p++ = 0;
}

typedef ring_poly poly_vector[KEM_MAX_K];

/* PRF_η(s, b) = SHAKE256(s‖b, 64η)，然后 SamplePolyCBD_η */
static void sample_noise(ring_poly *f, const uint8_t seed[32], uint8_t nonce, unsigned int eta)
{
    uint8_t in[33], buf[64 * 3];

    memcpy(in, seed, 32);
    in[32] = nonce;
    shake256(buf, 64 * eta, in, sizeof(in));
    ring_sample_cbd(f, buf, eta);
    secure_wipe(buf, sizeof(buf));
    secure_wipe(in, sizeof(in));
}

/* Â[i][j] = SampleNTT(ρ‖j‖i)；transpose 时生成 Âᵀ */
static void generate_matrix(poly_vector a[KEM_MAX_K], const uint8_t rho[32], unsigned int k, int transpose)
{
    uint8_t seed[34];
    unsigned int i, j;

    memcpy(seed, rho, 32);
    for (i = 0; i < k; i++) {
        for (j = 0; j < k; j++) {
            seed[32] = (uint8_t)(transpose ? i : j);
            seed[33] = (uint8_t)(transpose ? j : i);
            ring_sample_ntt(&a[i][j], seed);
        }
    }
}

/* r = Σ_j a[j] ∘ b[j]（NTT 域内积） */
static void inner_product(ring_poly *r, const ring_poly *a, const ring_poly *b, unsigned int k)
{
    unsigned int j;

    memset(r, 0, sizeof(*r));
    for (j = 0; j < k; j++)
        ring_multiply_add(r, &a[j], &b[j]);
}

/* Algorithm 13：K-PKE.KeyGen(d)，ek_pke = 384k + 32 字节，dk_pke = 384k 字节 */
static int pke_keygen(const struct kem_params *p, uint8_t *ek, uint8_t *dk, const uint8_t d[32])
{
    /* 模拟器会在 ASYNC job 的 32KB 协程栈上同步调用，数组放堆里（也保证多线程可重入） */
    const size_t n_poly = (size_t)KEM_MAX_K * KEM_MAX_K + 3 * KEM_MAX_K;
    ring_poly *mem = malloc(n_poly * sizeof(*mem));
    unsigned int i, k = p->k;
    uint8_t buf[33], g[64];
    const uint8_t *rho = g, *sigma = g + 32;
    poly_vector *a;
    ring_poly *s, *e, *t;
    uint8_t nonce = 0;

    if (mem == NULL)
        return 0;
    a = (poly_vector *)mem;
    s = mem + KEM_MAX_K * KEM_MAX_K;
    e = s + KEM_MAX_K;
    t = e + KEM_MAX_K;

    memcpy(buf, d, 32);
    buf[32] = (uint8_t)k;
    sha3_512(g, buf, sizeof(buf));
    generate_matrix(a, rho, k, 0);
    for (i = 0; i < k; i++)
        sample_noise(&s[i], sigma, nonce++, p->eta1);
    for (i = 0; i < k; i++)
        sample_noise(&e[i], sigma, nonce++, p->eta1);
    for (i = 0; i < k; i++) {
        ring_ntt(&s[i]);
        ring_ntt(&e[i]);
    }
    for (i = 0; i < k; i++) {
        inner_product(&t[i], a[i], s, k);
        ring_add(&t[i], &t[i], &e[i]);
    }
    for (i = 0; i < k; i++) {
        ring_byte_encode(ek + 384 * i, &t[i], 12);
        ring_byte_encode(dk + 384 * i, &s[i], 12);
    }
    memcpy(ek + 384 * k, rho, 32);
    secure_wipe(buf, sizeof(buf));
    secure_wipe(g, sizeof(g));
    secure_wipe(mem, n_poly * sizeof(*mem));
    free(mem);
    return 1;
}

/* Algorithm 14：K-PKE.Encrypt(ek_pke, m, r)，c = ct_bytes */
static int pke_encrypt(const struct kem_params *p, uint8_t *c, const uint8_t *ek,
                       const uint8_t m[32], const uint8_t r[32])
{
    const size_t n_poly = (size_t)KEM_MAX_K * KEM_MAX_K + 4 * KEM_MAX_K + 3;
    ring_poly *mem = malloc(n_poly * sizeof(*mem));
    unsigned int i, k = p->k;
    poly_vector *at;
    ring_poly *t, *y, *e1, *u, *e2, *mu, *v;
    uint8_t nonce = 0;

    if (mem == NULL)
        return 0;
    at = (poly_vector *)mem;
    t = mem + KEM_MAX_K * KEM_MAX_K;
    y = t + KEM_MAX_K;
    e1 = y + KEM_MAX_K;
    u = e1 + KEM_MAX_K;
    e2 = u + KEM_MAX_K;
    mu = e2 + 1;
    v = mu + 1;

    for (i = 0; i < k; i++)
        ring_byte_decode(&t[i], ek + 384 * i, 12);
    generate_matrix(at, ek + 384 * k, k, 1);
    for (i = 0; i < k; i++)
        sample_noise(&y[i], r, nonce++, p->eta1);
    for (i = 0; i < k; i++)
        sample_noise(&e1[i], r, nonce++, p->eta2);
    sample_noise(e2, r, nonce, p->eta2);
    for (i = 0; i < k; i++)
        ring_ntt(&y[i]);

    /* u = NTT⁻¹(Âᵀ ∘ ŷ) + e1 */
    for (i = 0; i < k; i++) {
        inner_product(&u[i], at[i], y, k);
        ring_inverse_ntt(&u[i]);
        ring_add(&u[i], &u[i], &e1[i]);
    }
    /* μ = Decompress_1(ByteDecode_1(m))；v = NTT⁻¹(t̂ᵀ ∘ ŷ) + e2 + μ */
    ring_byte_decode(mu, m, 1);
    ring_decompress(mu, 1);
    inner_product(v, t, y, k);
    ring_inverse_ntt(v);
    ring_add(v, v, e2);
    ring_add(v, v, mu);

    for (i = 0; i < k; i++) {
        ring_compress(&u[i], p->du);
        ring_byte_encode(c + 32 * p->du * i, &u[i], p->du);
    }
    ring_compress(v, p->dv);
    ring_byte_encode(c + 32 * p->du * k, v, p->dv);

    secure_wipe(mem, n_poly * sizeof(*mem));
    free(mem);
    return 1;
}

/* Algorithm 15：K-PKE.Decrypt(dk_pke, c)，m = 32 字节 */
static void pke_decrypt(const struct kem_params *p, uint8_t m[32], const uint8_t *dk, const uint8_t *c)
{
    unsigned int i, k = p->k;
    poly_vector u, s;
    ring_poly v, w;

    for (i = 0; i < k; i++) {
        ring_byte_decode(&u[i], c + 32 * p->du * i, p->du);
        ring_decompress(&u[i], p->du);
        ring_ntt(&u[i]);
        ring_byte_decode(&s[i], dk + 384 * i, 12);
    }
    ring_byte_decode(&v, c + 32 * p->du * k, p->dv);
    ring_decompress(&v, p->dv);

    /* w = v − NTT⁻¹(ŝᵀ ∘ NTT(u)) */
    inner_product(&w, s, u, k);
    ring_inverse_ntt(&w);
    ring_subtract(&w, &v, &w);
    ring_compress(&w, 1);
    ring_byte_encode(m, &w, 1);

    secure_wipe(s, sizeof(s));
    secure_wipe(&w, sizeof(w));
}

int kem_keygen_internal(const struct kem_params *p, uint8_t *ek, uint8_t *dk,
                        const uint8_t d[32], const uint8_t z[32])
{
    size_t pke = 384 * p->k;

    /* dk = dk_pke ‖ ek ‖ H(ek) ‖ z */
    if (!pke_keygen(p, ek, dk, d))
        return 0;
    memcpy(dk + pke, ek, p->ek_bytes);
    sha3_256(dk + pke + p->ek_bytes, ek, p->ek_bytes);
    memcpy(dk + pke + p->ek_bytes + 32, z, 32);
    return 1;
}

int kem_encaps_internal(const struct kem_params *p, uint8_t K[32], uint8_t *c,
                        const uint8_t *ek, const uint8_t m[32])
{
    uint8_t buf[64], g[64];
    int ok;

    /* (K, r) = G(m ‖ H(ek)) */
    memcpy(buf, m, 32);
    sha3_256(buf + 32, ek, p->ek_bytes);
    sha3_512(g, buf, sizeof(buf));
    ok = pke_encrypt(p, c, ek, m, g + 32);
    if (ok)
        memcpy(K, g, 32);
    secure_wipe(buf, sizeof(buf));
    secure_wipe(g, sizeof(g));
    return ok;
}

int kem_decaps_internal(const struct kem_params *p, uint8_t K[32],
                        const uint8_t *dk, const uint8_t *c)
{
    size_t pke = 384 * p->k, i;
    const uint8_t *ek = dk + pke, *h = ek + p->ek_bytes, *z = h + 32;
    uint8_t buf[64], g[64], reject[32], c2[KEM_MAX_CT_BYTES];
    uint8_t zc[32 + KEM_MAX_CT_BYTES];
    uint8_t diff = 0, mask;
    int ok;

    /* m' = Decrypt(dk_pke, c)；(K', r') = G(m' ‖ h)；K̄ = J(z ‖ c) */
    pke_decrypt(p, buf, dk, c);
    memcpy(buf + 32, h, 32);
    sha3_512(g, buf, sizeof(buf));
    memcpy(zc, z, 32);
    memcpy(zc + 32, c, p->ct_bytes);
    shake256(reject, 32, zc, 32 + p->ct_bytes);

    /* c' = Encrypt(ek_pke, m', r')；c ≠ c' 时取 K̄（常数时间比较和选择） */
    ok = pke_encrypt(p, c2, ek, buf, g + 32);
    if (ok) {
        for (i = 0; i < p->ct_bytes; i++)
            diff |= c[i] ^ c2[i];
        mask = (uint8_t)(((uint32_t)diff - 1) >> 8);     /* diff == 0 时全 1 */
        for (i = 0; i < 32; i++)
            K[i] = (uint8_t)((g[i] & mask) | (reject[i] & ~mask));
    }

    secure_wipe(buf, sizeof(buf));
    secure_wipe(g, sizeof(g));
    secure_wipe(reject, sizeof(reject));
    secure_wipe(zc, sizeof(zc));
    return ok;
}

int kem_check_vector(const struct kem_params *p, const uint8_t *bytes)
{
    uint8_t buf[384];
    ring_poly f;
    unsigned int i;

    /* ByteEncode_12(ByteDecode_12(bytes[384i : 384i+384])) 必须等于原值，即每个系数 < q */
    for (i = 0; i < p->k; i++) {
        ring_byte_decode(&f, bytes + 384 * i, 12);
        ring_byte_encode(buf, &f, 12);
        if (memcmp(buf, bytes + 384 * i, 384) != 0)
            return 0;
    }
    return 1;
}

int kem_check_encaps_key(const struct kem_params *p, const uint8_t *ek)
{
    return kem_check_vector(p, ek);
}

int kem_check_decaps_key(const struct kem_params *p, const uint8_t *dk)
{
    size_t pke = 384 * p->k;
    uint8_t h[32];

    /* H(dk[384k : 768k+32]) 必须等于 dk[768k+32 : 768k+64] */
    sha3_256(h, dk + pke, p->ek_bytes);
    return memcmp(h, dk + pke + p->ek_bytes, 32) == 0;
}
