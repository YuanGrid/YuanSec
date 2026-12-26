/*
 * SM4 工作模式：ECB / CBC / CTR / GCM / CCM / XTS
 * Copyright (c) 2026 苏州垣易科技有限公司（YuanGrid）
 */
#include <string.h>
#include "cipher_modes.h"
#include "lattice_encapsulation.h"     /* secure_wipe */

#define BLK SM4_BLOCK_BYTES

static void xor_block(uint8_t *out, const uint8_t *a, const uint8_t *b, size_t n)
{
    size_t i;

    for (i = 0; i < n; i++)
        out[i] = a[i] ^ b[i];
}

void sm4_ecb_crypt(const struct sm4_key *ks, int decrypt, const uint8_t *in, uint8_t *out, size_t len)
{
    size_t off;

    for (off = 0; off + BLK <= len; off += BLK) {
        if (decrypt)
            sm4_decrypt_block(ks, in + off, out + off);
        else
            sm4_encrypt_block(ks, in + off, out + off);
    }
}

void sm4_cbc_crypt(const struct sm4_key *ks, int decrypt, const uint8_t iv[BLK],
                   const uint8_t *in, uint8_t *out, size_t len)
{
    uint8_t chain[BLK], saved[BLK], t[BLK];
    size_t off;

    memcpy(chain, iv, BLK);
    for (off = 0; off + BLK <= len; off += BLK) {
        if (decrypt) {              /* P = D(C) ⊕ C(i−1)，各块独立，硬件可以流水 */
            memcpy(saved, in + off, BLK);
            sm4_decrypt_block(ks, saved, t);
            xor_block(out + off, t, chain, BLK);
            memcpy(chain, saved, BLK);
        } else {                    /* C = E(P ⊕ C(i−1))，串行，硬件要多个请求交织 */
            xor_block(t, in + off, chain, BLK);
            sm4_encrypt_block(ks, t, out + off);
            memcpy(chain, out + off, BLK);
        }
    }
    secure_wipe(t, sizeof(t));
    secure_wipe(chain, sizeof(chain));
}

/* 计数块按大端加 1；width = 16 是 CTR 的整块加 1，width = 4 是 GCM 的 inc32 */
static void counter_increment(uint8_t ctr[BLK], unsigned int width)
{
    unsigned int i;

    for (i = 0; i < width; i++)
        if (++ctr[BLK - 1 - i] != 0)
            break;
}

static void counter_crypt(const struct sm4_key *ks, uint8_t ctr[BLK], unsigned int width,
                          const uint8_t *in, uint8_t *out, size_t len)
{
    uint8_t ks_block[BLK];
    size_t off, n;

    for (off = 0; off < len; off += n) {
        n = len - off < BLK ? len - off : BLK;
        sm4_encrypt_block(ks, ctr, ks_block);
        xor_block(out + off, in + off, ks_block, n);
        counter_increment(ctr, width);
    }
    secure_wipe(ks_block, sizeof(ks_block));
}

void sm4_ctr_crypt(const struct sm4_key *ks, const uint8_t counter[BLK], const uint8_t *in, uint8_t *out, size_t len)
{
    uint8_t ctr[BLK];

    memcpy(ctr, counter, BLK);
    counter_crypt(ks, ctr, BLK, in, out, len);
}

static uint64_t load64(const uint8_t *p)
{
    uint64_t v = 0;
    unsigned int i;

    for (i = 0; i < 8; i++)
        v = (v << 8) | p[i];
    return v;
}

static void store64(uint8_t *p, uint64_t v)
{
    unsigned int i;

    for (i = 0; i < 8; i++)
        p[i] = (uint8_t)(v >> (56 - 8 * i));
}

/*
 * SP 800-38D 算法 1：Z = 0，V = h；对 x 的第 i 位（i = 0 是第 0 字节最高位）：x_i = 1 时 Z ⊕= V；
 * V 的第 127 位为 0 时 V >>= 1，否则 V = (V >> 1) ⊕ R，R = 11100001‖0^120。逐位实现，不追求速度。
 */
