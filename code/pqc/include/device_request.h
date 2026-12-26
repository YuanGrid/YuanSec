/*
 * YuanNIC-NM100-A 加速引擎请求格式：PQC + 国密（provider、软件设备模拟器、内核驱动、FPGA 引擎共用）
 *
 * 一次运算 = 操作码 + 输入字节串 + 输出字节串，对应 BAR2 0x100000 寄存器窗口
 * （private/docs/OPENSSL和PQC加速研究.md §5.4）：
 *   OPCODE   [7:0] 操作（YPQC_OP_*），[15:8] 算法和参数集（YPQC_ALG_*）
 *   IN_LEN / IN_BUF    输入，按 FIPS 规定的字节串顺序
 *   OUT_LEN / OUT_BUF  输出，引擎回填实际长度
 *   STATUS   [15:8] 错误码（YPQC_ERR_*）
 *   CYCLES   引擎时钟周期数（模拟器填 0）
 *
 * 引擎只做 FIPS 203 / 204 的确定性内部函数（*_internal），随机数由主机提供：
 *   ML-KEM keygen   输入 d‖z（64）           输出 ek‖dk
 *   ML-KEM encaps   输入 ek‖m（ek + 32）     输出 c‖K（c + 32）
 *   ML-KEM decaps   输入 dk‖c                输出 K（32）
 * 输入检查（FIPS 203 §7.2 ek 模数检查、§7.3 dk 哈希检查）由主机侧 provider 在导入密钥时做，引擎不做。
 *
 * ML-DSA（2026-12-10 定稿，FIPS 204 Algorithm 6 / 7 / 8 的 *_internal 版本）。和 ML-KEM 一样，
 * 引擎只做确定性运算，μ 由主机算，消息不进引擎：
 *   ML-DSA keygen   输入 ξ（32）                    输出 pk‖sk         ξ 来自主机 DRBG 或 seed 参数
 *                   引擎内部：ξ‖k‖l → SHAKE256 → ρ‖ρ′‖K，再 ExpandS / ExpandA / Power2Round
 *   ML-DSA sign     输入 sk‖μ（64）‖rnd（32）       输出 σ
 *                   rnd 全 0 即确定性签名（FIPS 204 的 rnd = 0³²），由主机决定（deterministic 参数 / RAND_priv_bytes）
 *                   ρ″ = SHAKE256(K‖rnd‖μ, 64)，K 从 sk 里取；拒绝循环按 FIPS 204 §7，
 *                   上限 1000 次（FIPS 204 的 κ 上限是 2^16，1000 次失败的概率 < 2⁻¹⁰⁰⁰）；超过返回 YPQC_ERR_INTERNAL
 *   ML-DSA verify   输入 pk‖μ（64）‖σ              输出 1 字节：1 通过、0 不通过
 *                   签名格式错（编码越界、hint 不合法）= 不通过（输出 0，不是错误）；长度不对才返回 YPQC_ERR_LENGTH
 *   μ 的计算在主机：μ = SHAKE256(tr‖M′, 64)，tr = SHAKE256(pk, 64)，M′ = 0x00‖len(ctx)‖ctx‖消息（纯签名），
 *   预哈希是 M′ = 0x01‖len(ctx)‖ctx‖OID‖PH(消息)，同样在主机侧拼好。引擎看到的只有 64 字节 μ。
 *
 * 国密（2026-12-10 定稿，private/docs/FPGA加速研发计划.md §3.4）。整数一律 32 字节大端，
 * 点 = x‖y 共 64 字节（不带 0x04 前缀），都是 GB/T 32918 的字节串顺序：
 *   SM2 keygen      输入 d（32）                 输出 P = [d]G（64）       d ∈ [1, n−1]
 *   SM2 sign        输入 d‖dinv‖e‖k（128）        输出 r‖s（64）
 *                   dinv = (1+d)⁻¹ mod n 由主机随私钥预算；e = SM3(Z‖M) 由主机算（不要求 < n）；k 来自主机 DRBG
 *                   d ∈ [1, n−2]、dinv ∈ [1, n−1]、(1+d)·dinv ≡ 1 (mod n)、k ∈ [1, n−1]，否则 YPQC_ERR_INPUT
 *                   r = (e + x₁) mod n 为 0、r + k = n 或 s = 0 时返回 YPQC_ERR_RETRY，主机换 k 重交（概率约 2⁻²⁵⁶）
 *   SM2 verify      输入 P‖e‖r‖s（160）           输出 1 字节：1 通过、0 不通过
 *                   P 的坐标 ≥ p 或不在曲线上返回 YPQC_ERR_INPUT；r、s 越界或 r + s ≡ 0 算“不通过”，不是错误
 *   SM2 scalar_mul  输入 k‖P（96）                输出 [k]P（64）           k ∈ [1, n−1]、P 在曲线上，否则 YPQC_ERR_INPUT
 *                   用于 ECDH（TLS 1.3 curveSM2 取 x）、SM2 加密的 [k]P_B 和解密的 [d_B]C1（取 x‖y 进 KDF）
 *   SM4（ECB / CBC / CTR / GCM）  输入 = 64 字节参数头 ‖ AAD（只有 GCM，补零到 16 字节整数倍）‖ 数据
 *                   头 0x00 key[16]；0x10 iv[16]；0x20 aad_len（32 位小端）；0x24–0x3F 保留（主机填 0，引擎忽略）
 *                   iv：ECB 不用；CBC = IV；CTR = 初始计数块，整个 128 位按大端加 1（与 OpenSSL 一致）；
 *                       GCM = J0，只有低 32 位按大端加 1（12 字节 IV 时 J0 = IV‖00000001，其余长度由主机按 SP 800-38D 算）
 *                   aad_len 只有 GCM 可以非 0；AAD 的补零字节引擎按 aad_len 屏蔽，不参与 GHASH
 *                   数据长度 = IN_LEN − 64 − roundup16(aad_len)；ECB / CBC 必须是 16 的整数倍（引擎不做填充），可以为 0
 *                   输出：ECB / CBC / CTR = 同长度结果；GCM = 结果‖tag(16)。解密时 tag 是引擎算出来的，
 *                   主机用常数时间比较，不匹配就丢弃明文（引擎不比较、不截短 tag）
 *   SM4-CCM（0x35，S5 扩展；NIST SP 800-38C / RFC 3610，2026-12-24 定稿）：64 字节头 ‖ AAD（同 GCM：有 AAD 时
 *                   补零到 16 字节整数倍）‖ 数据。头沿用 0x00 key[16]、0x10 随机数 nonce[0..iv_len)、0x20 aad_len，
 *                   新增 0x24 tag_len（1 字节，4/6/8/10/12/14/16；OpenSSL 默认 12）、0x25 iv_len（1 字节，7..13，
 *                   即 nonce 长度 L′ = iv_len，L = 15 − iv_len；OpenSSL SM4-CCM 默认 12）、其余保留填 0
 *                   数据长度任意（0..2^(8L)−1）；输出 = 结果‖tag(tag_len)。解密时按明文重算 tag、返回明文‖tag，
 *                   由主机常数时间比较（同 GCM）；tag_len / iv_len 越界返回 YPQC_ERR_LENGTH
 *   SM4-XTS（0x36，S5 扩展；GB/T 17964-2021 / IEEE Std 1619-2007，2026-12-24 定稿）：64 字节头 ‖ 数据（无 AAD，
 *                   aad_len 必须为 0）。头：0x00 key1[16]（数据密钥）；0x10 tweak[16]（初始调柄，即 IV）；
 *                   0x24 xts_standard（1 字节：0 = GB/T 17964-2021，1 = IEEE 1619-2007；其它值返回 YPQC_ERR_INPUT）；
 *                   0x28 key2[16]（调柄密钥）；其余保留填 0。数据长度 ≥ 16 字节、任意长度（非 16 倍数时按标准做密文挪用
 *                   ciphertext stealing），≤ 2^20 个分组（16MB）；输出同长度。XTS 的“数据单元”按一次请求处理，
 *                   同一密钥对多个数据单元各发一次请求（tweak 由主机按扇区号填）
 *   SM3 digest      输入 消息（任意长度，可以为 0）  输出 摘要（32）
 *   回环 0x7F       操作 1：输入原样回传（S1 链路自检）
 * 和 ML-KEM 一样，**随机数（SM2 的 k）、消息哈希（e）、按密钥不变的预算量（dinv）都在主机**，引擎只做确定性运算。
 *
 * Copyright (c) 2026 苏州垣易科技有限公司（YuanGrid）
 */
