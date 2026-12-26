// SM2 常数时间标量乘 [k]P（Montgomery ladder）
//
// 对外接口对应 code/pqc/include/device_request.h 的 SM2 scalar_mul / keygen：
//   输入 k（32 字节大端）‖ P（x‖y，各 32 字节大端，仿射，不带 0x04 前缀）
//   输出 [k]P（x‖y，各 32 字节大端）；use_base = 1 时用曲线基点 G（[k]G，keygen 用）
// 本模块内部按 256 位 limb 小端工作（[63:0] 是最低 64 位），**字节序（大端 ↔ limb）由上层
// lane / 测试台在连线层做**，这是引擎里唯一需要关心字节序的地方（见 AGENTS.md）。
//
// 算法（和 code/pqc/simulator/elliptic_curve.c 的 ecc_point_mul 逐条对应）：
//   1. 检查 k ∈ [1, n−1]（n = ORDER）、坐标 < p、点在曲线上；失败 err = 5（YPQC_ERR_INPUT）
//   2. 域转换进 Montgomery 形式（乘 R²）
//   3. Montgomery ladder：r0 = O、r1 = P，i 从 255 到 0 每位做
//        A = k_i ? r1 : r0，B = k_i ? r0 : r1
//        r0 / r1 ← (2A, A+B)（k_i = 0）或 (A+B, 2A)（k_i = 1）
//      参考模型的「cswap → 加 → 倍 → cswap」两次交换在这里合并成 A / B 的选择，
//      运算序列与 k 的任何一位都无关（常数时间）。
//   4. 输出前求逆 z^(p−2)：**定长 4 位窗口**（见下），指数是公开常数
//   5. 出 Montgomery 形式，输出仿射坐标
//
// 常数时间：ladder 的 256 轮每轮都是「一次点加 + 一次倍点」，没有基于 k 的分支、
// 没有提前结束；求逆的窗口序列只由公开常数 p−2 决定。只有输入合法性检查会让拍数变短
// （非法输入直接返回错误），这不泄漏密钥。
//
// 周期数（2026-12-12 实测 31,810 拍 = 127.2 µs @250 MHz，见 AGENTS.md「性能结论」）：
//   129（装载 / 域转换 / 曲线检查）+ 256 × 93（ladder）+ 7,776（求逆 321 笔模乘 + 建表）+ 97（输出）
//   = 31,810 拍，和输入完全无关（常数时间用例逐拍一致）。
//   **ladder 循环里一轮是 93 拍，不是 point_adder 单跑的 92 拍**：`done` 是寄存器输出，
//   观察到 done 的那一拍才能拉下一轮的 start，中间隔一个接受拍。point_adder 的
//   「run_last 同拍重启」快路径要调用方自己算出那一拍，本模块没走（省 256 拍 = 0.8%，先不做）。
//   求逆 24 拍/笔 = 模乘 LAT(23) + 1 个发射拍；55 个非零窗口各 1 笔乘、8 个零窗口一笔都不发。
//
// 资源：本模块自己有一份 256 位模乘（域转换 / 曲线检查 / 求逆）+ 一份模加减，
// point_adder 内部另有一份模乘 + 两份模加减。都用同一个 MODULUS。DSP 预算见 AGENTS.md。
//
// ladder 一步的接口：point_adder mode = 2，x3..z3 出 A+B、dx3..dz3 出 2A，
// 一次 start / done 拿两个结果（原来要启动两次、分别等 done）。
//
// Copyright (c) 2026 苏州垣易科技有限公司（YuanGrid）
`timescale 1ns / 1ps
`default_nettype none

