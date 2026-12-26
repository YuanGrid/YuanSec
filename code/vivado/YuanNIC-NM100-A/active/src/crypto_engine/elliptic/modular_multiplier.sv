// 256 位 Montgomery 模乘（SM2、P-256 这类 a = −3 的素数域曲线用）
//
// 64 位 limb 的 CIOS（Coarsely Integrated Operand Scanning）。CIOS 一轮：
//   把 a 乘 b 的一个 limb 加进累加器 T，同时求出归约系数 q，再让 T = (T + q·m) >> 64。
//
// 流水线（2026-12-23 S3 时序整改后）：
//   stage 0          输入寄存 a、b
//   每轮 7 级（M0_INV == 1，如 SM2 的 p）或 8 级（M0_INV ≠ 1，如 SM2 的 n）：
//     AMUL1  wide_multiply_dsp：4 个 32×32 部分积，寄存（DSP P 寄存器）
//     AMUL2  wide_multiply_sum：部分积加法树，寄存乘积 pr
//     ACOL   列加 T += a·b_i，寄存；M0_INV == 1 时同拍得 q = nc[0][63:0]（×1 是连线）
//     QMUL   （仅 M0_INV ≠ 1）q = qa·M0_INV mod 2^64，3 个 32×32 乘 + 32 位加，寄存
//     BMUL1  wide_multiply_dsp：q·m_j，寄存部分积
//     BMUL2  wide_multiply_sum：寄存乘积 qm
//     BCOL   列加 T += q·m，寄存 nc
//     BSHF   T >>= 64（纯连线 + 第 0 列一次 70 位加）；最后一轮的 BSHF 直接寄存归一化第 1 级
//   归一化：进位选择 6 列收口（1 级）
//   末次条件减（1 级）
//   → LAT = 1 + 4·STG_R + 2：p（M0_INV=1）31 拍，n（M0_INV≠1）35 拍。
//
// 关键点 1：**累加器是冗余列表示**。T = Σ c[j]·2^(64j)，每列 c[j] 是 70 位（64 + 6 位余量），
//   列与列之间不传播进位；进位留到最后的归一化收口。所以每级的列加只是 6 个
//   互相独立的三输入加法器，没有跨列串接。
//
// 关键点 2：64×64 乘法**不能让 Vivado 推断 DSP 级联**。直接写 `a * b` 会被综合成
//   4 个 DSP48E2 串成 C→PCOUT→PCIN→PCOUT→PCIN 的一条链，实测单这条链 3.9 ns。
//   改用 wide_multiply_dsp（手工拆 4 个 32×32，操作数是 32 位变量，各自独立）+ 寄存输出。
//
// 关键点 3：**每个流水级只做一类运算**。原来 A1（乘法+加法树）、A2（列加 + q 乘）
//   各挤一拍，OOC 实测 WNS −4.530 ns（point_adder，250 MHz）；现在乘法（DSP 级）、
//   加法树、列加、q 乘各占一拍。
//
// 资源：每个 32×32 乘约 2~3 个 DSP48E2；每轮 8 个 64×64（p 类）/ 8 个 + 3 个 32×32（n 类）。
//
// 常数时间：没有基于数据的跳转、没有提前结束、末次条件减用进位位做选择，周期数与操作数无关。
//
// 字序：256 位向量按 64 位 limb 小端排列，[63:0] 是最低位。
// Copyright (c) 2026 苏州垣易科技有限公司（YuanGrid）
`timescale 1ns / 1ps
`default_nettype none