#ifndef DEVICE_REQUEST_H
#define DEVICE_REQUEST_H

#ifdef __KERNEL__
#include <linux/types.h>
#include <linux/ioctl.h>
#else
#include <stdint.h>
#include <sys/ioctl.h>
#endif

/* 引擎 ID 寄存器的固定值，ASCII "YPQC" */
#define YPQC_ENGINE_ID          0x59505143u

/* OPCODE[7:0]：操作 */
#define YPQC_OP_KEYGEN          0x01
#define YPQC_OP_ENCAPS          0x02
#define YPQC_OP_DECAPS          0x03
#define YPQC_OP_SIGN            0x04
#define YPQC_OP_VERIFY          0x05
#define YPQC_OP_SCALAR_MUL      0x06    /* SM2 标量乘 [k]P */
#define YPQC_OP_ENCRYPT         0x08    /* SM4 */
#define YPQC_OP_DECRYPT         0x09    /* SM4 */
#define YPQC_OP_DIGEST          0x0A    /* SM3 */
#define YPQC_OP_ECHO            0x01    /* 回环（算法 0x7F）：原样回传 */

/* OPCODE[15:8]：算法和参数集；CAPABILITY（128 位，BAR2 引擎窗口 0x040–0x04C）第 n 位表示支持算法号 n */
#define YPQC_ALG_ML_KEM_512     0x01
#define YPQC_ALG_ML_KEM_768     0x02
#define YPQC_ALG_ML_KEM_1024    0x03
#define YPQC_ALG_ML_DSA_44      0x11
#define YPQC_ALG_ML_DSA_65      0x12
#define YPQC_ALG_ML_DSA_87      0x13
#define YPQC_ALG_SM2            0x21    /* GB/T 32918 推荐曲线 */
#define YPQC_ALG_SM4_ECB        0x31
#define YPQC_ALG_SM4_CBC        0x32
#define YPQC_ALG_SM4_CTR        0x33
#define YPQC_ALG_SM4_GCM        0x34
#define YPQC_ALG_SM4_CCM        0x35    /* S5：CCM，头 0x24 tag_len / 0x25 iv_len */
#define YPQC_ALG_SM4_XTS        0x36    /* S5：XTS，头 0x24 标准 / 0x28 key2 */
#define YPQC_ALG_SM3            0x41
#define YPQC_ALG_HMAC_SM3       0x42    /* 预留（S5），格式未定 */
#define YPQC_ALG_LOOPBACK       0x7F
#define YPQC_CAPABILITY_WORDS   4       /* CAPABILITY 的 32 位字数：算法号 n 在第 n/32 个字的第 n%32 位 */