void ghash_multiply(uint8_t x[BLK], const uint8_t h[BLK])
{
    uint64_t zh = 0, zl = 0, vh = load64(h), vl = load64(h + 8), mask, lsb;
    unsigned int i;

    for (i = 0; i < 128; i++) {
        mask = 0 - (uint64_t)((x[i / 8] >> (7 - i % 8)) & 1);
        zh ^= vh & mask;
        zl ^= vl & mask;
        lsb = 0 - (vl & 1);
        vl = (vl >> 1) | (vh << 63);
        vh = (vh >> 1) ^ (0xe100000000000000ull & lsb);
    }
    store64(x, zh);
    store64(x + 8, zl);
}

/* GHASH 吸收一段数据，最后不足 16 字节的部分补零 */
static void ghash_absorb(uint8_t y[BLK], const uint8_t h[BLK], const uint8_t *data, size_t len)
{
    size_t off, n, i;

    for (off = 0; off < len; off += n) {
        n = len - off < BLK ? len - off : BLK;
        for (i = 0; i < n; i++)
            y[i] ^= data[off + i];
        ghash_multiply(y, h);
    }
}

static void ghash_lengths(uint8_t y[BLK], const uint8_t h[BLK], uint64_t a_bytes, uint64_t c_bytes)
{
    uint8_t lens[BLK];

    store64(lens, a_bytes * 8);
    store64(lens + 8, c_bytes * 8);
    ghash_absorb(y, h, lens, BLK);
}

void sm4_gcm_j0(const struct sm4_key *ks, const uint8_t *iv, size_t iv_len, uint8_t j0[BLK])
{
    uint8_t h[BLK] = { 0 };

    if (iv_len == 12) {
        memcpy(j0, iv, 12);
        j0[12] = j0[13] = j0[14] = 0;
        j0[15] = 1;
        return;
    }
    sm4_encrypt_block(ks, h, h);
    memset(j0, 0, BLK);
    ghash_absorb(j0, h, iv, iv_len);
    ghash_lengths(j0, h, 0, iv_len);
    secure_wipe(h, sizeof(h));
}

void sm4_gcm_crypt(const struct sm4_key *ks, int decrypt, const uint8_t j0[BLK],
                   const uint8_t *aad, size_t aad_len, const uint8_t *in, uint8_t *out, size_t len,
                   uint8_t tag[GCM_TAG_BYTES])
{
    uint8_t h[BLK] = { 0 }, y[BLK] = { 0 }, ctr[BLK], ek_j0[BLK];

    sm4_encrypt_block(ks, h, h);                /* H = E_K(0^128) */
    sm4_encrypt_block(ks, j0, ek_j0);           /* tag 的掩码 E_K(J0) */
    ghash_absorb(y, h, aad, aad_len);
    if (decrypt)                                /* GHASH 总是吸收密文：解密先吸收输入 */
        ghash_absorb(y, h, in, len);
    memcpy(ctr, j0, BLK);
    counter_increment(ctr, 4);                  /* 数据从 inc32(J0) 开始 */
    counter_crypt(ks, ctr, 4, in, out, len);
    if (!decrypt)
        ghash_absorb(y, h, out, len);
    ghash_lengths(y, h, aad_len, len);
    xor_block(tag, y, ek_j0, GCM_TAG_BYTES);
    secure_wipe(h, sizeof(h));
    secure_wipe(y, sizeof(y));
    secure_wipe(ek_j0, sizeof(ek_j0));
}


/*
 * ---------- CCM（NIST SP 800-38C / RFC 3610） ----------
 * 计数器块 A_i = flags(L−1)‖nonce‖[i]_L；B0 = flags‖nonce‖[len]_L，
 * flags = (AAD ? 0x40 : 0) | (((tag_len − 2) / 2) << 3) | (L − 1)。
 */
static void ccm_counter_block(uint8_t blk[BLK], const uint8_t *nonce, size_t nonce_len, uint64_t value)
{
    size_t i, L = 15 - nonce_len;

    memset(blk, 0, BLK);
    blk[0] = (uint8_t)(L - 1);
    memcpy(blk + 1, nonce, nonce_len);
    for (i = 0; i < L; i++)
        blk[15 - i] = (uint8_t)(value >> (8 * i));
}

static void ccm_mac_update(uint8_t mac[BLK], const struct sm4_key *ks, const uint8_t *data, size_t len)
{
    uint8_t blk[BLK];
    size_t off, n, i;

    for (off = 0; off < len; off += n) {
        n = len - off < BLK ? len - off : BLK;
        memset(blk, 0, BLK);
        memcpy(blk, data + off, n);
        for (i = 0; i < BLK; i++)
            mac[i] ^= blk[i];
        sm4_encrypt_block(ks, mac, mac);
    }
}

