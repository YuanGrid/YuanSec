/*
 * SM4 工作模式：ECB / CBC / CTR（GB/T 17964）、GCM（NIST SP 800-38D，RFC 8998）、
 * CCM（SP 800-38C / RFC 3610，2026-12-24 S5 扩展）、XTS（GB/T 17964-2021 / IEEE 1619-2007，S5 扩展）
 *
 * 和引擎请求格式的约定一致（include/device_request.h）：
 *   CTR 的计数块整个 128 位按大端加 1（OpenSSL CRYPTO_ctr128_encrypt 的做法）；
 *   GCM 的计数器只在低 32 位加 1（inc32），引擎输入的是 J0，12 字节以外的 IV 由主机用 sm4_gcm_j0 算 J0。
 * 所有函数都允许 in == out（原地运算）。
 * Copyright (c) 2026 苏州垣易科技有限公司（YuanGrid）
 */
#ifndef CIPHER_MODES_H
#define CIPHER_MODES_H

#include <stddef.h>
#include <stdint.h>
#include "block_cipher.h"

#define GCM_TAG_BYTES   16

/* len 必须是 16 的整数倍 */
void sm4_ecb_crypt(const struct sm4_key *ks, int decrypt, const uint8_t *in, uint8_t *out, size_t len);
void sm4_cbc_crypt(const struct sm4_key *ks, int decrypt, const uint8_t iv[SM4_BLOCK_BYTES],
                   const uint8_t *in, uint8_t *out, size_t len);

/* 任意长度；加解密相同 */
void sm4_ctr_crypt(const struct sm4_key *ks, const uint8_t counter[SM4_BLOCK_BYTES],
                   const uint8_t *in, uint8_t *out, size_t len);

/* GCM：输出同长度结果和完整 16 字节 tag（解密时 tag 由密文算出，调用者自己比较） */
void sm4_gcm_crypt(const struct sm4_key *ks, int decrypt, const uint8_t j0[SM4_BLOCK_BYTES],
                   const uint8_t *aad, size_t aad_len, const uint8_t *in, uint8_t *out, size_t len,
                   uint8_t tag[GCM_TAG_BYTES]);

/*
 * CCM（SP 800-38C）：nonce_len 7..13（L = 15 − nonce_len），tag_len 4/6/8/10/12/14/16；
 * 输出同长度结果和 tag（解密时按明文重算 tag，调用者自己比较）。aad_len / len 必须能放进 L 字节长度域。
 */
void sm4_ccm_crypt(const struct sm4_key *ks, int decrypt, const uint8_t *nonce, size_t nonce_len,
                   const uint8_t *aad, size_t aad_len, size_t tag_len,
                   const uint8_t *in, uint8_t *out, size_t len, uint8_t tag[GCM_TAG_BYTES]);

/*
 * XTS（IEEE 1619-2007 / GB/T 17964-2021）：ieee = 1 用 IEEE 调柄进位（小端 ×α，0x87），
 * 0 用 GB 调柄进位（大端 ×α⁻¹，0xe1）。len ≥ 16，非 16 倍数按标准做密文挪用；输出同长度。
 */
void sm4_xts_crypt(const struct sm4_key *ks1, const struct sm4_key *ks2, int ieee, int decrypt,
                   const uint8_t tweak[SM4_BLOCK_BYTES], const uint8_t *in, uint8_t *out, size_t len);

/* 由任意长度 IV（≥ 1 字节）算 J0：12 字节时 IV‖0^31‖1，否则 GHASH_H(IV‖0^(s+64)‖[len(IV)]64) */
void sm4_gcm_j0(const struct sm4_key *ks, const uint8_t *iv, size_t iv_len, uint8_t j0[SM4_BLOCK_BYTES]);

/* GF(2^128) 乘法 x ← x·h（SP 800-38D 算法 1 的比特序）：RTL 的 GHASH 乘法器逐项比对用 */
void ghash_multiply(uint8_t x[SM4_BLOCK_BYTES], const uint8_t h[SM4_BLOCK_BYTES]);

#endif