#define YPQC_OPCODE(op, alg)    ((uint32_t)(op) | ((uint32_t)(alg) << 8))
#define YPQC_OPCODE_OP(code)    ((code) & 0xff)
#define YPQC_OPCODE_ALG(code)   (((code) >> 8) & 0xff)

/* STATUS 寄存器：bit0 busy、bit1 done、bit2 error，[15:8] 错误码 */
#define YPQC_STATUS_BUSY        0x1u
#define YPQC_STATUS_DONE        0x2u
#define YPQC_STATUS_ERROR       0x4u
#define YPQC_STATUS_CODE(s)     (((s) >> 8) & 0xff)

/* 错误码。0x00–0x7f 由引擎（或模拟器）返回，0x80 以上只在主机侧出现 */
#define YPQC_ERR_NONE           0x00
#define YPQC_ERR_OPCODE         0x01    /* 不支持的操作 */
#define YPQC_ERR_ALGORITHM      0x02    /* 不支持的算法 / 参数集 */
#define YPQC_ERR_LENGTH         0x03    /* 输入长度不对，或输出缓冲不够 */
#define YPQC_ERR_INTERNAL       0x04    /* 引擎内部错误 */
#define YPQC_ERR_INPUT          0x05    /* 输入数值无效：标量 / 坐标越界、点不在曲线上、(1+d)·dinv ≠ 1 */
#define YPQC_ERR_RETRY          0x06    /* SM2 签名得到 r = 0、r + k = n 或 s = 0：主机换一个 k 重交 */
#define YPQC_ERR_UNAVAILABLE    0x80    /* 设备不存在或没打开（主机侧） */
#define YPQC_ERR_BUSY           0x81    /* 队列满（主机侧） */

/* 缓冲区上限：输入 / 输出窗口各 64KB 地址空间 */
#define YPQC_BUFFER_MAX         65536

/* ML-KEM 的固定长度（字节） */
#define YPQC_ML_KEM_SEED_BYTES      64  /* d‖z */
#define YPQC_ML_KEM_RANDOM_BYTES    32  /* d、z、m 各 32 */
#define YPQC_ML_KEM_SECRET_BYTES    32  /* 共享密钥 K */

