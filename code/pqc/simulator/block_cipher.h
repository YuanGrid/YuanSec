/*
 * SM4 分组密码（GB/T 32907-2016）：轮密钥扩展 + 32 轮迭代
 *
 * 工作模式（ECB / CBC / CTR / GCM）在 cipher_modes.c。轮密钥对外可见，RTL 按轮比对用。
 * Copyright (c) 2026 苏州垣易科技有限公司（YuanGrid）
 */
#ifndef BLOCK_CIPHER_H
#define BLOCK_CIPHER_H

#include <stdint.h>

#define SM4_KEY_BYTES       16
#define SM4_BLOCK_BYTES     16
#define SM4_ROUNDS          32

struct sm4_key {
    uint32_t rk[SM4_ROUNDS];        /* 加密轮密钥 rk0..rk31；解密倒序使用 */
};

void sm4_set_key(struct sm4_key *ks, const uint8_t key[SM4_KEY_BYTES]);
void sm4_encrypt_block(const struct sm4_key *ks, const uint8_t in[SM4_BLOCK_BYTES], uint8_t out[SM4_BLOCK_BYTES]);
void sm4_decrypt_block(const struct sm4_key *ks, const uint8_t in[SM4_BLOCK_BYTES], uint8_t out[SM4_BLOCK_BYTES]);

#endif