/* AAD 的编码：前导长度域（< 0xFF00 用 2 字节，否则 0xFFFE + 4 字节）+ AAD，补零到 16 的倍数 */
static void ccm_mac_aad(uint8_t mac[BLK], const struct sm4_key *ks, const uint8_t *aad, size_t aad_len)
{
    uint8_t hdr[6], blk[BLK];
    size_t hdr_len, off, n, i;

    if (aad_len < 0xff00) {
        hdr[0] = (uint8_t)(aad_len >> 8);
        hdr[1] = (uint8_t)aad_len;
        hdr_len = 2;
    } else {
        hdr[0] = 0xff;
        hdr[1] = 0xfe;
        for (i = 0; i < 4; i++)
            hdr[2 + i] = (uint8_t)(aad_len >> (8 * (3 - i)));
        hdr_len = 6;
    }
    for (i = 0; i < BLK; i++) {
        size_t k = (size_t)i;

        if (k < hdr_len)
            blk[i] = hdr[k];
        else if (k - hdr_len < aad_len)
            blk[i] = aad[k - hdr_len];
        else
            blk[i] = 0;
    }
    for (n = 0; n < BLK; n++)
        mac[n] ^= blk[n];
    sm4_encrypt_block(ks, mac, mac);
    off = BLK - hdr_len;                /* 已经吸收的 AAD 字节数 */
    while (off < aad_len) {
        memset(blk, 0, BLK);
        n = aad_len - off < BLK ? aad_len - off : BLK;
        memcpy(blk, aad + off, n);
        for (i = 0; i < BLK; i++)
            mac[i] ^= blk[i];
        sm4_encrypt_block(ks, mac, mac);
        off += n;
    }
}

static void ccm_ctr_crypt(const struct sm4_key *ks, const uint8_t *nonce, size_t nonce_len,
                          const uint8_t *in, uint8_t *out, size_t len)
{
    uint8_t ctr[BLK], stream[BLK];
    size_t off, n, i;
    uint64_t c = 1;

    for (off = 0; off < len; off += n, c++) {
        n = len - off < BLK ? len - off : BLK;
        ccm_counter_block(ctr, nonce, nonce_len, c);
        sm4_encrypt_block(ks, ctr, stream);
        for (i = 0; i < n; i++)
            out[off + i] = in[off + i] ^ stream[i];
    }
    secure_wipe(stream, sizeof(stream));
}

void sm4_ccm_crypt(const struct sm4_key *ks, int decrypt, const uint8_t *nonce, size_t nonce_len,
                   const uint8_t *aad, size_t aad_len, size_t tag_len,
                   const uint8_t *in, uint8_t *out, size_t len, uint8_t tag[GCM_TAG_BYTES])
{
    uint8_t mac[BLK], b0[BLK], s0[BLK];
    size_t L = 15 - nonce_len, i;

    /* B0 */
    memset(b0, 0, BLK);
    b0[0] = (uint8_t)((aad_len != 0 ? 0x40 : 0) | (((tag_len - 2) / 2) << 3) | (L - 1));
    memcpy(b0 + 1, nonce, nonce_len);
    for (i = 0; i < L; i++)
        b0[15 - i] = (uint8_t)(len >> (8 * i));
    sm4_encrypt_block(ks, b0, mac);

    if (aad_len != 0)
        ccm_mac_aad(mac, ks, aad, aad_len);

    if (!decrypt) {
        /* 加密：先对明文算 MAC（支持 in == out），再做 CTR */
        ccm_mac_update(mac, ks, in, len);
        ccm_ctr_crypt(ks, nonce, nonce_len, in, out, len);
    } else {
        /* 解密：先 CTR 得到明文，再对明文算 MAC；tag 由主机比较 */
        ccm_ctr_crypt(ks, nonce, nonce_len, in, out, len);
        ccm_mac_update(mac, ks, out, len);
    }

    /* S0 = E(A_0)：A_0 就是计数器为 0 的块 */
    ccm_counter_block(b0, nonce, nonce_len, 0);
    sm4_encrypt_block(ks, b0, s0);
    for (i = 0; i < tag_len; i++)
        tag[i] = (uint8_t)(mac[i] ^ s0[i]);
    secure_wipe(mac, sizeof(mac));
    secure_wipe(s0, sizeof(s0));
}