/* ML-DSA 的固定长度（字节）；pk = 32 + 320k，sk = 128 + 32(l+k)·b + 416k，σ = λ/4 + 32l·(1+b) + ω + k */
#define YPQC_ML_DSA_SEED_BYTES      32  /* ξ */
#define YPQC_ML_DSA_TR_BYTES        64  /* tr = SHAKE256(pk, 64)，在 sk 的 [64, 128) 里，主机侧算 μ 用 */
#define YPQC_ML_DSA_MU_BYTES        64  /* 消息代表 μ = SHAKE256(tr‖M′, 64)，tr = SHAKE256(pk, 64) */
#define YPQC_ML_DSA_RANDOM_BYTES    32  /* rnd，全 0 = 确定性签名 */
#define YPQC_ML_DSA_44_PUB_BYTES    1312
#define YPQC_ML_DSA_44_PRIV_BYTES   2560
#define YPQC_ML_DSA_44_SIG_BYTES    2420
#define YPQC_ML_DSA_65_PUB_BYTES    1952
#define YPQC_ML_DSA_65_PRIV_BYTES   4032
#define YPQC_ML_DSA_65_SIG_BYTES    3309
#define YPQC_ML_DSA_87_PUB_BYTES    2592
#define YPQC_ML_DSA_87_PRIV_BYTES   4896
#define YPQC_ML_DSA_87_SIG_BYTES    4627
#define YPQC_ML_DSA_MAX_PUB_BYTES   2592
#define YPQC_ML_DSA_MAX_PRIV_BYTES  4896
#define YPQC_ML_DSA_MAX_SIG_BYTES   4627
#define YPQC_ML_DSA_CONTEXT_MAX     255

/* 国密的固定长度（字节） */
#define YPQC_SM2_SCALAR_BYTES       32  /* d、dinv、e、k、r、s */
#define YPQC_SM2_POINT_BYTES        64  /* x‖y */
#define YPQC_SM4_KEY_BYTES          16
#define YPQC_SM4_BLOCK_BYTES        16
#define YPQC_SM4_HEADER_BYTES       64  /* key‖iv‖aad_len‖保留 */
#define YPQC_SM4_AAD_LEN_OFFSET     32
#define YPQC_SM4_TAG_LEN_OFFSET     36  /* SM4-CCM：0x24 tag 长度（4..16 偶数） */
#define YPQC_SM4_IV_LEN_OFFSET      37  /* SM4-CCM：0x25 nonce 长度（7..13） */
#define YPQC_SM4_XTS_STD_OFFSET     36  /* SM4-XTS：0x24 标准，0 = GB/T 17964-2021，1 = IEEE 1619-2007 */
#define YPQC_SM4_XTS_KEY2_OFFSET    40  /* SM4-XTS：0x28 key2[16] */
#define YPQC_SM4_XTS_GB             0u
#define YPQC_SM4_XTS_IEEE           1u
#define YPQC_SM4_XTS_BLOCK_BYTES    16
#define YPQC_SM4_XTS_MAX_BLOCKS     1048576u  /* 2^20 个分组（16MB）/ 数据单元 */
#define YPQC_SM4_TAG_BYTES          16
#define YPQC_SM4_CCM_TAG_MIN        4
#define YPQC_SM4_CCM_IV_MIN         7
#define YPQC_SM4_CCM_IV_MAX         13
#define YPQC_SM3_DIGEST_BYTES       32

/*
 * ---------------------------------------------------------------- 多 lane 引擎（S1-2）
 *
 * 引擎有 N_LANES 路互不相干的并行单元（crypto_engine/engine_lanes.sv）。每路有自己的
 * 寄存器组、IN_BUF、OUT_BUF 和运算状态机，不同 lane 可以同时算、互不排队。
 * 软件按「一个线程一个 lane」使用：同一 lane 内串行（硬件本来就只有一个运算单元），
 * 不同线程之间无锁、无竞争。这和 provider 的线程模型（每个 socket 线程一个环）一致。
 *
 * 地址（相对 BAR2 引擎窗口 0x100000，与 RTL 完全一致；2026-12-12 起每块 8KB）：
 *   lane 寄存器组  0x30000 + L × 0x40
 *   lane IN_BUF    0x40000 + L × 0x4000 + 0x0000（8KB，0x0000…0x1FFF）
 *   lane OUT_BUF   0x40000 + L × 0x4000 + 0x2000（8KB，0x2000…0x3FFF）
 *   16 lane 占 0x40000–0x7FFFF（256KB），0x80000–0xBFFFF 留给以后加到 32 lane
 *   全局计数器     0x31000（SM4_CYCLES / SM4_ISSUES / SM4_CLEAR，见 crypto_engine/AGENTS.md）
 *
 * 缓冲大小以镜像为准：驱动读 lane 0 的 IN_SIZE 探测，经 YPQC_IOCTL_GET_INFO 的
 * lane_buf_bytes 交给调用方。下面的宏只是**编译时默认值**（4KB 老镜像 / 探测异常时兜底）。
 *
 * 旧路径（engine_core 单实例，0x000 寄存器 + 0x10000/0x20000 各 8KB 缓冲）保留，
 * lane 字段填 YPQC_LANE_LEGACY 时走它——S1-1 的 provider / engine_check 不用改。
 */
