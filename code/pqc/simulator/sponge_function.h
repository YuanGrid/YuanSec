/*
 * Keccak 海绵函数：SHA3-256、SHA3-512、SHAKE128、SHAKE256（FIPS 202）
 *
 * 软件设备模拟器自带的实现，不依赖 OpenSSL，作为 FPGA Keccak 核的参考模型。
 * Copyright (c) 2026 苏州垣易科技有限公司（YuanGrid）
 */
#ifndef SPONGE_FUNCTION_H
#define SPONGE_FUNCTION_H

#include <stddef.h>
#include <stdint.h>

#define SPONGE_RATE_SHA3_224    144     /* 速率先按输出长度不同：1600/8 − 2·len */
#define SPONGE_RATE_SHA3_256    136
#define SPONGE_RATE_SHA3_384    104
#define SPONGE_RATE_SHA3_512    72
#define SPONGE_RATE_SHAKE128    168
#define SPONGE_RATE_SHAKE256    136

struct sponge_state {
    uint64_t lane[25];
    unsigned int rate;      /* 字节 */
    unsigned int offset;    /* 吸收 / 挤出在当前块里的位置 */
    uint8_t suffix;         /* 域分隔后缀：SHA3 为 0x06，SHAKE 为 0x1f */
    int squeezing;
};

void keccak_permute(uint64_t lane[25]);

void sponge_init(struct sponge_state *s, unsigned int rate, uint8_t suffix);
void sponge_absorb(struct sponge_state *s, const uint8_t *in, size_t len);
void sponge_squeeze(struct sponge_state *s, uint8_t *out, size_t len);
void sponge_wipe(struct sponge_state *s);

void sha3_256(uint8_t out[32], const uint8_t *in, size_t len);
void sha3_512(uint8_t out[64], const uint8_t *in, size_t len);
void shake256(uint8_t *out, size_t outlen, const uint8_t *in, size_t len);

#endif