/* ---------- XTS（GB/T 17964-2021 / IEEE 1619-2007） ---------- */

/*
 * 调柄乘 α / α⁻¹：
 *   IEEE：把 tweak 当小端 128 位整数，乘 x（左移 1 位，溢出时低字节异或 0x87）；
 *   GB/T 17964-2021：按大端 128 位表示右移 1 位，移出的位在本端异或 0xe1。
 * 与铜锁 crypto/modes/xts128.c / xts128gb.c 逐位一致。
 */
static void xts_mul_tweak(uint8_t t[BLK], int ieee)
{
    unsigned int i;

    if (ieee) {
        uint8_t res = (t[15] & 0x80) ? 0x87 : 0, carry = 0;

        for (i = 0; i < BLK; i++) {
            uint8_t next = (uint8_t)((t[i] << 1) | carry);

            carry = (uint8_t)(t[i] >> 7);
            t[i] = next;
        }
        t[0] ^= res;
    } else {
        uint8_t carry = 0, res;

        res = 0;
        for (i = 0; i < BLK; i++) {
            res = (uint8_t)((t[i] << 7) & 0x80);
            t[i] = (uint8_t)((t[i] >> 1) + carry);
            carry = res;
        }
        if (res)
            t[0] ^= 0xe1;
    }
}

void sm4_xts_crypt(const struct sm4_key *ks1, const struct sm4_key *ks2, int ieee, int decrypt,
                   const uint8_t tweak[SM4_BLOCK_BYTES], const uint8_t *in, uint8_t *out, size_t len)
{
    uint8_t t[BLK], t1[BLK], scratch[BLK];
    const uint8_t *ip = in;
    uint8_t *op = out;
    size_t l = len, i;

    if (len < BLK)
        return;
    memcpy(t, tweak, BLK);
    sm4_encrypt_block(ks2, t, t);       /* T_0 = E_{K2}(IV) */

    if (decrypt && (len % BLK))
        l -= BLK;                       /* 解密时最后一组完整密文留到 CTS 分支处理 */

    while (l >= BLK) {
        for (i = 0; i < BLK; i++)
            scratch[i] = (uint8_t)(ip[i] ^ t[i]);
        if (decrypt)
            sm4_decrypt_block(ks1, scratch, scratch);
        else
            sm4_encrypt_block(ks1, scratch, scratch);
        for (i = 0; i < BLK; i++)
            scratch[i] ^= t[i];
        memcpy(op, scratch, BLK);
        ip += BLK;
        op += BLK;
        l -= BLK;
        if (l == 0)
            return;
        xts_mul_tweak(t, ieee);
    }

    if (!decrypt) {
        /* 加密 CTS：scratch 是最后一个完整分组的密文 C_k，ip 指向不足一组（l 字节）的明文 */
        for (i = 0; i < l; i++) {
            uint8_t c = ip[i];

            op[i] = scratch[i];
            scratch[i] = c;
        }
        for (i = 0; i < BLK; i++)
            scratch[i] ^= t[i];
        sm4_encrypt_block(ks1, scratch, scratch);
        for (i = 0; i < BLK; i++)
            scratch[i] ^= t[i];
        memcpy(op - BLK, scratch, BLK);
    } else {
        /* 解密 CTS：t 是最后完整分组的调柄，t1 = 下一个调柄，ip 指向最后一组完整密文 */
        memcpy(t1, t, BLK);
        xts_mul_tweak(t1, ieee);
        for (i = 0; i < BLK; i++)
            scratch[i] = (uint8_t)(ip[i] ^ t1[i]);
        sm4_decrypt_block(ks1, scratch, scratch);
        for (i = 0; i < BLK; i++)
            scratch[i] ^= t1[i];
        for (i = 0; i < l; i++) {
            uint8_t c = ip[BLK + i];

            op[BLK + i] = scratch[i];
            scratch[i] = c;
        }
        for (i = 0; i < BLK; i++)
            scratch[i] ^= t[i];
        sm4_decrypt_block(ks1, scratch, scratch);
        for (i = 0; i < BLK; i++)
            scratch[i] ^= t[i];
        memcpy(op, scratch, BLK);
    }
    secure_wipe(t, sizeof(t));
    secure_wipe(t1, sizeof(t1));
    secure_wipe(scratch, sizeof(scratch));
}