#define YPQC_LANE_LEGACY        0xFFFFFFFFu /* 走 engine_core 旧路径（0x10000/0x20000） */
#define YPQC_LANE_AUTO          0xFFFFFFFEu /* 让驱动按轮转挑一个 lane */
/* 编译时的上界，**不是镜像里的实际 lane 数**：实际数由 YPQC_IOCTL_GET_INFO 的 lanes 字段
 * 给出（驱动按 IN_SIZE 探测）。镜像改 N_LANES 时本头文件不用重编。 */
#define YPQC_MAX_LANES          16u
#define YPQC_LANE_BUF_BYTES     8192u       /* 每 lane 每块缓冲（IN / OUT 各 8KB；4KB 老镜像由 GET_INFO 覆盖） */

/* lane 地址（相对 BAR2 引擎窗口 0x100000） */
#define YPQC_LANE_REG_BASE      0x30000u
#define YPQC_LANE_BUF_BASE      0x40000u
#define YPQC_LANE_REG_STRIDE    0x40u
/* 每 lane 缓冲跨度 = IN 8KB + OUT 8KB = 0x4000（RTL：engine_lanes.sv 的
 * BUF_STRIDE = BUF_BYTES*2，译码 lane = off >> 14、IN/OUT = off[13]）。
 * 4KB 老镜像是 0x2000 / 0x1000，不要混用：镜像和宏不一致时访问会落到相邻 lane 的缓冲上 */
#define YPQC_LANE_BUF_STRIDE    0x4000u
#define YPQC_LANE_OUT_OFFSET    0x2000u

/* lane 寄存器（相对 lane 寄存器组起始） */
#define YPQC_LREG_OPCODE        0x00u
#define YPQC_LREG_IN_LEN        0x04u
#define YPQC_LREG_OUT_LEN       0x08u
#define YPQC_LREG_STATUS        0x0Cu
#define YPQC_LREG_CONTROL       0x10u
#define YPQC_LREG_CYCLES        0x14u
#define YPQC_LREG_TAG           0x18u
#define YPQC_LREG_OP_COUNT      0x1Cu
#define YPQC_LREG_ERR_COUNT     0x20u
#define YPQC_LREG_IN_SIZE       0x24u
#define YPQC_LREG_OUT_SIZE      0x28u

/* lane CONTROL / STATUS 的位定义（与 engine_lane.sv 一致） */
#define YPQC_LCTRL_START        0x1u
#define YPQC_LCTRL_RESET        0x2u
#define YPQC_LST_BUSY           0x1u
#define YPQC_LST_DONE           0x2u
#define YPQC_LST_ERROR          0x4u
#define YPQC_LST_DONE_CLR       0x2u        /* 写 1 清 done / error */

/*
 * 同步 ioctl 请求（/dev/yuanpqc，private/docs/OPENSSL和PQC加速研究.md §5.3）。
 * 驱动把 in_ptr 指向的 in_len 字节写进指定 lane 的 IN_BUF，启动，完成后把 OUT_BUF
 * 读回 out_ptr，回填 out_len、status（STATUS 寄存器原值，错误码用 YPQC_STATUS_CODE 取）、cycles。
 * out_len 调用时是输出缓冲容量。ioctl 本身失败（设备拔出、超时等）时返回 -1 和 errno。
 *
 * lane：0 .. lanes-1（GET_INFO 返回的实际数）指定 lane；YPQC_LANE_AUTO 由驱动轮转挑一个；
 *       YPQC_LANE_LEGACY 走旧的 engine_core 单实例路径。
 *       指定 lane 时，同一 lane 的请求串行、不同 lane 的请求并行——多线程各占一个 lane 就不会互相等。
 */
