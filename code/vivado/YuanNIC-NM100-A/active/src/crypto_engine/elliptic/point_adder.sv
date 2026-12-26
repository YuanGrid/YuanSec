// SM2 点加 / 倍点 / ladder 一步（射影坐标，a = −3 的素数域曲线）
//
// 用 Renes–Costello–Batina 完备公式（eprint 2015/1060，算法 4 / 算法 6），
// 好处是**没有特例分支**：无穷远点（Z = 0）、P = Q、P = −Q 全都由同一串运算处理，
// 结果总是正确的射影点。这是常数时间标量乘的前提——Montgomery ladder 每一步
// 都要做一次“加”和一次“倍点”，如果公式对边界情况要分支，就会泄漏标量信息。
//
// 坐标：射影 (X : Y : Z)，Z = 0 表示无穷远点，内部全程用 Montgomery 形式、不做归一化
// （归一化只在最后输出仿射坐标时做一次逆元，见 scalar_multiplier）。
//
// 结构：32 项 × 256 位寄存器堆 + **三条静态发射槽**（1 乘 + 2 加减）+ 模乘 / 模加减单元。
//   ROM 项 51 位 = { 乘法槽[50:34], 加减槽1[33:17], 加减槽0[16:0] }，
//   槽 = op(2) | dst(5) | src1(5) | src2(5)
//   op：0 = 模乘，1 = 模加，2 = 模减，3 = 空槽
//   寄存器：R0..R6 = 输入（x1 y1 z1 x2 y2 z2 b），R7..R9 = 点加结果（x3 y3 z3），
//           R10..R12 = ladder 模式下的倍点结果，R13..R31 = 临时
//
// **静态调度**（2026-12-11）：微码由 tool/elliptic/microcode_gen.py 在离线算好——
//   按 SSA 求每个值的就绪拍，用列表调度（关键路径优先）把每条指令钉死在第几拍发射，
//   再线性扫描分配寄存器。RTL 里**没有任何运行时依赖检查**：拍号就是 ROM 下标，
//   每拍直接发射表里的三条（1 乘 + 2 加减），寄存器的就绪由脚本保证。
//   所以周期数 = ROM 长度，是硬连线常数（常数时间）。
//   实测（MUL_LAT = 31、ADD_LAT = 2，2026-12-23 时序整改后）：点加 119 拍、倍点 115 拍、
//   ladder 一步 121 拍（MUL_LAT = 23 / ADD_LAT = 1 时是 88 / 86 / 92）。
//
// 三种模式（mode）：0 = 点加、1 = 倍点、2 = ladder 一步（同时出 A+B 和 2A）。
//   ladder 模式把点加和倍点**交错排在同一份调度里**，两个结果互相独立、只共用输入，
//   所以一步只要 121 拍（旧版 92 拍），而不是点加 + 倍点 = 234 拍（旧版 174 拍）。
//   这是标量乘的主要提速来源。
//
// **同拍重启的口子**（2026-12-11 加，2026-12-12 更正用法）：`run_last` 那一拍（cyc = e_done−1，
//   结果下一拍才可读）允许直接再拉 start，省掉一次 done → start 的空档。注意三件事：
//   ① 快路径**只有调用方自己算出是 run_last 才用得上**——本模块没有 last 输出，
//      靠 done（寄存器输出）去拉 start 已经是下一拍了；
//   ② 所以要拿结果，必须在 run_last 的**下一拍**采样（那时 rf 里才是终值）；
//   ③ 现在 scalar_multiplier 走的是 done 这条路，没有用快路径——实测 ladder 循环里
//      **一轮 122 拍**（单跑一步是 121 拍），差的那 1 拍就是这个空档。没去抠：省 256 拍 = 0.6%。
//
// Copyright (c) 2026 苏州垣易科技有限公司（YuanGrid）
`timescale 1ns / 1ps
`default_nettype none