module modular_multiplier #(
    // 缺省是 SM2 的 p（GB/T 32918.5-2017 推荐曲线）
    parameter logic [255:0] MODULUS = 256'hFFFF_FFFE_FFFF_FFFF_FFFF_FFFF_FFFF_FFFF_FFFF_FFFF_0000_0000_FFFF_FFFF_FFFF_FFFF,
    parameter logic [63:0]  M0_INV  = 64'h0000_0000_0000_0001      // −m⁻¹ mod 2^64（p 是 1，n 是 0x327F9E8872350975）
) (
    input  wire          clk,
    input  wire          rst,           // 同步复位、高有效（只清 valid，数据寄存器不复位）
    input  wire          s_valid,       // 可以每拍都发，吞吐 1/拍
    input  wire [255:0]  a,
    input  wire [255:0]  b,
    output wire          m_valid,       // s_valid 之后第 LAT 拍有效
    output wire [255:0]  result
);

    localparam int NC     = 6;          // 冗余列数（第 5 列恒为 0，只为移位留位）
    localparam int CW     = 70;         // 每列位宽
    localparam bit QSTG   = (M0_INV != 64'd1);     // M0_INV ≠ 1 时多一级 QMUL
    localparam int STG_R  = 7 + (QSTG ? 1 : 0);    // 每轮级数
    localparam int NSTG   = 1 + 4 * STG_R;         // 输入级 + 4 轮
    localparam int LAT    = NSTG + 2;              // + 归一化 + 末次条件减

    localparam int OFF_AMUL1 = 0;
    localparam int OFF_AMUL2 = 1;
    localparam int OFF_ACOL  = 2;
    localparam int OFF_QMUL  = QSTG ? 3 : -1;
    localparam int OFF_BMUL1 = 3 + (QSTG ? 1 : 0);
    localparam int OFF_BMUL2 = 4 + (QSTG ? 1 : 0);
    localparam int OFF_BCOL  = 5 + (QSTG ? 1 : 0);
    localparam int OFF_BSHF  = 6 + (QSTG ? 1 : 0);

    logic [255:0]  a_s   [0:NSTG-1];
    logic [255:0]  b_s   [0:NSTG-1];
    logic [CW-1:0] c_s   [0:NSTG-1][0:NC-1];
    logic [63:0]   z_am  [0:NSTG-1][0:3][0:3];   // AMUL1 部分积 [stage][wm][0..3]
    logic [127:0]  pr_s  [0:NSTG-1][0:3];        // AMUL2 乘积
    logic [63:0]   q_s   [0:NSTG-1];
    logic [63:0]   qa_s  [0:NSTG-1];             // QSTG 用：ACOL 出来的 T[0] 低 64 位
    logic [127:0]  qm_w  [0:NSTG-1][0:3];        // q·m 乘积（const_multiply_2s 自带 2 拍）
    logic [CW-1:0] nc_s  [0:NSTG-1][0:NC-1];     // BCOL 结果

    logic [63:0]   lw    [0:5];                  // 归一化第 1 级（最后一轮 BSHF 直接寄存）
    logic [5:0]    ov    [0:5];

    logic [255:0]  res_q;
    logic [LAT-1:0] vld;

    assign m_valid = vld[LAT-1];
    assign result  = res_q;

    always_ff @(posedge clk) begin
        if (rst) begin
            for (int i = 0; i < LAT; i++)
                vld[i] <= 1'b0;
        end else begin
            vld[0] <= s_valid;
            for (int i = 1; i < LAT; i++)
                vld[i] <= vld[i-1];
        end
    end

    // ------------------------------------------------------------------ 输入级
    always_ff @(posedge clk) begin
        a_s[0] <= a;
        b_s[0] <= b;
        for (int j = 0; j < NC; j++)
            c_s[0][j] <= {CW{1'b0}};
    end

    // ------------------------------------------------------------------ 4 轮 CIOS
    for (genvar k = 1; k < NSTG; k++) begin : g_stg
        localparam int RND = (k - 1) / STG_R;
        localparam int OFF = (k - 1) % STG_R;

        if (OFF == OFF_AMUL1) begin : g_amul1
            // A1：4 个 a·b_RND 的 32×32 部分积，寄存（DSP P 寄存器）
            for (genvar j = 0; j < 4; j++) begin : g_wm
                wide_multiply_dsp u_dsp (
                    .clk(clk),
                    .a  (a_s[k-1][64*j +: 64]),
                    .b  (b_s[k-1][64*RND +: 64]),
                    .z0 (z_am[k][j][0]),
                    .z1 (z_am[k][j][1]),
                    .z2 (z_am[k][j][2]),
                    .z3 (z_am[k][j][3])
                );
            end
            always_ff @(posedge clk) begin
                a_s[k] <= a_s[k-1];
                b_s[k] <= b_s[k-1];
                for (int j = 0; j < NC; j++)
                    c_s[k][j] <= c_s[k-1][j];
            end
        end else if (OFF == OFF_AMUL2) begin : g_amul2
            // A2：部分积加法树 → pr
            logic [127:0] pw [0:3];
            for (genvar j = 0; j < 4; j++) begin : g_sum
                wide_multiply_sum u_sum (
                    .z0 (z_am[k-1][j][0]),
                    .z1 (z_am[k-1][j][1]),
                    .z2 (z_am[k-1][j][2]),
                    .z3 (z_am[k-1][j][3]),
                    .p  (pw[j])
                );
            end
            always_ff @(posedge clk) begin
                for (int j = 0; j < 4; j++)
                    pr_s[k][j] <= pw[j];
                a_s[k] <= a_s[k-1];
                b_s[k] <= b_s[k-1];
                for (int j = 0; j < NC; j++)
                    c_s[k][j] <= c_s[k-1][j];
            end
        end else if (OFF == OFF_ACOL) begin : g_acol
            // A3：T += a·b_i，q = T[0]·(−m⁻¹)（M0_INV == 1 时 q 就是 nc[0][63:0]）
            logic [CW-1:0] nc [0:NC-1];
            always_comb begin
                for (int j = 0; j < NC; j++) begin
                    logic [CW-1:0] base, plo, phi;
                    base = c_s[k-1][j];
                    plo  = (j < 4)  ? {{(CW-64){1'b0}}, pr_s[k-1][j][63:0]}          : {CW{1'b0}};
                    phi  = (j > 0 && j <= 4) ? {{(CW-64){1'b0}}, pr_s[k-1][j-1][127:64]} : {CW{1'b0}};
                    nc[j] = base + plo + phi;
                end
            end
            always_ff @(posedge clk) begin
                for (int j = 0; j < NC; j++)
                    c_s[k][j] <= nc[j];
                if (QSTG) qa_s[k] <= nc[0][63:0];
                else      q_s[k]  <= nc[0][63:0];
                a_s[k] <= a_s[k-1];
                b_s[k] <= b_s[k-1];
            end
        end else if (QSTG && OFF == OFF_QMUL) begin : g_qmul
            // 仅 M0_INV ≠ 1：q = qa·M0_INV mod 2^64（只要低 64 位）
            (* use_dsp = "yes" *) logic [63:0] qz0;
            (* use_dsp = "yes" *) logic [63:0] qz1, qz2;
            logic [31:0] qh;
            always_comb begin
                qz0 = qa_s[k-1][31:0]  * M0_INV[31:0];
                qz1 = qa_s[k-1][31:0]  * M0_INV[63:32];
                qz2 = qa_s[k-1][63:32] * M0_INV[31:0];
                qh  = qz0[63:32] + qz1[31:0] + qz2[31:0];
            end
            always_ff @(posedge clk) begin
                q_s[k] <= {qh, qz0[31:0]};
                for (int j = 0; j < NC; j++)
                    c_s[k][j] <= c_s[k-1][j];
                a_s[k] <= a_s[k-1];
                b_s[k] <= b_s[k-1];
            end
        end else if (OFF == OFF_BMUL1) begin : g_bmul1
            // B1/B2：q·m_j。m 是编译期常数，交给 const_multiply_2s 自己选路
            //（NAF 项少就是移位加减、0 DSP；“随机”常数退回 DSP）。
            // 它自带 2 拍延迟，结果在 BMUL2 之后、BCOL 读的那一拍组合可见，
            // 所以这里直接写 qm_w[k]，g_bmul2 只剩流水寄存。
            for (genvar j = 0; j < 4; j++) begin : g_cm
                const_multiply_2s #(.K(MODULUS[64*j +: 64])) u_cm (
                    .clk(clk),
                    .a  (q_s[k-1]),
                    .p  (qm_w[k][j])
                );
            end
            always_ff @(posedge clk) begin
                a_s[k] <= a_s[k-1];
                b_s[k] <= b_s[k-1];
                for (int j = 0; j < NC; j++)
                    c_s[k][j] <= c_s[k-1][j];
            end
        end else if (OFF == OFF_BMUL2) begin : g_bmul2
            // B2：常数乘的第 2 拍在 const_multiply_2s 内部，这里只传流水线上下文
            always_ff @(posedge clk) begin
                a_s[k] <= a_s[k-1];
                b_s[k] <= b_s[k-1];
                for (int j = 0; j < NC; j++)
                    c_s[k][j] <= c_s[k-1][j];
            end
        end else if (OFF == OFF_BCOL) begin : g_bcol
            // B3：T += q·m（qm_w 由两级之前的 BMUL1 发起，这一拍正好有效）
            logic [CW-1:0] nc [0:NC-1];
            always_comb begin
                for (int j = 0; j < NC; j++) begin
                    logic [CW-1:0] base, qlo, qhi;
                    base = c_s[k-1][j];
                    qlo  = (j < 4)  ? {{(CW-64){1'b0}}, qm_w[k-2][j][63:0]}          : {CW{1'b0}};
                    qhi  = (j > 0 && j <= 4) ? {{(CW-64){1'b0}}, qm_w[k-2][j-1][127:64]} : {CW{1'b0}};
                    nc[j] = base + qlo + qhi;
                end
            end
            always_ff @(posedge clk) begin
                for (int j = 0; j < NC; j++) begin
                    nc_s[k][j] <= nc[j];
                    c_s[k][j]  <= c_s[k-1][j];
                end
                a_s[k] <= a_s[k-1];
                b_s[k] <= b_s[k-1];
            end
        end else begin : g_bshf
            // B4：T >>= 64
            // nc[0] 的低 64 位是精确的 0（q 的定义保证），只要它的高 6 位并进新的第 0 列；
            // 其余各列只是下标减一，纯连线。
            logic [CW-1:0] cn [0:NC-1];
            always_comb begin
                cn[0] = nc_s[k-1][1] + {{(CW-(CW-64)){1'b0}}, nc_s[k-1][0][CW-1:64]};
                for (int j = 1; j < NC-1; j++)
                    cn[j] = nc_s[k-1][j+1];
                cn[NC-1] = {CW{1'b0}};
            end
            if (RND == 3) begin : g_last
                // 最后一轮直接寄存归一化第 1 级的 lw / ov（省 1 级）
                always_ff @(posedge clk) begin
                    for (int j = 0; j < NC; j++) begin
                        lw[j] <= cn[j][63:0];
                        ov[j] <= cn[j][CW-1:64];
                    end
                end
            end else begin : g_mid
                always_ff @(posedge clk) begin
                    for (int j = 0; j < NC; j++)
                        c_s[k][j] <= cn[j];
                    a_s[k] <= a_s[k-1];
                    b_s[k] <= b_s[k-1];
                end
            end
        end
    end

    // ------------------------------------------------------------------ 归一化（进位选择）
    // c[j] = lw[j] + ov[j]·2^64，所以 V = Σ (lw[j] + ov[j−1])·2^(64j)，第 0 个字只取 lw[0]。
    // 每列把 +0 / +1（上一列进位）两种结果并行算好，用上一列进位选择，避免 6 条 66 位进位链串接。
    logic [65:0]  sn [0:5];
    logic [65:0]  s0 [1:5];
    logic [65:0]  s1 [1:5];
    logic [255:0] nrm;
    logic         ovf;
    logic [255:0] nrm_q;
    logic         ovf_q;

    always_comb begin
        sn[0] = {2'b00, lw[0]};
        for (int j = 1; j < 6; j++) begin
            s0[j] = {2'b00, lw[j]} + {60'b0, ov[j-1]};
            s1[j] = {2'b00, lw[j]} + {60'b0, ov[j-1]} + 66'd1;
            sn[j] = sn[j-1][64] ? s1[j] : s0[j];
        end
        nrm = {sn[3][63:0], sn[2][63:0], sn[1][63:0], sn[0][63:0]};
        ovf = (sn[4] != 66'd0) | (sn[5] != 66'd0);   // 第 256 位及以上（V < 2m < 2^257，最多 1 位）
    end

    always_ff @(posedge clk) begin
        nrm_q <= nrm;
        ovf_q <= ovf;
    end

    // ------------------------------------------------------------------ 末次条件减：T < 2m，最多减一次
    logic [256:0] sub_t;
    logic [256:0] sub_d;
    always_comb begin
        sub_t = {ovf_q, nrm_q};
        sub_d = sub_t - {1'b0, MODULUS};
    end
    always_ff @(posedge clk) begin
        res_q <= sub_d[256] ? sub_t[255:0] : sub_d[255:0];
    end

endmodule

`default_nettype wire