module scalar_multiplier #(
    // 缺省是 SM2 的 p（GB/T 32918.5-2017 推荐曲线）
    parameter logic [255:0] MODULUS = 256'hFFFF_FFFE_FFFF_FFFF_FFFF_FFFF_FFFF_FFFF_FFFF_FFFF_0000_0000_FFFF_FFFF_FFFF_FFFF,
    parameter logic [63:0]  M0_INV  = 64'h0000_0000_0000_0001,      // −p⁻¹ mod 2^64
    parameter logic [255:0] ORDER   = 256'hFFFF_FFFE_FFFF_FFFF_FFFF_FFFF_FFFF_FFFF_7203_DF6B_21C6_052B_53BB_F409_39D5_4123,
    parameter logic [255:0] CURVE_B = 256'h28E9_FA9E_9D9F_5E34_4D5A_9E4B_CF65_09A7_F397_89F5_15AB_8F92_DDBC_BD41_4D94_0E93,
    parameter logic [255:0] BASE_X  = 256'h32C4_AE2C_1F19_8119_5F99_0446_6A39_C994_8FE3_0BBF_F266_0BE1_715A_4589_334C_74C7,
    parameter logic [255:0] BASE_Y  = 256'hBC37_36A2_F4F6_779C_59BD_CEE3_6B69_2153_D0A9_877C_C62A_4740_02DF_32E5_2139_F0A0,
    // 模乘的固定延迟，**必须等于 modular_multiplier 的 localparam LAT**（同时传给 point_adder）
    parameter int           MUL_LAT = 31
) (
    input  wire          clk,
    input  wire          rst,           // 同步复位、高有效
    input  wire          start,
    input  wire [255:0]  scalar,        // k，小端 limb 表示
    input  wire          use_base,      // 1 = [k]G（忽略 point_x / point_y）
    input  wire [255:0]  point_x,       // 仿射 x，普通整数（不是 Montgomery 形式）
    input  wire [255:0]  point_y,
    output wire          busy,
    output wire          done,          // 一拍脉冲（出错时也脉冲，同时 err ≠ 0）
    output wire [7:0]    err,           // 0 成功；5 = YPQC_ERR_INPUT
    output wire [255:0]  out_x,         // 仿射 x（普通整数）
    output wire [255:0]  out_y,

    // ---- 外借模乘口（S3-G3，2026-12-23）----------------------------------
    // 把 point_adder 的外借口再往上透出一层：本模块 busy = 0 时，上层（sm2_core）
    // 可以借这份模 p 的 modular_multiplier 做自己的域运算，不必再实例化一份。
    // **约束同 point_adder：busy = 1 期间 ext_mul_sv 被忽略。**
    input  wire          ext_mul_sv,
    input  wire [255:0]  ext_mul_a,
    input  wire [255:0]  ext_mul_b,
    output wire          ext_mul_mv,
    output wire [255:0]  ext_mul_r
);

    localparam logic [7:0] E_INPUT = 8'd5;          // YPQC_ERR_INPUT

    // ---------------------------------------------------------------- 由 MODULUS 推导的常数
    // 全部在 elaborate 时算出来，不写死 —— 换曲线只改 MODULUS / ORDER / CURVE_B / BASE_X / BASE_Y，
    // 不会再出现「常数和模数不配套」这类静默错误（M0_INV 仍然要配套，它没法从 MODULUS 反推）。
    function automatic logic [255:0] mul_by_two_pow256(input logic [255:0] v, input logic [255:0] m);
        // v·2²⁵⁶ mod m：从 v 开始倍加 256 次，每步 r < m，所以一次条件减就够
        logic [256:0] r;
        r = {1'b0, v};
        for (int i = 0; i < 256; i++) begin
            r = r << 1;
            if (r >= {1'b0, m})
                r = r - {1'b0, m};
        end
        return r[255:0];
    endfunction

    localparam logic [255:0] MONT_ONE = mul_by_two_pow256(256'd1, MODULUS);   // 1·R mod p
    localparam logic [255:0] MONT_R2  = mul_by_two_pow256(MONT_ONE, MODULUS); // R² mod p
    localparam logic [255:0] MONT_B   = mul_by_two_pow256(CURVE_B, MODULUS);  // b·R mod p
    localparam logic [255:0] FERMAT_E = MODULUS - 256'd2;                     // p − 2

    // 求逆用 4 位定长窗口：acc = acc^16 · T[d_i]，d_i 是 p−2 的第 i 个 16 进制位。
    // 指数是公开常数，窗口里有几个 0 也就固定，拍数只和 MODULUS 有关（与 k、P 无关）。
    // 模乘笔数（SM2 的 p−2）：建表 14 + 平方 63×4 = 252 + 非零窗口 55 = **321 笔**。
    // w = 4 最省：平方数固定在 256 笔，窗口越宽表越大（w = 5 约 332 笔、w = 3 约 336 笔，
    // 且 3 除不尽 256）；这两个是数出来的模型值，没单独上仿真。
    localparam int INV_W = 4;
    localparam int INV_NW = 256 / INV_W;                       // 64 个窗口
    localparam logic [3:0] INV_TOP_DIG = FERMAT_E[255 -: 4];   // 最高窗口（常数下标）

    // ---------------------------------------------------------------- 状态机
    localparam logic [5:0]
        S_IDLE    = 6'd0,
        S_LOAD    = 6'd1,
        S_CHK0    = 6'd2,
        // 域转换：xm = x·R²、ym = y·R²
        S_CONV1   = 6'd3,  S_CONV1W = 6'd4,
        S_CONV2   = 6'd5,  S_CONV2W = 6'd6,
        // 曲线检查（Montgomery 形式）：y² == x³ − 3x + b
        S_OC1     = 6'd7,  S_OC1W   = 6'd8,
        S_OC2     = 6'd9,  S_OC2W   = 6'd10,
        S_OC3     = 6'd11, S_OC3W   = 6'd12,
        S_OC4     = 6'd13, S_OC5    = 6'd14, S_OC6 = 6'd15, S_OC7 = 6'd16, S_OC8 = 6'd17,
        // 模加延迟 2 拍（2026-12-23）：每次加减后等 add_mv 再发下一条
        S_OC4W    = 6'd40, S_OC5W   = 6'd41, S_OC6W = 6'd42, S_OC7W = 6'd43,
        // ladder（每轮一次 point_adder，mode = 2 同时出 A+B 和 2A）
        S_LAD_INIT = 6'd18,
        S_LAD_STEP = 6'd19,
        S_LAD_WAIT = 6'd20,
        // 求逆：建表 → 逐窗口（4 次平方 + 1 次乘）
        S_INV1    = 6'd21,
        S_TBL     = 6'd22, S_TBLW   = 6'd23,
        S_SQ      = 6'd24, S_SQW    = 6'd25,
        S_WM      = 6'd26, S_WMW    = 6'd27,
        S_NXW     = 6'd28, S_LOADT  = 6'd39,
        // 输出
        S_OUT1    = 6'd29, S_OUT1W  = 6'd30,
        S_OUT2    = 6'd31, S_OUT2W  = 6'd32,
        S_OUT3    = 6'd33, S_OUT3W  = 6'd34,
        S_OUT4    = 6'd35, S_OUT4W  = 6'd36,
        S_DONE    = 6'd37, S_ERR    = 6'd38;

    logic [5:0] st;

    // ---------------------------------------------------------------- 数据寄存器
    logic [255:0] px_r, py_r;          // 输入点（普通形式）
    logic [255:0] xm, ym;              // 输入点（Montgomery 形式）
    logic [255:0] sq_y, sq_x, cb_x3;   // 曲线检查中间值
    logic [255:0] oc_tmp;              // 曲线检查模加链的结果暂存（模加延迟 2 拍，在等待态锁存）
    logic [255:0] r0x, r0y, r0z;       // ladder 的 R0
    logic [255:0] r1x, r1y, r1z;       // ladder 的 R1
    logic [255:0] acc, base;           // 求逆累加器 / 底数（Montgomery 形式）
    logic [255:0] tbl [1:15];          // 窗口预计算表 T[1..15] = base^1..base^15
    logic [255:0] ixm, iym;            // 归一化后的 Montgomery 形式坐标
    logic [255:0] k_sh;                // 标量移位寄存器，[255] 是当前位
    logic [255:0] out_x_r, out_y_r;
    logic [7:0]   idx;                 // ladder 的位下标（255..0）
    logic [3:0]   ti;                  // 建表指针（1..14）
    logic [1:0]   sqc;                 // 窗口内平方计数（0..3）
    logic [5:0]   wi;                  // 窗口下标（62..0）
    logic [7:0]   err_r;
    logic         use_base_r;

    assign busy  = (st != S_IDLE) && (st != S_DONE);
    assign done  = (st == S_DONE);
    assign err   = err_r;
    assign out_x = out_x_r;
    assign out_y = out_y_r;

    // ---------------------------------------------------------------- ladder 的一轮
    // point_adder 的接口（声明在用到它的组合逻辑之前）
    logic [255:0] pa_r1x, pa_r1y, pa_r1z;      // 输入点的 x1 / y1 / z1 = A
    logic [255:0] pa_r2x, pa_r2y, pa_r2z;      // 输入点的 x2 / y2 / z2 = B
    logic         pa_start;
    logic [1:0]   pa_mode;                     // ladder 固定 2（同时出 A+B 和 2A）
    logic         pa_busy, pa_done;
    logic [255:0] pa_x3, pa_y3, pa_z3;         // 点加结果 A+B
    logic [255:0] pa_dx3, pa_dy3, pa_dz3;      // 倍点结果 2A

    // 当前位 / 下一位：下一轮用的位是移位之后的 k_sh[255]，也就是现在的 k_sh[254]。
    // 除了第一轮（S_LAD_STEP 用 S_LAD_INIT 装好的 r0 / r1），中间每一轮的输入都在 pa_done
    // 那一拍**直接由 point_adder 的输出组合给出**：
    //   r0' = k_i ? A+B : 2A，r1' = k_i ? 2A : A+B
    //   A'  = k_{i-1} ? r1' : r0' = (k_i == k_{i-1}) ? 2A : A+B
    // 所以只要一个比较位 lad_sel 就能选，不用先把 r0 / r1 写回寄存器——**这是 ladder 的数据通路，
    // 不是可选优化**：r0 / r1 寄存器只在最后一轮（idx = 0）才把 r0 锁下来给求逆用。
    logic         lad_bit, lad_nxt, lad_sel, lad_run;
    assign lad_bit = k_sh[255];
    assign lad_nxt = k_sh[254];
    assign lad_sel = (lad_bit == lad_nxt);                       // 1 = 下一轮的 A 是 2A
    assign lad_run = (st == S_LAD_WAIT) && pa_done && (idx != 8'd0);

    assign pa_r1x = lad_run ? (lad_sel ? pa_dx3 : pa_x3) : (lad_bit ? r1x : r0x);
    assign pa_r1y = lad_run ? (lad_sel ? pa_dy3 : pa_y3) : (lad_bit ? r1y : r0y);
    assign pa_r1z = lad_run ? (lad_sel ? pa_dz3 : pa_z3) : (lad_bit ? r1z : r0z);
    assign pa_r2x = lad_run ? (lad_sel ? pa_x3 : pa_dx3) : (lad_bit ? r0x : r1x);
    assign pa_r2y = lad_run ? (lad_sel ? pa_y3 : pa_dy3) : (lad_bit ? r0y : r1y);
    assign pa_r2z = lad_run ? (lad_sel ? pa_z3 : pa_dz3) : (lad_bit ? r0z : r1z);

    point_adder #(.MODULUS(MODULUS), .M0_INV(M0_INV), .MUL_LAT(MUL_LAT)) u_point (
        .clk(clk), .rst(rst), .start(pa_start), .mode(pa_mode),
        .x1(pa_r1x), .y1(pa_r1y), .z1(pa_r1z),
        .x2(pa_r2x), .y2(pa_r2y), .z2(pa_r2z),
        .curve_b(MONT_B),
        .busy(pa_busy), .done(pa_done),
        .x3(pa_x3), .y3(pa_y3), .z3(pa_z3),
        .dx3(pa_dx3), .dy3(pa_dy3), .dz3(pa_dz3),
        .ext_mul_sv(pm_sv), .ext_mul_a(pm_a), .ext_mul_b(pm_b),
        .ext_mul_mv(pm_mv), .ext_mul_r(mul_r)
    );

    // ---------------------------------------------------------------- 模乘：借 point_adder 的那一份
    // S3-G3（2026-12-23）：本模块原来自带一份 modular_multiplier，但它只在 ladder **之前**
    // （域转换、曲线检查）和**之后**（Fermat 求逆）用，和 point_adder 里那份在时间上完全不重叠。
    // 现在统一借 u_point 的外借口，省下整整一份模乘（p 类 224 DSP，见 elliptic/AGENTS.md）。
    // 本模块自己的请求（mul_sv）和上层转进来的请求（ext_mul_sv）也不重叠：
    // 上层只在本模块 busy = 0 时用，所以这里简单按 busy 选路即可。
    logic         mul_sv;
    logic [255:0] mul_a, mul_b, mul_r;
    logic         mul_mv;
    logic         pm_sv;
    logic [255:0] pm_a, pm_b;
    logic         pm_mv;

    assign pm_sv = busy ? mul_sv : ext_mul_sv;
    assign pm_a  = busy ? mul_a  : ext_mul_a;
    assign pm_b  = busy ? mul_b  : ext_mul_b;
    assign ext_mul_r  = mul_r;

    // 和 point_adder 里一样，要把“这条结果是谁发的”区分开：本模块按
    // mul_iss / mul_res 配对，上层 sm2_core 按发一条等一条，谁都不能看到别人的脉冲。
    logic [MUL_LAT-1:0] own_v, up_v;
    always_ff @(posedge clk) begin
        if (rst) begin
            own_v <= '0;
            up_v  <= '0;
        end else begin
            own_v <= {own_v[MUL_LAT-2:0],   busy  & mul_sv};
            up_v  <= {up_v [MUL_LAT-2:0], (~busy) & ext_mul_sv};
        end
    end
    assign mul_mv     = pm_mv & own_v[MUL_LAT-1];
    assign ext_mul_mv = pm_mv & up_v [MUL_LAT-1];

    logic         add_sv, add_op, add_mv;
    logic [255:0] add_a, add_b, add_r;

    modular_adder #(.MODULUS(MODULUS)) u_add (
        .clk(clk), .rst(rst), .s_valid(add_sv), .op(add_op), .a(add_a), .b(add_b),
        .m_valid(add_mv), .result(add_r)
    );

    // 当前窗口的 digit（公开常数 p−2 的一段，和 k / P 无关）
    logic [3:0] win_dig;
    assign win_dig = FERMAT_E[wi * INV_W +: 4];

    // ---------------------------------------------------------------- 模乘结果标签（2026-12-12）
    // 光等 `mul_mv` 不够：只要有一个状态**发了乘却不进对应的等待态**，那条乘的结果 LAT 拍后
    // 回来，就会被后面的状态当成自己那条取走（历史 bug：S_WM 在 digit = 0 时也发，结果被平方
    // 状态吃掉，acc 归零，求逆整条塌掉）。所以给每条乘编号：
    //   mul_iss —— 已发射条数，发射那一拍加一；
    //   mul_res —— 已回条数，`mul_mv` 那一拍加一，所以**当前回来的这条的号就是 mul_res**；
    //   mul_exp —— 发射方记下“我等的是第几条”。
    // 等待态用 `mul_hit = mul_mv && (mul_res == mul_exp)`。没人等的乘只让 mul_res 暂时落后，
    // 后面照样能配上对——两个计数各数各的，不需要谁去“清”它，也不需要知道 LAT 是几。
    // 3 位够用：本设计同一时刻最多一条乘在飞（FSM 串行），要误配得连着跨过 8 条。
    localparam int TAG_W = 3;
    logic [TAG_W-1:0] mul_iss, mul_res, mul_exp;
    logic             mul_hit;
    assign mul_hit = mul_mv && (mul_res == mul_exp);

    // ---------------------------------------------------------------- 运算单元的输入（组合）
    always_comb begin
        mul_sv = 1'b0;
        mul_a  = 256'd0;
        mul_b  = 256'd0;
        add_sv = 1'b0;
        add_op = 1'b0;
        add_a  = 256'd0;
        add_b  = 256'd0;
        pa_start = 1'b0;
        pa_mode  = 2'd2;                       // 只有 ladder 用 point_adder
        case (st)
            // 域转换：x·R²、y·R²
            S_CONV1: begin mul_sv = 1'b1; mul_a = px_r; mul_b = MONT_R2;  end
            S_CONV2: begin mul_sv = 1'b1; mul_a = py_r; mul_b = MONT_R2;  end
            // 曲线检查：y²、x²、x³
            S_OC1:   begin mul_sv = 1'b1; mul_a = ym;   mul_b = ym;       end
            S_OC2:   begin mul_sv = 1'b1; mul_a = xm;   mul_b = xm;       end
            S_OC3:   begin mul_sv = 1'b1; mul_a = sq_x; mul_b = xm;       end
            // 3x = (x + x) + x
            S_OC4:   begin add_sv = 1'b1; add_op = 1'b0; add_a = xm;     add_b = xm;    end
            S_OC5:   begin add_sv = 1'b1; add_op = 1'b0; add_a = oc_tmp; add_b = xm;    end
            // x³ − 3x
            S_OC6:   begin add_sv = 1'b1; add_op = 1'b1; add_a = cb_x3;  add_b = oc_tmp; end
            // + b
            S_OC7:   begin add_sv = 1'b1; add_op = 1'b0; add_a = oc_tmp; add_b = MONT_B; end
            // ladder：一次启动同时算 A+B 和 2A。下一轮的输入就在 pa_done 那一拍由结果组合给出
            S_LAD_STEP: pa_start = 1'b1;
            S_LAD_WAIT: pa_start = lad_run;
            // 建表：T[i+1] = T[i] · base（T[1] 就是 base 本身）
            S_TBL:   begin mul_sv = 1'b1; mul_a = tbl[ti]; mul_b = base;  end
            // 窗口内：acc = acc²
            S_SQ:    begin mul_sv = 1'b1; mul_a = acc; mul_b = acc;       end
            // 窗口末：acc = acc · T[d_i]。**digit = 0 时一笔都不发**：这一位本来就不用乘，
            // 发了只会在 LAT 拍后回来一条没人等的乘（老 bug 的根，现在标签能挡住，但仍然不该发）
            S_WM:    if (win_dig != 4'd0) begin
                         mul_sv = 1'b1; mul_a = acc;
                         mul_b  = tbl[win_dig];          // win_dig ≠ 0，不会越到 tbl[0]
                     end
            // 输出：x·z⁻¹、y·z⁻¹、再出 Montgomery 形式
            S_OUT1:  begin mul_sv = 1'b1; mul_a = r0x; mul_b = acc;  end
            S_OUT2:  begin mul_sv = 1'b1; mul_a = r0y; mul_b = acc;  end
            S_OUT3:  begin mul_sv = 1'b1; mul_a = ixm; mul_b = 256'd1; end
            S_OUT4:  begin mul_sv = 1'b1; mul_a = iym; mul_b = 256'd1; end
            default: ;
        endcase
    end

    // ---------------------------------------------------------------- 主状态机
    always_ff @(posedge clk) begin
        if (rst) begin
            st       <= S_IDLE;
            err_r    <= 8'd0;
            idx      <= 8'd0;
            k_sh     <= 256'd0;
            px_r     <= 256'd0;
            py_r     <= 256'd0;
            use_base_r <= 1'b0;
            out_x_r  <= 256'd0;
            out_y_r  <= 256'd0;
            ti       <= 4'd1;
            sqc      <= 2'd0;
            wi       <= 6'd0;
            mul_iss  <= {TAG_W{1'b0}};
            mul_res  <= {TAG_W{1'b0}};
            mul_exp  <= {TAG_W{1'b0}};
        end else begin
            // 模乘发射 / 回收计数（见“模乘结果标签”）。发射看组合的 mul_sv，正好是这一拍发出的那条
            if (mul_sv) begin
                mul_exp <= mul_iss;
                mul_iss <= mul_iss + 1'b1;
            end
            if (mul_mv)
                mul_res <= mul_res + 1'b1;
            case (st)
                S_IDLE: begin
                    if (start) begin
                        err_r      <= 8'd0;
                        use_base_r <= use_base;
                        px_r       <= use_base ? BASE_X : point_x;
                        py_r       <= use_base ? BASE_Y : point_y;
                        k_sh       <= scalar;
                        st         <= S_LOAD;
                    end
                end

                // ---- 标量装载后**再等一拍**才判断：k_sh 由上一拍的 start 写入，
                // 这一拍读它才是稳定的（同一拍既写又读在仿真 / 综合里语义不保证）
                S_LOAD: st <= S_CHK0;

                // ---- 输入合法性：k ∈ [1, n−1]、坐标 < p（用基点时坐标是常数，一定合法）
                S_CHK0: begin
                    if (k_sh == 256'd0 || k_sh >= ORDER)
                        st <= S_ERR;
                    else if (!use_base_r && (px_r >= MODULUS || py_r >= MODULUS))
                        st <= S_ERR;
                    else
                        st <= S_CONV1;
                end

                S_CONV1: st <= S_CONV1W;
                S_CONV1W: if (mul_hit) begin xm <= mul_r; st <= S_CONV2;  end
                S_CONV2: st <= S_CONV2W;
                S_CONV2W: if (mul_hit) begin ym <= mul_r; st <= S_OC1;    end

                // ---- 曲线检查（Montgomery 形式）
                S_OC1:  st <= S_OC1W;
                S_OC1W: if (mul_hit) begin sq_y  <= mul_r; st <= S_OC2; end
                S_OC2:  st <= S_OC2W;
                S_OC2W: if (mul_hit) begin sq_x  <= mul_r; st <= S_OC3; end
                S_OC3:  st <= S_OC3W;
                S_OC3W: if (mul_hit) begin cb_x3 <= mul_r; st <= S_OC4; end
                S_OC4:  st <= S_OC4W;
                S_OC4W: if (add_mv) begin oc_tmp <= add_r; st <= S_OC5; end
                S_OC5:  st <= S_OC5W;
                S_OC5W: if (add_mv) begin oc_tmp <= add_r; st <= S_OC6; end
                S_OC6:  st <= S_OC6W;
                S_OC6W: if (add_mv) begin oc_tmp <= add_r; st <= S_OC7; end
                S_OC7:  st <= S_OC7W;
                S_OC7W: if (add_mv) begin oc_tmp <= add_r; st <= S_OC8; end
                S_OC8:  st <= (oc_tmp == sq_y) ? S_LAD_INIT : S_ERR;

                // ---- ladder 初值：R0 = O = (0 : 1 : 0)，R1 = P = (xm : ym : 1)
                S_LAD_INIT: begin
                    r0x <= 256'd0;
                    r0y <= MONT_ONE;
                    r0z <= 256'd0;
                    r1x <= xm;
                    r1y <= ym;
                    r1z <= MONT_ONE;
                    idx <= 8'd255;
                    st  <= S_LAD_STEP;
                end

                S_LAD_STEP: st <= S_LAD_WAIT;

                // 本轮结束：最后一轮（idx = 0）把 r0 锁下来给求逆用；否则**同一拍已经重启了**
                // 下一轮（pa_start = lad_run），这里只推进标量和位下标，不占额外拍。
                S_LAD_WAIT: if (pa_done) begin
                    if (idx == 8'd0) begin
                        r0x <= lad_bit ? pa_x3 : pa_dx3;   // r0' = k_i ? (A+B) : 2A
                        r0y <= lad_bit ? pa_y3 : pa_dy3;
                        r0z <= lad_bit ? pa_z3 : pa_dz3;
                        st  <= S_INV1;
                    end else begin
                        k_sh <= {k_sh[254:0], 1'b0};
                        idx  <= idx - 8'd1;
                    end
                end

                // ---- 求逆 z^(p−2)：4 位定长窗口
                //   1) 建表 T[1..15]（14 笔）
                //   2) acc = T[最高窗口的 digit]（0 就是 1）
                //   3) 对 62..0 每个窗口：4 次平方 + 1 次乘 T[digit]（digit = 0 跳过）
                S_INV1: begin
                    if (r0z == 256'd0)                 // k ∈ [1,n−1] 且 P 在曲线上时不会出现
                        st <= S_ERR;
                    else begin
                        base   <= r0z;
                        tbl[1] <= r0z;
                        acc    <= r0z;                 // 建表期间用不到，防止 X 传播
                        ti     <= 4'd1;
                        st     <= S_TBL;
                    end
                end

                S_TBL:  st <= S_TBLW;
                S_TBLW: if (mul_hit) begin
                    tbl[ti + 4'd1] <= mul_r;
                    if (ti == 4'd14) begin
                        ti  <= 4'd1;
                        sqc <= 2'd0;
                        wi  <= 6'd62;
                        st  <= S_LOADT;      // 多等一拍：T[15] 这一拍才写进表，最高 digit = 15 时要到下一拍才读得到
                    end else begin
                        ti <= ti + 4'd1;
                        st <= S_TBL;
                    end
                end

                S_LOADT: begin
                    acc <= (INV_TOP_DIG == 4'd0) ? MONT_ONE : tbl[INV_TOP_DIG];
                    st  <= S_SQ;
                end

                S_SQ:  st <= S_SQW;
                S_SQW: if (mul_hit) begin
                    acc <= mul_r;
                    if (sqc == 2'd3) st <= S_WM;
                    else begin sqc <= sqc + 2'd1; st <= S_SQ; end
                end

                S_WM: if (win_dig == 4'd0) st <= S_NXW;
                      else st <= S_WMW;
                S_WMW: if (mul_hit) begin acc <= mul_r; st <= S_NXW; end

                S_NXW: begin
                    sqc <= 2'd0;
                    if (wi == 6'd0) st <= S_OUT1;
                    else begin wi <= wi - 6'd1; st <= S_SQ; end
                end

                // ---- 输出：归一化 + 出 Montgomery 形式
                S_OUT1:  st <= S_OUT1W;
                S_OUT1W: if (mul_hit) begin ixm <= mul_r; st <= S_OUT2; end
                S_OUT2:  st <= S_OUT2W;
                S_OUT2W: if (mul_hit) begin iym <= mul_r; st <= S_OUT3; end
                S_OUT3:  st <= S_OUT3W;
                S_OUT3W: if (mul_hit) begin out_x_r <= mul_r; st <= S_OUT4; end
                S_OUT4:  st <= S_OUT4W;
                S_OUT4W: if (mul_hit) begin out_y_r <= mul_r; st <= S_DONE; end

                S_ERR: begin
                    err_r <= E_INPUT;
                    st    <= S_DONE;
                end

                S_DONE: st <= S_IDLE;

                default: st <= S_IDLE;
            endcase
        end
    end

endmodule

`default_nettype wire