struct ypqc_request {
    uint32_t opcode;
    uint32_t in_len;
    uint32_t out_len;
    uint32_t status;
    uint32_t cycles;
    uint32_t lane;
    uint64_t in_ptr;
    uint64_t out_ptr;
};

#define YPQC_IOCTL_EXECUTE      _IOWR('Y', 0x40, struct ypqc_request)
/* 没有「设定 lane」的 ioctl：lane 由 open() 时内核轮转分配，一个 fd 固定一条 lane。
 * 要指定 lane，直接把 req.lane 填成 0..lanes-1（只对本 fd 有效，不跨 fd）。 */

/*
 * 中断等待模式（S1-6 ②，2026-12-12）：入参 / 出参结构、字段含义和 YPQC_IOCTL_EXECUTE 完全一样，
 * 区别只在"等完成"的方式——EXECUTE 用 udelay 轮询 STATUS（默认，向前兼容），
 * 本 ioctl 在驱动的完成等待队列上睡，由引擎完成中断唤醒，醒来后再读 STATUS 确认。
 *
 * 超时：超时时间由驱动模块参数 engine_irq_timeout_ms 给（默认 200ms，和轮询模式一样）。
 *   超时后驱动软复位该 lane、不返回任何结果，ioctl 返回 -1 / errno = ETIMEDOUT。
 * 信号：等待期间被信号打断返回 -1 / errno = EINTR（不是 ERESTARTSYS：这个请求不会被自动重发，
 *   否则引擎会收到两遍）；引擎可能还在算，下一次提交前驱动会清 done / 软复位。
 * 不可用：驱动没申请到完成向量（engine_irq_enable=0、向量不够、没有卡）时返回 -1 / EOPNOTSUPP，
 *   调用方应退回 YPQC_IOCTL_EXECUTE 或软件回退，不要当成"本次运算失败"。
 * 每个 lane 一次只跑一个请求的规则不变。
 */
#define YPQC_IOCTL_EXECUTE_WAIT _IOWR('Y', 0x41, struct ypqc_request)

/*
 * 全局寄存器（引擎窗口 0x000–0x04F，不属于某个 lane）：
 *   0x000 ID（0x59505143）/ 0x004 VERSION / 0x008 CAPABILITY[31:0]
 *   0x040–0x04C CAPABILITY 128 位（算法号 n 在第 n/32 个字的第 n%32 位）
 * 主 ioctl 只返回 ID 和 CAPABILITY 4 个字；lane 寄存器组里没有这些，所以单独开一个。
 */
struct ypqc_info {
    uint32_t id;
    uint32_t version;
    uint32_t capability[YPQC_CAPABILITY_WORDS];
    uint32_t lanes;                 /* 镜像里实际可用的 lane 数 */
    uint32_t lane_buf_bytes;        /* 每 lane 输入 / 输出缓冲字节数 */
};

#define YPQC_IOCTL_GET_INFO     _IOR('Y', 0x42, struct ypqc_info)

/*
 * 完成中断的状态和计数（YPQC_IOCTL_GET_IRQ）。单独一个 ioctl 而不是往 ypqc_info 里加字段：
 * struct ypqc_info 的长度变了会让旧程序（按旧长度 _IOR）拿到的缓冲区被写越界。
 *
 * supported = 1 只表示"驱动已经为引擎申请到 MSI-X 向量并挂上处理函数"，
 * **不表示硬件真的会来中断**：当前镜像（B0026）shell_top.sv 里 crypto_engine 的 irq 悬空，
 * 所以 events 一直是 0。判断"中断真的通了"要看 events 是否增长。
 * vector / irq 在 supported = 0 时是 0xFFFFFFFF。
 */
struct ypqc_irq_info {
    uint32_t supported;     /* 1 = 已申请完成向量 */
    uint32_t vector;        /* MSI-X 向量号 */
    uint32_t irq;           /* Linux irq 号 */
    uint32_t events;        /* 累计收到的完成中断次数 */
    uint32_t waits;         /* 累计进入中断等待的次数 */
    uint32_t timeouts;      /* 累计等待超时的次数 */
};

#define YPQC_IOCTL_GET_IRQ      _IOR('Y', 0x43, struct ypqc_irq_info)
#define YPQC_DEVICE_PATH        "/dev/yuanpqc"

#endif
