/*
 * SM3 杂凑算法（GB/T 32905-2016）
 *
 * 引擎的 SM3 摘要（算法 0x41）和 SM2 测试里主机侧的 Z / e / KDF 都用它。
 * Copyright (c) 2026 苏州垣易科技有限公司（YuanGrid）
 */
#ifndef MESSAGE_DIGEST_H
#define MESSAGE_DIGEST_H

#include <stddef.h>
#include <stdint.h>

#define SM3_BLOCK_BYTES     64
#define SM3_DIGEST_BYTES    32

struct sm3_state {
    uint32_t v[8];                  /* 链接变量 V(i) */
    uint8_t buf[SM3_BLOCK_BYTES];   /* 未满一组的输入 */
    size_t fill;
    uint64_t total;                 /* 已输入的字节数 */
};

void sm3_init(struct sm3_state *s);
void sm3_update(struct sm3_state *s, const uint8_t *in, size_t len);
void sm3_final(struct sm3_state *s, uint8_t out[SM3_DIGEST_BYTES]);   /* 输出后清除状态 */
void sm3_digest(uint8_t out[SM3_DIGEST_BYTES], const uint8_t *in, size_t len);

/* 压缩函数 CF(V, B)：RTL 逐组比对用 */
void sm3_compress(uint32_t v[8], const uint8_t block[SM3_BLOCK_BYTES]);

#endif
