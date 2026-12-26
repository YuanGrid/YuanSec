/*
 * SM3 杂凑算法（GB/T 32905-2016）
 * Copyright (c) 2026 苏州垣易科技有限公司（YuanGrid）
 */
#include <string.h>
#include "lattice_encapsulation.h"     /* secure_wipe */
#include "message_digest.h"

static uint32_t rotl(uint32_t x, unsigned int n)
{
    n &= 31;
    return n == 0 ? x : (x << n) | (x >> (32 - n));
}

static uint32_t load_be(const uint8_t *p)
{
    return ((uint32_t)p[0] << 24) | ((uint32_t)p[1] << 16) | ((uint32_t)p[2] << 8) | p[3];
}

static void store_be(uint8_t *p, uint32_t v)
{
    p[0] = (uint8_t)(v >> 24);
    p[1] = (uint8_t)(v >> 16);
    p[2] = (uint8_t)(v >> 8);
    p[3] = (uint8_t)v;
}

/* §4.4 置换函数 */
static uint32_t p0(uint32_t x)
{
    return x ^ rotl(x, 9) ^ rotl(x, 17);
}

static uint32_t p1(uint32_t x)
{
    return x ^ rotl(x, 15) ^ rotl(x, 23);
}

/* §5.3 压缩函数：消息扩展 W[0..67]、W'[0..63]，64 轮迭代，V(i+1) = ABCDEFGH ⊕ V(i) */
void sm3_compress(uint32_t v[8], const uint8_t block[SM3_BLOCK_BYTES])
{
    uint32_t w[68], a, b, c, d, e, f, g, h, ss1, ss2, tt1, tt2, t;
    unsigned int j;

    for (j = 0; j < 16; j++)
        w[j] = load_be(block + 4 * j);
    for (j = 16; j < 68; j++)
        w[j] = p1(w[j - 16] ^ w[j - 9] ^ rotl(w[j - 3], 15)) ^ rotl(w[j - 13], 7) ^ w[j - 6];

    a = v[0]; b = v[1]; c = v[2]; d = v[3];
    e = v[4]; f = v[5]; g = v[6]; h = v[7];
    for (j = 0; j < 64; j++) {
        t = j < 16 ? 0x79cc4519u : 0x7a879d8au;
        ss1 = rotl(rotl(a, 12) + e + rotl(t, j), 7);
        ss2 = ss1 ^ rotl(a, 12);
        if (j < 16) {
            tt1 = (a ^ b ^ c) + d + ss2 + (w[j] ^ w[j + 4]);
            tt2 = (e ^ f ^ g) + h + ss1 + w[j];
        } else {
            tt1 = ((a & b) | (a & c) | (b & c)) + d + ss2 + (w[j] ^ w[j + 4]);
            tt2 = ((e & f) | (~e & g)) + h + ss1 + w[j];
        }
        d = c;
        c = rotl(b, 9);
        b = a;
        a = tt1;
        h = g;
        g = rotl(f, 19);
        f = e;
        e = p0(tt2);
    }
    v[0] ^= a; v[1] ^= b; v[2] ^= c; v[3] ^= d;
    v[4] ^= e; v[5] ^= f; v[6] ^= g; v[7] ^= h;
    secure_wipe(w, sizeof(w));
}

void sm3_init(struct sm3_state *s)
{
    static const uint32_t iv[8] = {
        0x7380166f, 0x4914b2b9, 0x172442d7, 0xda8a0600, 0xa96f30bc, 0x163138aa, 0xe38dee4d, 0xb0fb0e4e,
    };

    memcpy(s->v, iv, sizeof(iv));
    s->fill = 0;
    s->total = 0;
}

void sm3_update(struct sm3_state *s, const uint8_t *in, size_t len)
{
    size_t n;

    s->total += len;
    while (len > 0) {
        n = SM3_BLOCK_BYTES - s->fill;
        if (n > len)
            n = len;
        memcpy(s->buf + s->fill, in, n);
        s->fill += n;
        in += n;
        len -= n;
        if (s->fill == SM3_BLOCK_BYTES) {
            sm3_compress(s->v, s->buf);
            s->fill = 0;
        }
    }
}

/* §5.2 填充：1 比特 1、若干 0，最后 64 位大端比特长度 */
void sm3_final(struct sm3_state *s, uint8_t out[SM3_DIGEST_BYTES])
{
    uint64_t bits = s->total * 8;
    unsigned int i;

    s->buf[s->fill++] = 0x80;
    if (s->fill > SM3_BLOCK_BYTES - 8) {
        memset(s->buf + s->fill, 0, SM3_BLOCK_BYTES - s->fill);
        sm3_compress(s->v, s->buf);
        s->fill = 0;
    }
    memset(s->buf + s->fill, 0, SM3_BLOCK_BYTES - 8 - s->fill);
    for (i = 0; i < 8; i++)
        s->buf[SM3_BLOCK_BYTES - 1 - i] = (uint8_t)(bits >> (8 * i));
    sm3_compress(s->v, s->buf);
    for (i = 0; i < 8; i++)
        store_be(out + 4 * i, s->v[i]);
    secure_wipe(s, sizeof(*s));
}

void sm3_digest(uint8_t out[SM3_DIGEST_BYTES], const uint8_t *in, size_t len)
{
    struct sm3_state s;

    sm3_init(&s);
    sm3_update(&s, in, len);
    sm3_final(&s, out);
}