module point_adder #(
    parameter logic [255:0] MODULUS = 256'hFFFF_FFFE_FFFF_FFFF_FFFF_FFFF_FFFF_FFFF_FFFF_FFFF_0000_0000_FFFF_FFFF_FFFF_FFFF,
    parameter logic [63:0]  M0_INV  = 64'h0000_0000_0000_0001,
    // 模乘的固定延迟（拍）。**必须等于 modular_multiplier 里的 localparam LAT**（那边改这里同步）。
    // 微码的发射时刻是按这个值离线算好的，改 MUL_LAT 必须用 tool/elliptic/microcode_gen.py 重生成 ROM。
    parameter int           MUL_LAT = 31
) (
    input  wire          clk,
    input  wire          rst,           // 同步复位、高有效
    input  wire          start,
    input  wire [1:0]    mode,          // 0 = 点加 (P1 + P2)，1 = 倍点 (2·P1)，2 = ladder 一步
    input  wire [255:0]  x1, y1, z1,    // Montgomery 形式
    input  wire [255:0]  x2, y2, z2,    // 点加 / ladder 用
    input  wire [255:0]  curve_b,       // Montgomery 形式
    output wire          busy,
    output wire          done,          // 一拍脉冲，固定在第 E_* 拍
    output wire [255:0]  x3, y3, z3,    // mode = 0 / 1 的结果（点加或倍点）
    output wire [255:0]  dx3, dy3, dz3, // mode = 2 的倍点结果（x3..z3 是点加结果）

    // ---- 外借模乘口（S3-G3，2026-12-23）----------------------------------
    // point_adder 空闲（busy = 0）时，把内部那份 modular_multiplier 借给上层用，
    // 省掉上层再实例化一份（一份就是几百个 DSP，见 AGENTS.md“资源 / 时序”）。
    // **约束：busy = 1 期间 ext_mul_sv 被忽略**，调用方必须保证借用和点运算不重叠
    // （scalar_multiplier 的域转换 / 曲线检查 / 求逆都在 ladder 之前或之后，天然不重叠）。
    // ext_mul_mv / ext_mul_r 是模乘自己的 m_valid / result，不受 busy 影响：
    // 点运算期间它们跟着内部发射跳动，调用方此时不该看。
    input  wire          ext_mul_sv,
    input  wire [255:0]  ext_mul_a,
    input  wire [255:0]  ext_mul_b,
    output wire          ext_mul_mv,
    output wire [255:0]  ext_mul_r
);

    localparam int LAT_MUL = MUL_LAT;

    // 三个程序拼成一张 ROM：ADD · DBL · LADDER，按基址 + 拍号索引（由 tool/elliptic/microcode_gen.py --emit 生成，MUL_LAT = 31，ADD_LAT = 2）
    localparam int OFF_ADD = 0;   // 43 条指令，发射 117 拍，最后结果拍 119
    localparam int OFF_DBL = 117;   // 34 条指令，发射 113 拍，最后结果拍 115
    localparam int OFF_LADDER = 230;   // 77 条指令，发射 119 拍，最后结果拍 121

    localparam int N_ADD = 117;   // 发射拍数
    localparam int E_ADD = 119;   // 全部结果写回的下一拍（done 在这一拍）
    localparam int N_DBL = 113;   // 发射拍数
    localparam int E_DBL = 115;   // 全部结果写回的下一拍（done 在这一拍）
    localparam int N_LADDER = 119;   // 发射拍数
    localparam int E_LADDER = 121;   // 全部结果写回的下一拍（done 在这一拍）

    localparam int ROM_DEPTH = 349;
    localparam logic [50:0] ROM_UC [0:ROM_DEPTH-1] = '{
        51'h0D00D70CAB402,  // ADD 第 0 拍
        51'h0E11580C8BC01,  // ADD 第 1 拍
        51'h0F091710AB422,  // ADD 第 2 拍
        51'h106BB00018000,  // ADD 第 3 拍
        51'h127C300018000,  // ADD 第 4 拍
        51'h156BB00018000,  // ADD 第 5 拍
        51'h6000300018000,  // ADD 第 6 拍
        51'h6000300018000,  // ADD 第 7 拍
        51'h6000300018000,  // ADD 第 8 拍
        51'h6000300018000,  // ADD 第 9 拍
        51'h6000300018000,  // ADD 第 10 拍
        51'h6000300018000,  // ADD 第 11 拍
        51'h6000300018000,  // ADD 第 12 拍
        51'h6000300018000,  // ADD 第 13 拍
        51'h6000300018000,  // ADD 第 14 拍
        51'h6000300018000,  // ADD 第 15 拍
        51'h6000300018000,  // ADD 第 16 拍
        51'h6000300018000,  // ADD 第 17 拍
        51'h6000300018000,  // ADD 第 18 拍
        51'h6000300018000,  // ADD 第 19 拍
        51'h6000300018000,  // ADD 第 20 拍
        51'h6000300018000,  // ADD 第 21 拍
        51'h6000300018000,  // ADD 第 22 拍
        51'h6000300018000,  // ADD 第 23 拍
        51'h6000300018000,  // ADD 第 24 拍
        51'h6000300018000,  // ADD 第 25 拍
        51'h6000300018000,  // ADD 第 26 拍
        51'h6000300018000,  // ADD 第 27 拍
        51'h6000300018000,  // ADD 第 28 拍
        51'h6000300018000,  // ADD 第 29 拍
        51'h6000300018000,  // ADD 第 30 拍
        51'h6000300018000,  // ADD 第 31 拍
        51'h600030000C5AD,  // ADD 第 32 拍
        51'h14339A39CCDAE,  // ADD 第 33 拍
        51'h60001B3DCC5AF,  // ADD 第 34 拍
        51'h600030000BA2D,  // ADD 第 35 拍
        51'h600018D1D4213,  // ADD 第 36 拍
        51'h600029D6D4A51,  // ADD 第 37 拍
        51'h6000300018000,  // ADD 第 38 拍
        51'h15343000139D1,  // ADD 第 39 拍
        51'h6000300018000,  // ADD 第 40 拍
        51'h6000300018000,  // ADD 第 41 拍
        51'h1493B00018000,  // ADD 第 42 拍
        51'h6000300018000,  // ADD 第 43 拍
        51'h6000300018000,  // ADD 第 44 拍
        51'h6000300018000,  // ADD 第 45 拍
        51'h6000300018000,  // ADD 第 46 拍
        51'h6000300018000,  // ADD 第 47 拍
        51'h6000300018000,  // ADD 第 48 拍
        51'h6000300018000,  // ADD 第 49 拍
        51'h6000300018000,  // ADD 第 50 拍
        51'h6000300018000,  // ADD 第 51 拍
        51'h6000300018000,  // ADD 第 52 拍
        51'h6000300018000,  // ADD 第 53 拍
        51'h6000300018000,  // ADD 第 54 拍
        51'h6000300018000,  // ADD 第 55 拍
        51'h6000300018000,  // ADD 第 56 拍
        51'h6000300018000,  // ADD 第 57 拍
        51'h6000300018000,  // ADD 第 58 拍
        51'h6000300018000,  // ADD 第 59 拍
        51'h6000300018000,  // ADD 第 60 拍
        51'h6000300018000,  // ADD 第 61 拍
        51'h6000300018000,  // ADD 第 62 拍
        51'h6000300018000,  // ADD 第 63 拍
        51'h6000300018000,  // ADD 第 64 拍
        51'h6000300014214,  // ADD 第 65 拍
        51'h6000300018000,  // ADD 第 66 拍
        51'h6000300018000,  // ADD 第 67 拍
        51'h600030000D210,  // ADD 第 68 拍
        51'h6000300018000,  // ADD 第 69 拍
        51'h6000300018000,  // ADD 第 70 拍
        51'h600028D62C214,  // ADD 第 71 拍
        51'h6000300018000,  // ADD 第 72 拍
        51'h6000300018000,  // ADD 第 73 拍
        51'h600027C5B35F0,  // ADD 第 74 拍
        51'h600030000C1F0,  // ADD 第 75 拍
        51'h6000300018000,  // ADD 第 76 拍
        51'h0D6CF0000B5EF,  // ADD 第 77 拍
        51'h0E83700018000,  // ADD 第 78 拍
        51'h0D84B00018000,  // ADD 第 79 拍
        51'h600030000B5AF,  // ADD 第 80 拍
        51'h6000300018000,  // ADD 第 81 拍
        51'h6000300018000,  // ADD 第 82 拍
        51'h0F9B700018000,  // ADD 第 83 拍
        51'h1073700018000,  // ADD 第 84 拍
        51'h6000300018000,  // ADD 第 85 拍
        51'h6000300018000,  // ADD 第 86 拍
        51'h6000300018000,  // ADD 第 87 拍
        51'h6000300018000,  // ADD 第 88 拍
        51'h6000300018000,  // ADD 第 89 拍
        51'h6000300018000,  // ADD 第 90 拍
        51'h6000300018000,  // ADD 第 91 拍
        51'h6000300018000,  // ADD 第 92 拍
        51'h6000300018000,  // ADD 第 93 拍
        51'h6000300018000,  // ADD 第 94 拍
        51'h6000300018000,  // ADD 第 95 拍
        51'h6000300018000,  // ADD 第 96 拍
        51'h6000300018000,  // ADD 第 97 拍
        51'h6000300018000,  // ADD 第 98 拍
        51'h6000300018000,  // ADD 第 99 拍
        51'h6000300018000,  // ADD 第 100 拍
        51'h6000300018000,  // ADD 第 101 拍
        51'h6000300018000,  // ADD 第 102 拍
        51'h6000300018000,  // ADD 第 103 拍
        51'h6000300018000,  // ADD 第 104 拍
        51'h6000300018000,  // ADD 第 105 拍
        51'h6000300018000,  // ADD 第 106 拍
        51'h6000300018000,  // ADD 第 107 拍
        51'h6000300018000,  // ADD 第 108 拍
        51'h600030000A5B4,  // ADD 第 109 拍
        51'h6000300018000,  // ADD 第 110 拍
        51'h6000300018000,  // ADD 第 111 拍
        51'h6000300018000,  // ADD 第 112 拍
        51'h6000300018000,  // ADD 第 113 拍
        51'h6000300018000,  // ADD 第 114 拍
        51'h6000300011DAF,  // ADD 第 115 拍
        51'h600030000A1D0,  // ADD 第 116 拍
        51'h0D00B00018000,  // DBL 第 0 拍
        51'h0E10B00018000,  // DBL 第 1 拍
        51'h0D00300018000,  // DBL 第 2 拍
        51'h1008B00018000,  // DBL 第 3 拍
        51'h1108700018000,  // DBL 第 4 拍
        51'h1000700018000,  // DBL 第 5 拍
        51'h6000300018000,  // DBL 第 6 拍
        51'h6000300018000,  // DBL 第 7 拍
        51'h6000300018000,  // DBL 第 8 拍
        51'h6000300018000,  // DBL 第 9 拍
        51'h6000300018000,  // DBL 第 10 拍
        51'h6000300018000,  // DBL 第 11 拍
        51'h6000300018000,  // DBL 第 12 拍
        51'h6000300018000,  // DBL 第 13 拍
        51'h6000300018000,  // DBL 第 14 拍
        51'h6000300018000,  // DBL 第 15 拍
        51'h6000300018000,  // DBL 第 16 拍
        51'h6000300018000,  // DBL 第 17 拍
        51'h6000300018000,  // DBL 第 18 拍
        51'h6000300018000,  // DBL 第 19 拍
        51'h6000300018000,  // DBL 第 20 拍
        51'h6000300018000,  // DBL 第 21 拍
        51'h6000300018000,  // DBL 第 22 拍
        51'h6000300018000,  // DBL 第 23 拍
        51'h6000300018000,  // DBL 第 24 拍
        51'h6000300018000,  // DBL 第 25 拍
        51'h6000300018000,  // DBL 第 26 拍
        51'h6000300018000,  // DBL 第 27 拍
        51'h6000300018000,  // DBL 第 28 拍
        51'h6000300018000,  // DBL 第 29 拍
        51'h6000300018000,  // DBL 第 30 拍
        51'h6000300018000,  // DBL 第 31 拍
        51'h600030000BDAD,  // DBL 第 32 拍
        51'h1433B0000C9CE,  // DBL 第 33 拍
        51'h600030000CDAD,  // DBL 第 34 拍
        51'h0F33F0000BA10,  // DBL 第 35 拍
        51'h600030000C1D2,  // DBL 第 36 拍
        51'h600019CDACA10,  // DBL 第 37 拍
        51'h1074700018000,  // DBL 第 38 拍
        51'h6000300018000,  // DBL 第 39 拍
        51'h6000300014E70,  // DBL 第 40 拍
        51'h6000300018000,  // DBL 第 41 拍
        51'h6000300018000,  // DBL 第 42 拍
        51'h6000300018000,  // DBL 第 43 拍
        51'h6000300018000,  // DBL 第 44 拍
        51'h6000300018000,  // DBL 第 45 拍
        51'h6000300018000,  // DBL 第 46 拍
        51'h6000300018000,  // DBL 第 47 拍
        51'h6000300018000,  // DBL 第 48 拍
        51'h6000300018000,  // DBL 第 49 拍
        51'h6000300018000,  // DBL 第 50 拍
        51'h6000300018000,  // DBL 第 51 拍
        51'h6000300018000,  // DBL 第 52 拍
        51'h6000300018000,  // DBL 第 53 拍
        51'h6000300018000,  // DBL 第 54 拍
        51'h6000300018000,  // DBL 第 55 拍
        51'h6000300018000,  // DBL 第 56 拍
        51'h6000300018000,  // DBL 第 57 拍
        51'h6000300018000,  // DBL 第 58 拍
        51'h6000300018000,  // DBL 第 59 拍
        51'h6000300018000,  // DBL 第 60 拍
        51'h6000300018000,  // DBL 第 61 拍
        51'h6000300018000,  // DBL 第 62 拍
        51'h6000300018000,  // DBL 第 63 拍
        51'h6000300018000,  // DBL 第 64 拍
        51'h600030001528F,  // DBL 第 65 拍
        51'h6000300018000,  // DBL 第 66 拍
        51'h6000300013DF0,  // DBL 第 67 拍
        51'h600030000D694,  // DBL 第 68 拍
        51'h6000300018000,  // DBL 第 69 拍
        51'h600017C2135ED,  // DBL 第 70 拍
        51'h600030000C2B4,  // DBL 第 71 拍
        51'h6000300018000,  // DBL 第 72 拍
        51'h600014BDEBDAD,  // DBL 第 73 拍
        51'h600018C614230,  // DBL 第 74 拍
        51'h6000300018000,  // DBL 第 75 拍
        51'h600030000B5AF,  // DBL 第 76 拍
        51'h0D84700018000,  // DBL 第 77 拍
        51'h0E84B00018000,  // DBL 第 78 拍
        51'h0F9B700018000,  // DBL 第 79 拍
        51'h1073700018000,  // DBL 第 80 拍
        51'h6000300018000,  // DBL 第 81 拍
        51'h6000300018000,  // DBL 第 82 拍
        51'h6000300018000,  // DBL 第 83 拍
        51'h6000300018000,  // DBL 第 84 拍
        51'h6000300018000,  // DBL 第 85 拍
        51'h6000300018000,  // DBL 第 86 拍
        51'h6000300018000,  // DBL 第 87 拍
        51'h6000300018000,  // DBL 第 88 拍
        51'h6000300018000,  // DBL 第 89 拍
        51'h6000300018000,  // DBL 第 90 拍
        51'h6000300018000,  // DBL 第 91 拍
        51'h6000300018000,  // DBL 第 92 拍
        51'h6000300018000,  // DBL 第 93 拍
        51'h6000300018000,  // DBL 第 94 拍
        51'h6000300018000,  // DBL 第 95 拍
        51'h6000300018000,  // DBL 第 96 拍
        51'h6000300018000,  // DBL 第 97 拍
        51'h6000300018000,  // DBL 第 98 拍
        51'h6000300018000,  // DBL 第 99 拍
        51'h6000300018000,  // DBL 第 100 拍
        51'h6000300018000,  // DBL 第 101 拍
        51'h6000300018000,  // DBL 第 102 拍
        51'h6000300018000,  // DBL 第 103 拍
        51'h6000300018000,  // DBL 第 104 拍
        51'h6000300018000,  // DBL 第 105 拍
        51'h6000300018000,  // DBL 第 106 拍
        51'h6000300018000,  // DBL 第 107 拍
        51'h6000300018000,  // DBL 第 108 拍
        51'h6000300018000,  // DBL 第 109 拍
        51'h6000300018000,  // DBL 第 110 拍
        51'h600030000A1AF,  // DBL 第 111 拍
        51'h6000300011DD0,  // DBL 第 112 拍
        51'h0D00D70CAB402,  // LADDER 第 0 拍
        51'h0E11580C8BC01,  // LADDER 第 1 拍
        51'h0F009710AB422,  // LADDER 第 2 拍
        51'h106BB00018000,  // LADDER 第 3 拍
        51'h1310B00018000,  // LADDER 第 4 拍
        51'h1100300018000,  // LADDER 第 5 拍
        51'h0F09300018000,  // LADDER 第 6 拍
        51'h1608B00018000,  // LADDER 第 7 拍
        51'h0E7C300018000,  // LADDER 第 8 拍
        51'h156BB00018000,  // LADDER 第 9 拍
        51'h1008700018000,  // LADDER 第 10 拍
        51'h1300700018000,  // LADDER 第 11 拍
        51'h6000300018000,  // LADDER 第 12 拍
        51'h6000300018000,  // LADDER 第 13 拍
        51'h6000300018000,  // LADDER 第 14 拍
        51'h6000300018000,  // LADDER 第 15 拍
        51'h6000300018000,  // LADDER 第 16 拍
        51'h6000300018000,  // LADDER 第 17 拍
        51'h6000300018000,  // LADDER 第 18 拍
        51'h6000300018000,  // LADDER 第 19 拍
        51'h6000300018000,  // LADDER 第 20 拍
        51'h6000300018000,  // LADDER 第 21 拍
        51'h6000300018000,  // LADDER 第 22 拍
        51'h6000300018000,  // LADDER 第 23 拍
        51'h6000300018000,  // LADDER 第 24 拍
        51'h6000300018000,  // LADDER 第 25 拍
        51'h6000300018000,  // LADDER 第 26 拍
        51'h6000300018000,  // LADDER 第 27 拍
        51'h6000300018000,  // LADDER 第 28 拍
        51'h6000300018000,  // LADDER 第 29 拍
        51'h6000300018000,  // LADDER 第 30 拍
        51'h6000300018000,  // LADDER 第 31 拍
        51'h600030000C5AD,  // LADDER 第 32 拍
        51'h1B339939CBDAE,  // LADDER 第 33 拍
        51'h600030000D1EF,  // LADDER 第 34 拍
        51'h600030000C22D,  // LADDER 第 35 拍
        51'h1B34DACE74A0F,  // LADDER 第 36 拍
        51'h1C351C462DE4E,  // LADDER 第 37 拍
        51'h60001B3DCCDAF,  // LADDER 第 38 拍
        51'h18349CDACE275,  // LADDER 第 39 拍
        51'h60001AE233A17,  // LADDER 第 40 拍
        51'h60002D56D59D3,  // LADDER 第 41 拍
        51'h14CC300018000,  // LADDER 第 42 拍
        51'h60002AD70CE73,  // LADDER 第 43 拍
        51'h0DB3B00018000,  // LADDER 第 44 拍
        51'h6000300018000,  // LADDER 第 45 拍
        51'h6000300018000,  // LADDER 第 46 拍
        51'h6000300018000,  // LADDER 第 47 拍
        51'h6000300018000,  // LADDER 第 48 拍
        51'h6000300018000,  // LADDER 第 49 拍
        51'h6000300018000,  // LADDER 第 50 拍
        51'h6000300018000,  // LADDER 第 51 拍
        51'h6000300018000,  // LADDER 第 52 拍
        51'h6000300018000,  // LADDER 第 53 拍
        51'h6000300018000,  // LADDER 第 54 拍
        51'h6000300018000,  // LADDER 第 55 拍
        51'h6000300018000,  // LADDER 第 56 拍
        51'h6000300018000,  // LADDER 第 57 拍
        51'h6000300018000,  // LADDER 第 58 拍
        51'h6000300018000,  // LADDER 第 59 拍
        51'h6000300018000,  // LADDER 第 60 拍
        51'h6000300018000,  // LADDER 第 61 拍
        51'h6000300018000,  // LADDER 第 62 拍
        51'h6000300018000,  // LADDER 第 63 拍
        51'h6000300018000,  // LADDER 第 64 拍
        51'h6000300014A5B,  // LADDER 第 65 拍
        51'h6000300018000,  // LADDER 第 66 拍
        51'h6000300018000,  // LADDER 第 67 拍
        51'h60002DEE8D252,  // LADDER 第 68 拍
        51'h6000300017398,  // LADDER 第 69 拍
        51'h6000300018000,  // LADDER 第 70 拍
        51'h6000196F74717,  // LADDER 第 71 拍
        51'h60002C722DE54,  // LADDER 第 72 拍
        51'h6000300018000,  // LADDER 第 73 拍
        51'h6000194B7462D,  // LADDER 第 74 拍
        51'h60001A6313DF7,  // LADDER 第 75 拍
        51'h60001DD28DDF7,  // LADDER 第 76 拍
        51'h600029424C231,  // LADDER 第 77 拍
        51'h0E7E9A628BE12,  // LADDER 第 78 拍
        51'h0FBBF0000B37B,  // LADDER 第 79 拍
        51'h0DBDB0000BE11,  // LADDER 第 80 拍
        51'h0E93F00018000,  // LADDER 第 81 拍
        51'h1094F00018000,  // LADDER 第 82 拍
        51'h11D3F00018000,  // LADDER 第 83 拍
        51'h1273F00018000,  // LADDER 第 84 拍
        51'h0DAD300018000,  // LADDER 第 85 拍
        51'h0FCD300018000,  // LADDER 第 86 拍
        51'h6000300018000,  // LADDER 第 87 拍
        51'h6000300018000,  // LADDER 第 88 拍
        51'h6000300018000,  // LADDER 第 89 拍
        51'h6000300018000,  // LADDER 第 90 拍
        51'h6000300018000,  // LADDER 第 91 拍
        51'h6000300018000,  // LADDER 第 92 拍
        51'h6000300018000,  // LADDER 第 93 拍
        51'h6000300018000,  // LADDER 第 94 拍
        51'h6000300018000,  // LADDER 第 95 拍
        51'h6000300018000,  // LADDER 第 96 拍
        51'h6000300018000,  // LADDER 第 97 拍
        51'h6000300018000,  // LADDER 第 98 拍
        51'h6000300018000,  // LADDER 第 99 拍
        51'h6000300018000,  // LADDER 第 100 拍
        51'h6000300018000,  // LADDER 第 101 拍
        51'h6000300018000,  // LADDER 第 102 拍
        51'h6000300018000,  // LADDER 第 103 拍
        51'h6000300018000,  // LADDER 第 104 拍
        51'h6000300018000,  // LADDER 第 105 拍
        51'h6000300018000,  // LADDER 第 106 拍
        51'h6000300018000,  // LADDER 第 107 拍
        51'h6000300018000,  // LADDER 第 108 拍
        51'h6000300018000,  // LADDER 第 109 拍
        51'h600030000A5CD,  // LADDER 第 110 拍
        51'h6000300018000,  // LADDER 第 111 拍
        51'h6000300018000,  // LADDER 第 112 拍
        51'h6000300018000,  // LADDER 第 113 拍
        51'h6000300018000,  // LADDER 第 114 拍
        51'h6000300011DB1,  // LADDER 第 115 拍
        51'h600030000A1F2,  // LADDER 第 116 拍
        51'h600030000ADCD,  // LADDER 第 117 拍
        51'h6000300012A0F   // LADDER 第 118 拍
    };

    // ---------------------------------------------------------------- 寄存器堆（三个写口、六个读口）
    // 三个写口 = 模乘 + 两个模加减（脚本保证同一拍不会有两路写同一个寄存器）。
    logic [255:0] rf [0:31];
    logic         run, done_r;          // 控制寄存器（见下）
    logic [15:0]  cyc;

    assign busy = run;
    assign done = done_r;
    assign x3   = rf[7];
    assign y3   = rf[8];
    assign z3   = rf[9];
    assign dx3  = rf[10];
    assign dy3  = rf[11];
    assign dz3  = rf[12];

    // ---------------------------------------------------------------- 微码取指
    // 取指是一级流水：`rom_idx` 每拍 +1（start 时装基址），ROM 输出打进 `ir`，
    // `ir` 才是这一拍真正发射的三条槽。这样关键路径里没有“cyc + 基址”的加法器，
    // 也没有 263 项 ROM 的多路选择——两者都落在 ir 的上一级（rom_idx → ROM → ir）。
    logic [15:0]  rom_idx;              // 本拍取的 ROM 下标（寄存器，只 +1）
    logic [15:0]  base_sel;             // 本模式在拼表里的基址
    logic [15:0]  n_issue, e_done;
    logic [50:0]  ir;                   // 本拍发射的 ROM 项

    always_comb begin
        case (mode)
            2'd1:    base_sel = 16'(OFF_DBL);
            2'd2:    base_sel = 16'(OFF_LADDER);
            default: base_sel = 16'(OFF_ADD);
        endcase
        case (mode)
            2'd1:    begin n_issue = 16'(N_DBL);    e_done = 16'(E_DBL);    end
            2'd2:    begin n_issue = 16'(N_LADDER); e_done = 16'(E_LADDER); end
            default: begin n_issue = 16'(N_ADD);    e_done = 16'(E_ADD);    end
        endcase
    end

    // 本拍是最后一个运行周期（cyc = e_done − 1）。注意：**结果这时还没写回**，
    // 要下一拍（cyc = e_done）才在 rf 里读得到。这一拍拉 start 只是为了不让取指空一拍，
    // 调用方要自己算出“这一拍”才行（本模块不给 last 输出）。
    logic run_last;
    assign run_last = run && (cyc == e_done - 16'd1);

    // 接受一次启动：空闲时，或者**最后一个运行周期**（同拍重启，输入由上层组合给出）
    logic accept;
    assign accept = start && (!run || run_last);

    // 取指地址：启动那一拍取基址（mode 的 4 选 1 只在这里出现，且 mode 由上层寄存器给、稳定），
    // 运行中每拍 +1；越过表尾读 0（e_done 那一拍本来就不发射）
    logic [15:0] rom_nx;
    assign rom_nx = accept ? base_sel : (rom_idx + 16'd1);

    logic [50:0] uc;
    assign uc = (rom_nx < 16'(ROM_DEPTH)) ? ROM_UC[rom_nx[8:0]] : 51'd0;

    logic [16:0] m_ins, a0_ins, a1_ins;
    logic [1:0]  m_op, a0_op, a1_op;
    logic        m_issue, a0_issue, a1_issue;

    always_comb begin
        m_ins   = ir[50:34];
        a1_ins  = ir[33:17];
        a0_ins  = ir[16:0];
        m_op    = m_ins[16:15];
        a0_op   = a0_ins[16:15];
        a1_op   = a1_ins[16:15];
        // 空槽（op = 3）不发射。**没有依赖检查**：操作数何时就绪是脚本离线算好的
        m_issue  = run && (m_op  != 2'd3) && (cyc < n_issue);
        a0_issue = run && (a0_op != 2'd3) && (cyc < n_issue);
        a1_issue = run && (a1_op != 2'd3) && (cyc < n_issue);
    end

    // ---------------------------------------------------------------- 模乘 / 模加减
    logic [255:0] mul_a, mul_b, mul_r;

    logic         add0_op, add1_op;
    logic [255:0] add0_a, add0_b, add0_r;
    logic [255:0] add1_a, add1_b, add1_r;
    logic         add0_unused, add1_unused;

    // m_valid 不接：写回时刻由本模块的发射流水线（mw_v）决定，两边都按 LAT_MUL 数拍
    // 空闲时把发射口让给外部（ext_*）：run = 0 时内部 m_issue 恒为 0，不会冲突。
    // 外部那条的结果 LAT 拍后回来，此时 mw_v 对应拍是 0（当时没有内部发射），不会误写寄存器堆。
    logic         mul_sv_eff;
    logic         mul_unused;
    logic [255:0] mul_a_eff, mul_b_eff;
    assign mul_sv_eff = run ? m_issue  : ext_mul_sv;
    assign mul_a_eff  = run ? mul_a    : ext_mul_a;
    assign mul_b_eff  = run ? mul_b    : ext_mul_b;
    assign ext_mul_r  = mul_r;

    // 外借发射的影子流水线：**ext_mul_mv 只对外借的那些乘脉冲**。
    // 不能直接把模乘的 m_valid 透出去——它对内部发射也会跳，而上层
    // （scalar_multiplier / sm2_core）是按“发一条等一条”配对的，
    // 多出来的脉冲会把它们的计数器带偏（症状：ladder 跑完之后上层永远等不到结果）。
    logic [LAT_MUL-1:0] ext_v;
    always_ff @(posedge clk) begin
        if (rst) ext_v <= '0;
        else     ext_v <= {ext_v[LAT_MUL-2:0], (~run) & ext_mul_sv};
    end
    assign ext_mul_mv = ext_v[LAT_MUL-1];

    modular_multiplier #(.MODULUS(MODULUS), .M0_INV(M0_INV)) u_mul (
        .clk(clk), .rst(rst), .s_valid(mul_sv_eff), .a(mul_a_eff), .b(mul_b_eff),
        .m_valid(mul_unused), .result(mul_r)
    );

    modular_adder #(.MODULUS(MODULUS)) u_add0 (
        .clk(clk), .rst(rst), .s_valid(a0_issue), .op(add0_op), .a(add0_a), .b(add0_b),
        .m_valid(add0_unused), .result(add0_r)
    );

    modular_adder #(.MODULUS(MODULUS)) u_add1 (
        .clk(clk), .rst(rst), .s_valid(a1_issue), .op(add1_op), .a(add1_a), .b(add1_b),
        .m_valid(add1_unused), .result(add1_r)
    );

    assign mul_a    = rf[m_ins[9:5]];
    assign mul_b    = rf[m_ins[4:0]];
    assign add0_op  = (a0_op == 2'd2);  // 1 = 加、2 = 减；空槽时无所谓
    assign add0_a   = rf[a0_ins[9:5]];
    assign add0_b   = rf[a0_ins[4:0]];
    assign add1_op  = (a1_op == 2'd2);
    assign add1_a   = rf[a1_ins[9:5]];
    assign add1_b   = rf[a1_ins[4:0]];

    // ---------------------------------------------------------------- 写回
    // 模乘：发射后第 LAT_MUL 拍写回（和 modular_multiplier 的 LAT 定义一致）。
    // 模加减：ADD_LAT 级流水（= modular_adder 的固定延迟 2，2026-12-23 起），
    // 发射后第 ADD_LAT 拍写回（和 microcode_gen.py 的 lat('add') 一致）。
    // 三个独立写口——脚本保证同一个寄存器不会在同一拍被两个写口同时写（check_static）。
    localparam int ADD_LAT = 2;
    logic [LAT_MUL-1:0] mw_v;
    logic [4:0]         mw_rd [0:LAT_MUL-1];
    logic [ADD_LAT-1:0] aw0_v, aw1_v;
    logic [4:0]         aw0_rd [0:ADD_LAT-1];
    logic [4:0]         aw1_rd [0:ADD_LAT-1];

    always_ff @(posedge clk) begin
        if (rst) begin
            mw_v  <= '0;
            aw0_v <= '0;
            aw1_v <= '0;
        end else begin
            mw_v[0] <= m_issue;
            mw_rd[0] <= m_ins[14:10];
            for (int i = 1; i < LAT_MUL; i++) begin
                mw_v[i]  <= mw_v[i-1];
                mw_rd[i] <= mw_rd[i-1];
            end
            aw0_v[0]  <= a0_issue;
            aw0_rd[0] <= a0_ins[14:10];
            aw1_v[0]  <= a1_issue;
            aw1_rd[0] <= a1_ins[14:10];
            for (int i = 1; i < ADD_LAT; i++) begin
                aw0_v[i]  <= aw0_v[i-1];
                aw0_rd[i] <= aw0_rd[i-1];
                aw1_v[i]  <= aw1_v[i-1];
                aw1_rd[i] <= aw1_rd[i-1];
            end
        end
    end

    logic mw_hit;
    assign mw_hit = mw_v[LAT_MUL-1];

    // ---------------------------------------------------------------- 控制
    always_ff @(posedge clk) begin
        if (rst) begin
            run     <= 1'b0;
            cyc     <= 16'd0;
            rom_idx <= 16'd0;
            done_r  <= 1'b0;
        end else begin
            done_r <= 1'b0;
            rom_idx <= rom_nx;
            ir      <= uc;

            // 三个写口（不同寄存器时互不影响；脚本保证不会写同一个）
            if (mw_hit)
                rf[mw_rd[LAT_MUL-1]] <= mul_r;
            if (aw0_v[ADD_LAT-1])
                rf[aw0_rd[ADD_LAT-1]] <= add0_r;
            if (aw1_v[ADD_LAT-1])
                rf[aw1_rd[ADD_LAT-1]] <= add1_r;

            if (accept) begin
                // 装载输入：R0..R6 = x1 y1 z1 x2 y2 z2 b（与微码生成脚本的 REG_IN 一致）。
                // 如果这一拍正好是上一轮的最后运行周期（run_last），输入的 x1..z2 必须由上层
                // **组合**从上一轮输出算出来——那时上一轮的结果还没写回 rf。
                rf[0]  <= x1;
                rf[1]  <= y1;
                rf[2]  <= z1;
                rf[3]  <= x2;
                rf[4]  <= y2;
                rf[5]  <= z2;
                rf[6]  <= curve_b;
                run    <= 1'b1;
                cyc    <= 16'd0;
            end else if (run) begin
                if (run_last) begin
                    // 全部结果在 cyc = e_done 之后可读，done 就停在这一拍（不再多等一拍）
                    run    <= 1'b0;
                    done_r <= 1'b1;
                end else begin
                    cyc <= cyc + 16'd1;
                end
            end
        end
    end

endmodule
