// Copyright 2026 Silicon Compiler Authors. All Rights Reserved.
// SPDX-License-Identifier: Apache-2.0
//
// Licensed under the Apache License, Version 2.0 (the "License");
// you may not use this file except in compliance with the License.
// You may obtain a copy of the License at
//
//     http://www.apache.org/licenses/LICENSE-2.0
//
// Unless required by applicable law or agreed to in writing, software
// distributed under the License is distributed on an "AS IS" BASIS,
// WITHOUT WARRANTIES OR CONDITIONS OF ANY KIND, either express or implied.
// See the License for the specific language governing permissions and
// limitations under the License.

// Generic 64-bit DSP / ALU for Logic Synthesis, Depth Optimization & Verification
//
// 5-stage pipelined 64-bit DSP datapath featuring:
//   - Decoupled control: op[5:0], mode[3:0] = {simd_mode[1:0], use_acc_fb, is_signed}
//   - SIMD lane support: 64-bit scalar, 2x32-bit, 4x16-bit, 8x8-bit (carry-broken prefix adders)
//   - 4-operand carry-save accumulator & 72-bit internal guard-bit accumulator (single 80b adder)
//   - 3-stage pipelined Multiplier path (S1: pre-adder, S2: shared 17x17/16x16/8x8 partial products,
//     S3: reduction), MAC, Saturating MAC, Non-clobbering MADD, Pre-Adder FIR MAC, ACC_CLR, ACC_LOAD
//   - Single shared 64-bit SIMD logarithmic barrel shifter (SHL, SHR, ASHR, ROL, ROUND_SHR, SAT_SHL)
//   - Saturating Add/Sub/Abs/Neg, Sum-of-Absolute-Differences (SAD), LZC, Popcount, Bit-Reverse
//   - Pre-muxed bypass registers across Stages 3 & 4 to minimize flip-flop and mux area
//   - Pipeline flow control: clk_en, valid_in -> valid_out (5-cycle latency, 1-op/cycle throughput)

`timescale 1ns/1ps

module generic_64b_dsp (
    input  logic        clk,
    input  logic        rst_n,
    input  logic        clk_en,
    input  logic        valid_in,
    input  logic [5:0]  op,
    input  logic [3:0]  mode,       // [0]: is_signed, [1]: use_acc_fb, [3:2]: simd_mode (00=64b, 01=2x32b, 10=4x16b, 11=8x8b)
    input  logic [63:0] src_a,
    input  logic [63:0] src_b,
    input  logic [63:0] src_c,
    input  logic [63:0] src_acc,
    output logic [63:0] result,
    output logic [7:0]  status_flags,
    output logic        valid_out
);

  // =========================================================================
  // Opcodes
  // =========================================================================
  localparam logic [5:0] OP_PASS_A       = 6'd0;
  localparam logic [5:0] OP_AND          = 6'd1;
  localparam logic [5:0] OP_OR           = 6'd2;
  localparam logic [5:0] OP_XOR          = 6'd3;
  localparam logic [5:0] OP_NAND         = 6'd4;
  localparam logic [5:0] OP_ADD          = 6'd5;
  localparam logic [5:0] OP_ADD_SAT      = 6'd6;
  localparam logic [5:0] OP_CSA          = 6'd7;
  localparam logic [5:0] OP_SHIFT        = 6'd8;
  localparam logic [5:0] OP_LZC          = 6'd9;
  localparam logic [5:0] OP_POPCNT       = 6'd10;
  localparam logic [5:0] OP_NORM         = 6'd11;
  localparam logic [5:0] OP_CMP_LTU      = 6'd12;
  localparam logic [5:0] OP_CMP_LTS      = 6'd13;
  localparam logic [5:0] OP_CMP_EQ       = 6'd14;
  localparam logic [5:0] OP_MAX          = 6'd15;
  localparam logic [5:0] OP_MIN          = 6'd16;
  localparam logic [5:0] OP_CSA_XOR_SH   = 6'd17;
  localparam logic [5:0] OP_SAT_PLUS_POP = 6'd18;
  localparam logic [5:0] OP_NORM_XOR_CSA = 6'd19;
  localparam logic [5:0] OP_SUB          = 6'd20;
  localparam logic [5:0] OP_SUB_SAT      = 6'd21;
  localparam logic [5:0] OP_MUL          = 6'd22;
  localparam logic [5:0] OP_MAC          = 6'd23;
  localparam logic [5:0] OP_MAC_SAT      = 6'd24;
  localparam logic [5:0] OP_PRE_ADD_MAC  = 6'd25;
  localparam logic [5:0] OP_ABS          = 6'd26;
  localparam logic [5:0] OP_NEG          = 6'd27;
  localparam logic [5:0] OP_SAD          = 6'd28;
  localparam logic [5:0] OP_ROUND_SHR    = 6'd29;
  localparam logic [5:0] OP_SAT_SHL      = 6'd30;
  localparam logic [5:0] OP_BITREV       = 6'd31;
  localparam logic [5:0] OP_MADD         = 6'd32;
  localparam logic [5:0] OP_ACC_CLR      = 6'd33;
  localparam logic [5:0] OP_ACC_LOAD     = 6'd34;

  // =========================================================================
  // Stage 1 Registers (Input Capture)
  // =========================================================================
  logic        s1_valid;
  logic [5:0]  s1_op;
  logic [3:0]  s1_mode;
  logic [63:0] s1_a, s1_b, s1_c, s1_acc;

  always_ff @(posedge clk) begin
    if (!rst_n) begin
      s1_valid <= 1'b0;
      s1_op    <= '0;
      s1_mode  <= '0;
      s1_a     <= '0;
      s1_b     <= '0;
      s1_c     <= '0;
      s1_acc   <= '0;
    end else if (clk_en) begin
      s1_valid <= valid_in;
      s1_op    <= op;
      s1_mode  <= mode;
      s1_a     <= src_a;
      s1_b     <= src_b;
      s1_c     <= src_c;
      s1_acc   <= src_acc;
    end
  end

  wire       s1_is_signed = s1_mode[0];
  wire [1:0] s1_simd_mode = s1_mode[3:2];
  wire       s1_is_sub    = (s1_op == OP_SUB) || (s1_op == OP_SUB_SAT);

  // =========================================================================
  // Stage 1 Combinational: Pre-Adder, SIMD Adder, Shared 64b SIMD Shifter,
  //                        CSA Stage 1, ALU/Bit-Manip, SAD
  // =========================================================================

  // Pre-adder for symmetric FIR MAC: (A + C)
  logic [63:0] s1_pre_add_a;
  assign s1_pre_add_a = (s1_op == OP_PRE_ADD_MAC) ? (s1_a + s1_c) : s1_a;

  // Fast Behavioral SIMD Adder/Subtractor using spacer-bit carry-breaking
  logic [63:0] s1_b_eff;
  logic [71:0] s1_ext_a, s1_ext_b, s1_ext_sum;
  logic [63:0] s1_add_sum;
  logic [7:0]  s1_lane_cout, s1_lane_ovf;

  assign s1_b_eff = s1_is_sub ? ~s1_b : s1_b;

  genvar i;
  generate
    for (i = 0; i < 8; i = i + 1) begin : gen_s1_pack
      assign s1_ext_a[i*9 +: 8] = s1_a[i*8 +: 8];
      assign s1_ext_b[i*9 +: 8] = s1_b_eff[i*8 +: 8];

      if (i == 7) begin : gen_sp7
        assign s1_ext_a[71] = 1'b0;
        assign s1_ext_b[71] = 1'b0;
      end else if ((i % 4) == 3) begin : gen_sp32
        wire brk = (s1_simd_mode != 2'b00);
        assign s1_ext_a[i*9 + 8] = brk ? s1_is_sub : 1'b1;
        assign s1_ext_b[i*9 + 8] = brk ? s1_is_sub : 1'b0;
      end else if ((i % 2) == 1) begin : gen_sp16
        wire brk = (s1_simd_mode[1] == 1'b1);
        assign s1_ext_a[i*9 + 8] = brk ? s1_is_sub : 1'b1;
        assign s1_ext_b[i*9 + 8] = brk ? s1_is_sub : 1'b0;
      end else begin : gen_sp8
        wire brk = (s1_simd_mode == 2'b11);
        assign s1_ext_a[i*9 + 8] = brk ? s1_is_sub : 1'b1;
        assign s1_ext_b[i*9 + 8] = brk ? s1_is_sub : 1'b0;
      end
    end
  endgenerate

  assign s1_ext_sum = s1_ext_a + s1_ext_b + {71'd0, s1_is_sub};

  generate
    for (i = 0; i < 8; i = i + 1) begin : gen_s1_unpack
      wire [7:0] sum_b = s1_ext_sum[i*9 +: 8];
      wire       cout_b;
      assign s1_add_sum[i*8 +: 8] = sum_b;
      if (i == 7) begin : gen_co7
        assign cout_b = s1_ext_sum[71];
      end else begin : gen_co
        assign cout_b = s1_ext_sum[i*9 + 8] ^ s1_ext_a[i*9 + 8] ^ s1_ext_b[i*9 + 8];
      end
      assign s1_lane_cout[i] = cout_b;
      assign s1_lane_ovf[i]  = (s1_a[i*8 + 7] == s1_b_eff[i*8 + 7]) && (sum_b[7] != s1_a[i*8 + 7]);
    end
  endgenerate

  // 3:2 Carry-Save Stage 1: (A + B + C)
  logic [63:0] s1_csa_sum, s1_csa_carry;
  assign s1_csa_carry[0] = 1'b0;
  generate
    for (i = 0; i < 64; i = i + 1) begin : gen_csa_s1
      assign s1_csa_sum[i] = s1_a[i] ^ s1_b[i] ^ s1_c[i];
      if (i < 63) begin : gen_csa_c
        assign s1_csa_carry[i+1] = (s1_a[i] & s1_b[i]) | (s1_b[i] & s1_c[i]) | (s1_a[i] & s1_c[i]);
      end
    end
  endgenerate

  // =========================================================================
  // Single Shared 64-bit SIMD Logarithmic Barrel Shifter
  //   Handles OP_SHIFT (SHL/LSHR/ASHR/ROL), OP_ROUND_SHR, OP_SAT_SHL
  // =========================================================================
  logic [5:0]  s1_sh_amt, s1_shr_amt;
  logic        s1_sh_is_left, s1_sh_is_rot, s1_sh_is_arith, s1_sh_is_round, s1_sh_is_sat_l;
  logic [63:0] s1_shl_v, s1_shr_v, s1_sh_res;

  assign s1_sh_is_round = (s1_op == OP_ROUND_SHR);
  assign s1_sh_is_sat_l = (s1_op == OP_SAT_SHL);
  assign s1_sh_is_left  = s1_sh_is_sat_l || ((s1_op == OP_SHIFT) && (s1_c[1:0] == 2'b00));
  assign s1_sh_is_rot   = (s1_op == OP_SHIFT) && (s1_c[1:0] == 2'b11);
  assign s1_sh_is_arith = (s1_op == OP_SHIFT) ? ((s1_c[1:0] == 2'b10) || (s1_c[1:0] == 2'b01 && s1_is_signed))
                                              : s1_is_signed;

  // Effective shift amount masked to active lane width
  always_comb begin
    case (s1_simd_mode)
      2'b00: s1_sh_amt = s1_b[5:0];
      2'b01: s1_sh_amt = {1'b0, s1_b[4:0]};
      2'b10: s1_sh_amt = {2'b0, s1_b[3:0]};
      2'b11: s1_sh_amt = {3'b0, s1_b[2:0]};
    endcase

    if (s1_sh_is_rot && (s1_sh_amt != 6'd0)) begin
      case (s1_simd_mode)
        2'b00: s1_shr_amt = 6'd0 - s1_sh_amt;                  // 64 - sh
        2'b01: s1_shr_amt = {1'b0, 5'd0 - s1_sh_amt[4:0]};     // 32 - sh
        2'b10: s1_shr_amt = {2'b0, 4'd0 - s1_sh_amt[3:0]};     // 16 - sh
        2'b11: s1_shr_amt = {3'b0, 3'd0 - s1_sh_amt[2:0]};     // 8 - sh
      endcase
    end else begin
      s1_shr_amt = s1_sh_amt;
    end
  end

  // Shared 6-stage SIMD Left Shifter (s1_shl_v)
  logic [63:0] shl_s0, shl_s1, shl_s2, shl_s3, shl_s4;
  always_comb begin
    // Stage 0 (by 1)
    for (int b = 0; b < 64; b = b + 1) begin
      logic brk;
      brk = ((b % 8) == 0 && s1_simd_mode == 2'b11) ||
            ((b % 16) == 0 && s1_simd_mode == 2'b10) ||
            ((b % 32) == 0 && s1_simd_mode == 2'b01) ||
            (b == 0);
      shl_s0[b] = s1_sh_amt[0] ? (brk ? 1'b0 : s1_a[b-1]) : s1_a[b];
    end
    // Stage 1 (by 2)
    for (int b = 0; b < 64; b = b + 1) begin
      logic brk;
      brk = ((b % 8) < 2 && s1_simd_mode == 2'b11) ||
            ((b % 16) < 2 && s1_simd_mode == 2'b10) ||
            ((b % 32) < 2 && s1_simd_mode == 2'b01) ||
            (b < 2);
      shl_s1[b] = s1_sh_amt[1] ? (brk ? 1'b0 : shl_s0[b-2]) : shl_s0[b];
    end
    // Stage 2 (by 4)
    for (int b = 0; b < 64; b = b + 1) begin
      logic brk;
      brk = ((b % 8) < 4 && s1_simd_mode == 2'b11) ||
            ((b % 16) < 4 && s1_simd_mode == 2'b10) ||
            ((b % 32) < 4 && s1_simd_mode == 2'b01) ||
            (b < 4);
      shl_s2[b] = s1_sh_amt[2] ? (brk ? 1'b0 : shl_s1[b-4]) : shl_s1[b];
    end
    // Stage 3 (by 8)
    for (int b = 0; b < 64; b = b + 1) begin
      logic brk;
      brk = ((b % 16) < 8 && s1_simd_mode == 2'b10) ||
            ((b % 32) < 8 && s1_simd_mode == 2'b01) ||
            (b < 8);
      shl_s3[b] = s1_sh_amt[3] ? (brk ? 1'b0 : shl_s2[b-8]) : shl_s2[b];
    end
    // Stage 4 (by 16)
    for (int b = 0; b < 64; b = b + 1) begin
      logic brk;
      brk = ((b % 32) < 16 && s1_simd_mode == 2'b01) || (b < 16);
      shl_s4[b] = s1_sh_amt[4] ? (brk ? 1'b0 : shl_s3[b-16]) : shl_s3[b];
    end
    // Stage 5 (by 32)
    for (int b = 0; b < 64; b = b + 1) begin
      s1_shl_v[b] = s1_sh_amt[5] ? ((b < 32) ? 1'b0 : shl_s4[b-32]) : shl_s4[b];
    end
  end

  // Shared 6-stage SIMD Right Shifter (s1_shr_v, also serves rotate's right-half)
  logic [63:0] shr_s0, shr_s1, shr_s2, shr_s3, shr_s4;
  logic [63:0] shr_fill;
  always_comb begin
    for (int b = 0; b < 64; b = b + 1) begin
      logic sbit;
      case (s1_simd_mode)
        2'b00: sbit = s1_a[63];
        2'b01: sbit = s1_a[(b/32)*32 + 31];
        2'b10: sbit = s1_a[(b/16)*16 + 15];
        2'b11: sbit = s1_a[(b/8)*8 + 7];
      endcase
      shr_fill[b] = (!s1_sh_is_rot && s1_sh_is_arith) ? sbit : 1'b0;
    end
    // Stage 0 (by 1)
    for (int b = 0; b < 64; b = b + 1) begin
      logic brk;
      brk = ((b % 8) == 7 && s1_simd_mode == 2'b11) ||
            ((b % 16) == 15 && s1_simd_mode == 2'b10) ||
            ((b % 32) == 31 && s1_simd_mode == 2'b01) ||
            (b == 63);
      shr_s0[b] = s1_shr_amt[0] ? (brk ? shr_fill[b] : s1_a[b+1]) : s1_a[b];
    end
    // Stage 1 (by 2)
    for (int b = 0; b < 64; b = b + 1) begin
      logic brk;
      brk = ((b % 8) >= 6 && s1_simd_mode == 2'b11) ||
            ((b % 16) >= 14 && s1_simd_mode == 2'b10) ||
            ((b % 32) >= 30 && s1_simd_mode == 2'b01) ||
            (b >= 62);
      shr_s1[b] = s1_shr_amt[1] ? (brk ? shr_fill[b] : shr_s0[b+2]) : shr_s0[b];
    end
    // Stage 2 (by 4)
    for (int b = 0; b < 64; b = b + 1) begin
      logic brk;
      brk = ((b % 8) >= 4 && s1_simd_mode == 2'b11) ||
            ((b % 16) >= 12 && s1_simd_mode == 2'b10) ||
            ((b % 32) >= 28 && s1_simd_mode == 2'b01) ||
            (b >= 60);
      shr_s2[b] = s1_shr_amt[2] ? (brk ? shr_fill[b] : shr_s1[b+4]) : shr_s1[b];
    end
    // Stage 3 (by 8)
    for (int b = 0; b < 64; b = b + 1) begin
      logic brk;
      brk = ((b % 16) >= 8 && s1_simd_mode == 2'b10) ||
            ((b % 32) >= 24 && s1_simd_mode == 2'b01) ||
            (b >= 56);
      shr_s3[b] = s1_shr_amt[3] ? (brk ? shr_fill[b] : shr_s2[b+8]) : shr_s2[b];
    end
    // Stage 4 (by 16)
    for (int b = 0; b < 64; b = b + 1) begin
      logic brk;
      brk = ((b % 32) >= 16 && s1_simd_mode == 2'b01) || (b >= 48);
      shr_s4[b] = s1_shr_amt[4] ? (brk ? shr_fill[b] : shr_s3[b+16]) : shr_s3[b];
    end
    // Stage 5 (by 32)
    for (int b = 0; b < 64; b = b + 1) begin
      s1_shr_v[b] = s1_shr_amt[5] ? ((b >= 32) ? shr_fill[b] : shr_s4[b+32]) : shr_s4[b];
    end
  end

  // Convergent Rounding & Saturating Shift-Left Post-Processing on Shared Shifter
  logic [63:0] s1_rshr_64, s1_rshr_32, s1_rshr_16, s1_rshr_8, s1_rshr_out;
  logic [63:0] s1_sshl_64, s1_sshl_32, s1_sshl_16, s1_sshl_8, s1_sshl_out;
  logic [63:0] s1_round_half, s1_round_rem;

  assign s1_round_half = (s1_sh_amt == 6'd0) ? 64'd0 : (64'd1 << (s1_sh_amt - 6'd1));
  assign s1_round_rem  = (s1_sh_amt == 6'd0) ? 64'd0 : (s1_a & ((64'd1 << s1_sh_amt) - 64'd1));

  always_comb begin
    logic rup;
    rup        = (s1_sh_amt != 6'd0) && ((s1_round_rem > s1_round_half) || ((s1_round_rem == s1_round_half) && s1_shr_v[0]));
    s1_rshr_64 = s1_shr_v + {63'd0, rup};
  end

  always_comb begin
    logic [63:0] u_mask, s_mask;
    logic        ovf;
    u_mask = ~(64'hFFFF_FFFF_FFFF_FFFF >> s1_sh_amt);
    s_mask = ~(64'h7FFF_FFFF_FFFF_FFFF >> s1_sh_amt);
    ovf    = s1_is_signed ? (|((s1_a ^ {64{s1_a[63]}}) & s_mask)) : (|(s1_a & u_mask));
    if (ovf)
      s1_sshl_64 = s1_is_signed ? (s1_a[63] ? 64'h8000_0000_0000_0000 : 64'h7FFF_FFFF_FFFF_FFFF) : 64'hFFFF_FFFF_FFFF_FFFF;
    else
      s1_sshl_64 = s1_shl_v;
  end

  generate
    for (i = 0; i < 2; i = i + 1) begin : gen_post_sh32
      wire [31:0] lv  = s1_a[i*32 +: 32];
      wire [31:0] shv = s1_shr_v[i*32 +: 32];
      wire [31:0] slv = s1_shl_v[i*32 +: 32];
      always_comb begin
        logic [31:0] lrem, lhalf, u_mask, s_mask;
        logic        rup, ovf;
        lrem  = lv & ((32'd1 << s1_sh_amt[4:0]) - 32'd1);
        lhalf = (s1_sh_amt[4:0] == 5'd0) ? 32'd0 : (32'd1 << (s1_sh_amt[4:0] - 5'd1));
        rup   = (s1_sh_amt[4:0] != 5'd0) && ((lrem > lhalf) || ((lrem == lhalf) && shv[0]));
        s1_rshr_32[i*32 +: 32] = shv + {31'd0, rup};

        u_mask = ~(32'hFFFF_FFFF >> s1_sh_amt[4:0]);
        s_mask = ~(32'h7FFF_FFFF >> s1_sh_amt[4:0]);
        ovf    = s1_is_signed ? (|((lv ^ {32{lv[31]}}) & s_mask)) : (|(lv & u_mask));
        if (ovf)
          s1_sshl_32[i*32 +: 32] = s1_is_signed ? (lv[31] ? 32'h8000_0000 : 32'h7FFF_FFFF) : 32'hFFFF_FFFF;
        else
          s1_sshl_32[i*32 +: 32] = slv;
      end
    end
    for (i = 0; i < 4; i = i + 1) begin : gen_post_sh16
      wire [15:0] lv  = s1_a[i*16 +: 16];
      wire [15:0] shv = s1_shr_v[i*16 +: 16];
      wire [15:0] slv = s1_shl_v[i*16 +: 16];
      always_comb begin
        logic [15:0] lrem, lhalf, u_mask, s_mask;
        logic        rup, ovf;
        lrem  = lv & ((16'd1 << s1_sh_amt[3:0]) - 16'd1);
        lhalf = (s1_sh_amt[3:0] == 4'd0) ? 16'd0 : (16'd1 << (s1_sh_amt[3:0] - 4'd1));
        rup   = (s1_sh_amt[3:0] != 4'd0) && ((lrem > lhalf) || ((lrem == lhalf) && shv[0]));
        s1_rshr_16[i*16 +: 16] = shv + {15'd0, rup};

        u_mask = ~(16'hFFFF >> s1_sh_amt[3:0]);
        s_mask = ~(16'h7FFF >> s1_sh_amt[3:0]);
        ovf    = s1_is_signed ? (|((lv ^ {16{lv[15]}}) & s_mask)) : (|(lv & u_mask));
        if (ovf)
          s1_sshl_16[i*16 +: 16] = s1_is_signed ? (lv[15] ? 16'h8000 : 16'h7FFF) : 16'hFFFF;
        else
          s1_sshl_16[i*16 +: 16] = slv;
      end
    end
    for (i = 0; i < 8; i = i + 1) begin : gen_post_sh8
      wire [7:0] lv  = s1_a[i*8 +: 8];
      wire [7:0] shv = s1_shr_v[i*8 +: 8];
      wire [7:0] slv = s1_shl_v[i*8 +: 8];
      always_comb begin
        logic [7:0] lrem, lhalf, u_mask, s_mask;
        logic       rup, ovf;
        lrem  = lv & ((8'd1 << s1_sh_amt[2:0]) - 8'd1);
        lhalf = (s1_sh_amt[2:0] == 3'd0) ? 8'd0 : (8'd1 << (s1_sh_amt[2:0] - 3'd1));
        rup   = (s1_sh_amt[2:0] != 3'd0) && ((lrem > lhalf) || ((lrem == lhalf) && shv[0]));
        s1_rshr_8[i*8 +: 8] = shv + {7'd0, rup};

        u_mask = ~(8'hFF >> s1_sh_amt[2:0]);
        s_mask = ~(8'h7F >> s1_sh_amt[2:0]);
        ovf    = s1_is_signed ? (|((lv ^ {8{lv[7]}}) & s_mask)) : (|(lv & u_mask));
        if (ovf)
          s1_sshl_8[i*8 +: 8] = s1_is_signed ? (lv[7] ? 8'h80 : 8'h7F) : 8'hFF;
        else
          s1_sshl_8[i*8 +: 8] = slv;
      end
    end
  endgenerate

  always_comb begin
    case (s1_simd_mode)
      2'b00: begin s1_rshr_out = s1_rshr_64; s1_sshl_out = s1_sshl_64; end
      2'b01: begin s1_rshr_out = s1_rshr_32; s1_sshl_out = s1_sshl_32; end
      2'b10: begin s1_rshr_out = s1_rshr_16; s1_sshl_out = s1_sshl_16; end
      2'b11: begin s1_rshr_out = s1_rshr_8;  s1_sshl_out = s1_sshl_8;  end
    endcase

    if (s1_sh_is_rot)        s1_sh_res = (s1_sh_amt == 6'd0) ? s1_a : (s1_shl_v | s1_shr_v);
    else if (s1_sh_is_sat_l) s1_sh_res = s1_sshl_out;
    else if (s1_sh_is_left)  s1_sh_res = s1_shl_v;
    else if (s1_sh_is_round) s1_sh_res = s1_rshr_out;
    else                     s1_sh_res = s1_shr_v;
  end

  // Population Count
  logic [6:0] s1_pop_count;
  always_comb begin
    s1_pop_count = '0;
    for (int p = 0; p < 64; p = p + 1) begin
      s1_pop_count = s1_pop_count + {6'd0, s1_a[p]};
    end
  end

  // 64-bit Bit-Reversal
  logic [63:0] s1_bitrev;
  generate
    for (i = 0; i < 64; i = i + 1) begin : gen_bitrev
      assign s1_bitrev[i] = s1_a[63 - i];
    end
  endgenerate

  // Saturating ABS & NEG
  logic [63:0] s1_abs_64, s1_abs_32, s1_abs_16, s1_abs_8, s1_abs_res;
  logic [63:0] s1_neg_64, s1_neg_32, s1_neg_16, s1_neg_8, s1_neg_res;

  assign s1_abs_64 = (s1_is_signed && s1_a[63])
                     ? ((s1_a == 64'h8000_0000_0000_0000) ? 64'h7FFF_FFFF_FFFF_FFFF : (~s1_a + 64'd1))
                     : s1_a;
  assign s1_neg_64 = (s1_is_signed && s1_a == 64'h8000_0000_0000_0000)
                     ? 64'h7FFF_FFFF_FFFF_FFFF
                     : (~s1_a + 64'd1);

  generate
    for (i = 0; i < 2; i = i + 1) begin : gen_absneg32
      wire [31:0] lv = s1_a[i*32 +: 32];
      assign s1_abs_32[i*32 +: 32] = (s1_is_signed && lv[31]) ? ((lv == 32'h8000_0000) ? 32'h7FFF_FFFF : (~lv + 32'd1)) : lv;
      assign s1_neg_32[i*32 +: 32] = (s1_is_signed && lv == 32'h8000_0000) ? 32'h7FFF_FFFF : (~lv + 32'd1);
    end
    for (i = 0; i < 4; i = i + 1) begin : gen_absneg16
      wire [15:0] lv = s1_a[i*16 +: 16];
      assign s1_abs_16[i*16 +: 16] = (s1_is_signed && lv[15]) ? ((lv == 16'h8000) ? 16'h7FFF : (~lv + 16'd1)) : lv;
      assign s1_neg_16[i*16 +: 16] = (s1_is_signed && lv == 16'h8000) ? 16'h7FFF : (~lv + 16'd1);
    end
    for (i = 0; i < 8; i = i + 1) begin : gen_absneg8
      wire [7:0] lv = s1_a[i*8 +: 8];
      assign s1_abs_8[i*8 +: 8] = (s1_is_signed && lv[7]) ? ((lv == 8'h80) ? 8'h7F : (~lv + 8'd1)) : lv;
      assign s1_neg_8[i*8 +: 8] = (s1_is_signed && lv == 8'h80) ? 8'h7F : (~lv + 8'd1);
    end
  endgenerate

  always_comb begin
    case (s1_simd_mode)
      2'b00: begin s1_abs_res = s1_abs_64; s1_neg_res = s1_neg_64; end
      2'b01: begin s1_abs_res = s1_abs_32; s1_neg_res = s1_neg_32; end
      2'b10: begin s1_abs_res = s1_abs_16; s1_neg_res = s1_neg_16; end
      2'b11: begin s1_abs_res = s1_abs_8;  s1_neg_res = s1_neg_8;  end
    endcase
  end

  // Sum of Absolute Differences (SAD)
  logic [63:0] s1_sad_64;
  logic [31:0] s1_sad_32 [0:1];
  logic [15:0] s1_sad_16 [0:3];
  logic [7:0]  s1_sad_8  [0:7];
  logic [63:0] s1_sad_sum;

  assign s1_sad_64 = (s1_a >= s1_b) ? (s1_a - s1_b) : (s1_b - s1_a);
  generate
    for (i = 0; i < 2; i = i + 1) begin : gen_sad32
      wire [31:0] la = s1_a[i*32 +: 32];
      wire [31:0] lb = s1_b[i*32 +: 32];
      assign s1_sad_32[i] = (la >= lb) ? (la - lb) : (lb - la);
    end
    for (i = 0; i < 4; i = i + 1) begin : gen_sad16
      wire [15:0] la = s1_a[i*16 +: 16];
      wire [15:0] lb = s1_b[i*16 +: 16];
      assign s1_sad_16[i] = (la >= lb) ? (la - lb) : (lb - la);
    end
    for (i = 0; i < 8; i = i + 1) begin : gen_sad8
      wire [7:0] la = s1_a[i*8 +: 8];
      wire [7:0] lb = s1_b[i*8 +: 8];
      assign s1_sad_8[i] = (la >= lb) ? (la - lb) : (lb - la);
    end
  endgenerate

  always_comb begin
    case (s1_simd_mode)
      2'b00: s1_sad_sum = s1_sad_64;
      2'b01: s1_sad_sum = {32'd0, s1_sad_32[0]} + {32'd0, s1_sad_32[1]};
      2'b10: s1_sad_sum = {48'd0, s1_sad_16[0]} + {48'd0, s1_sad_16[1]} +
                          {48'd0, s1_sad_16[2]} + {48'd0, s1_sad_16[3]};
      2'b11: s1_sad_sum = {56'd0, s1_sad_8[0]} + {56'd0, s1_sad_8[1]} +
                          {56'd0, s1_sad_8[2]} + {56'd0, s1_sad_8[3]} +
                          {56'd0, s1_sad_8[4]} + {56'd0, s1_sad_8[5]} +
                          {56'd0, s1_sad_8[6]} + {56'd0, s1_sad_8[7]};
    endcase
  end

  // Stage 1 Combined Bypass Mux (merges ALU, Compare, Bit-Manip, and Shifter!)
  logic [63:0] s1_bypass_res;
  always_comb begin
    case (s1_op)
      OP_PASS_A:     s1_bypass_res = s1_a;
      OP_AND:        s1_bypass_res = s1_a & s1_b;
      OP_OR:         s1_bypass_res = s1_a | s1_b;
      OP_XOR:        s1_bypass_res = s1_a ^ s1_b;
      OP_NAND:       s1_bypass_res = ~(s1_a & s1_b);
      OP_POPCNT:     s1_bypass_res = {57'd0, s1_pop_count};
      OP_CMP_LTU:    s1_bypass_res = (s1_a < s1_b) ? 64'd1 : 64'd0;
      OP_CMP_LTS:    s1_bypass_res = ($signed(s1_a) < $signed(s1_b)) ? 64'd1 : 64'd0;
      OP_CMP_EQ:     s1_bypass_res = (s1_a == s1_b) ? 64'd1 : 64'd0;
      OP_MAX:        s1_bypass_res = (s1_is_signed ? ($signed(s1_a) > $signed(s1_b)) : (s1_a > s1_b)) ? s1_a : s1_b;
      OP_MIN:        s1_bypass_res = (s1_is_signed ? ($signed(s1_a) < $signed(s1_b)) : (s1_a < s1_b)) ? s1_a : s1_b;
      OP_ABS:        s1_bypass_res = s1_abs_res;
      OP_NEG:        s1_bypass_res = s1_neg_res;
      OP_BITREV:     s1_bypass_res = s1_bitrev;
      OP_SHIFT,
      OP_ROUND_SHR,
      OP_SAT_SHL,
      OP_CSA_XOR_SH: s1_bypass_res = s1_sh_res;
      default:       s1_bypass_res = s1_a;
    endcase
  end

  // =========================================================================
  // Stage 2 Registers (Post-Pre-Adder / Pre-Multiplier Boundary)
  // =========================================================================
  logic        s2_valid;
  logic [5:0]  s2_op;
  logic [3:0]  s2_mode;
  logic [63:0] s2_mul_a, s2_mul_b;
  logic [63:0] s2_acc, s2_bypass_res, s2_add_sum, s2_sad_sum;
  logic [63:0] s2_csa_sum, s2_csa_carry;
  logic [7:0]  s2_lane_cout, s2_lane_ovf;
  logic [6:0]  s2_pop_count;

  always_ff @(posedge clk) begin
    if (!rst_n) begin
      s2_valid      <= 1'b0;
      s2_op         <= '0;
      s2_mode       <= '0;
      s2_mul_a      <= '0;
      s2_mul_b      <= '0;
      s2_acc        <= '0;
      s2_bypass_res <= '0;
      s2_add_sum    <= '0;
      s2_sad_sum    <= '0;
      s2_csa_sum    <= '0;
      s2_csa_carry  <= '0;
      s2_lane_cout  <= '0;
      s2_lane_ovf   <= '0;
      s2_pop_count  <= '0;
    end else if (clk_en) begin
      s2_valid      <= s1_valid;
      s2_op         <= s1_op;
      s2_mode       <= s1_mode;
      s2_mul_a      <= s1_pre_add_a;
      s2_mul_b      <= s1_b;
      s2_acc        <= (s1_op == OP_MADD) ? s1_c : s1_acc;
      s2_bypass_res <= s1_bypass_res;
      s2_add_sum    <= s1_add_sum;
      s2_sad_sum    <= s1_sad_sum;
      s2_csa_sum    <= s1_csa_sum;
      s2_csa_carry  <= s1_csa_carry;
      s2_lane_cout  <= s1_lane_cout;
      s2_lane_ovf   <= s1_lane_ovf;
      s2_pop_count  <= s1_pop_count;
    end
  end

  wire s2_is_signed = s2_mode[0];

  // =========================================================================
  // Stage 2 Combinational: 17x17 / 16x16 / Shared 8x8 Partial Products & LZC
  // =========================================================================
  logic signed [16:0] s2_ma_lo, s2_ma_hi, s2_mb_lo, s2_mb_hi;
  logic signed [33:0] s2_p_ll, s2_p_lh, s2_p_hl, s2_p_hh;
  logic [31:0]        s2_p32h_ll;
  logic [15:0]        s2_p32h_lh, s2_p32h_hl, s2_mul16_hi3;
  logic [31:0]        s2_mul8_odd; // Only odd 8x8 lanes (1,3,5,7); even lanes (0,2,4,6) reuse 16x16!

  assign s2_ma_lo = $signed({1'b0, s2_mul_a[15:0]});
  assign s2_mb_lo = $signed({1'b0, s2_mul_b[15:0]});
  assign s2_ma_hi = $signed({(s2_is_signed ? s2_mul_a[31] : 1'b0), s2_mul_a[31:16]});
  assign s2_mb_hi = $signed({(s2_is_signed ? s2_mul_b[31] : 1'b0), s2_mul_b[31:16]});

  assign s2_p_ll = s2_ma_lo * s2_mb_lo;
  assign s2_p_lh = s2_ma_lo * s2_mb_hi;
  assign s2_p_hl = s2_ma_hi * s2_mb_lo;
  assign s2_p_hh = s2_ma_hi * s2_mb_hi;

  assign s2_p32h_ll   = {16'd0, s2_mul_a[47:32]} * {16'd0, s2_mul_b[47:32]};
  assign s2_p32h_lh   = s2_mul_a[47:32] * s2_mul_b[63:48];
  assign s2_p32h_hl   = s2_mul_a[63:48] * s2_mul_b[47:32];
  assign s2_mul16_hi3 = s2_mul_a[63:48] * s2_mul_b[63:48];

  generate
    for (i = 0; i < 4; i = i + 1) begin : gen_mul8_odd
      assign s2_mul8_odd[i*8 +: 8] = s2_mul_a[(i*2 + 1)*8 +: 8] * s2_mul_b[(i*2 + 1)*8 +: 8];
    end
  endgenerate

  // Leading Zero Counter & Pre-muxed Stage 2 Bypass Result
  logic [6:0]  s2_lead_zeros;
  logic [63:0] s2_norm_val;
  logic [63:0] s2_next_bypass;

  always_comb begin
    s2_lead_zeros = 7'd64;
    for (int k = 0; k < 64; k = k + 1) begin
      if (s2_add_sum[k]) begin
        s2_lead_zeros = 7'd63 - k[6:0];
      end
    end
    s2_norm_val = s2_add_sum << s2_lead_zeros[5:0];

    case (s2_op)
      OP_LZC:          s2_next_bypass = {57'd0, s2_lead_zeros};
      OP_NORM,
      OP_NORM_XOR_CSA: s2_next_bypass = s2_norm_val;
      OP_ADD,
      OP_SUB:          s2_next_bypass = s2_add_sum;
      default:         s2_next_bypass = s2_bypass_res;
    endcase
  end

  // =========================================================================
  // Stage 3 Registers (Between Partial Products & Multiplier Reduction)
  // =========================================================================
  logic               s3_valid;
  logic [5:0]         s3_op;
  logic [3:0]         s3_mode;
  logic [63:0]        s3_acc, s3_bypass_res, s3_add_sum, s3_sad_sum;
  logic [63:0]        s3_csa_sum, s3_csa_carry;
  logic [7:0]         s3_lane_cout, s3_lane_ovf;
  logic [6:0]         s3_pop_count;
  logic               s3_lzc_ge32;
  logic signed [33:0] s3_p_ll, s3_p_lh, s3_p_hl, s3_p_hh;
  logic [31:0]        s3_p32h_ll, s3_mul8_odd;
  logic [15:0]        s3_p32h_lh, s3_p32h_hl, s3_mul16_hi3;

  always_ff @(posedge clk) begin
    if (!rst_n) begin
      s3_valid      <= 1'b0;
      s3_op         <= '0;
      s3_mode       <= '0;
      s3_acc        <= '0;
      s3_bypass_res <= '0;
      s3_add_sum    <= '0;
      s3_sad_sum    <= '0;
      s3_csa_sum    <= '0;
      s3_csa_carry  <= '0;
      s3_lane_cout  <= '0;
      s3_lane_ovf   <= '0;
      s3_pop_count  <= '0;
      s3_lzc_ge32   <= 1'b0;
      s3_p_ll       <= '0;
      s3_p_lh       <= '0;
      s3_p_hl       <= '0;
      s3_p_hh       <= '0;
      s3_p32h_ll    <= '0;
      s3_p32h_lh    <= '0;
      s3_p32h_hl    <= '0;
      s3_mul16_hi3  <= '0;
      s3_mul8_odd   <= '0;
    end else if (clk_en) begin
      s3_valid      <= s2_valid;
      s3_op         <= s2_op;
      s3_mode       <= s2_mode;
      s3_acc        <= s2_acc;
      s3_bypass_res <= s2_next_bypass;
      s3_add_sum    <= s2_add_sum;
      s3_sad_sum    <= s2_sad_sum;
      s3_csa_sum    <= s2_csa_sum;
      s3_csa_carry  <= s2_csa_carry;
      s3_lane_cout  <= s2_lane_cout;
      s3_lane_ovf   <= s2_lane_ovf;
      s3_pop_count  <= s2_pop_count;
      s3_lzc_ge32   <= |s2_lead_zeros[6:5];
      s3_p_ll       <= s2_p_ll;
      s3_p_lh       <= s2_p_lh;
      s3_p_hl       <= s2_p_hl;
      s3_p_hh       <= s2_p_hh;
      s3_p32h_ll    <= s2_p32h_ll;
      s3_p32h_lh    <= s2_p32h_lh;
      s3_p32h_hl    <= s2_p32h_hl;
      s3_mul16_hi3  <= s2_mul16_hi3;
      s3_mul8_odd   <= s2_mul8_odd;
    end
  end

  wire [1:0] s3_simd_mode = s3_mode[3:2];

  // =========================================================================
  // Stage 3 Combinational: Multiplier Reduction
  // =========================================================================
  logic [63:0] s3_mul_64, s3_mul_32, s3_mul_16, s3_mul_8, s3_mul_res;
  logic [63:0] s3_p_ll_u, s3_p_lh_s, s3_p_hl_s, s3_p_hh_s;
  logic [31:0] s3_mul32_hi;

  assign s3_p_ll_u = {30'd0, $unsigned(s3_p_ll)};
  assign s3_p_lh_s = {{30{s3_p_lh[33]}}, $unsigned(s3_p_lh)};
  assign s3_p_hl_s = {{30{s3_p_hl[33]}}, $unsigned(s3_p_hl)};
  assign s3_p_hh_s = {{30{s3_p_hh[33]}}, $unsigned(s3_p_hh)};

  assign s3_mul_64   = s3_p_ll_u + (s3_p_lh_s << 16) + (s3_p_hl_s << 16) + (s3_p_hh_s << 32);
  assign s3_mul32_hi = s3_p32h_ll + {s3_p32h_lh + s3_p32h_hl, 16'd0};
  assign s3_mul_32   = {s3_mul32_hi, s3_mul_64[31:0]};
  assign s3_mul_16   = {s3_mul16_hi3, s3_p32h_ll[15:0], s3_p_hh[15:0], s3_p_ll[15:0]};
  assign s3_mul_8    = {s3_mul8_odd[31:24], s3_mul16_hi3[7:0],
                        s3_mul8_odd[23:16], s3_p32h_ll[7:0],
                        s3_mul8_odd[15:8],  s3_p_hh[7:0],
                        s3_mul8_odd[7:0],   s3_p_ll[7:0]};

  always_comb begin
    case (s3_simd_mode)
      2'b00: s3_mul_res = s3_mul_64;
      2'b01: s3_mul_res = s3_mul_32;
      2'b10: s3_mul_res = s3_mul_16;
      2'b11: s3_mul_res = s3_mul_8;
    endcase
  end

  // =========================================================================
  // Stage 4 Registers (Post-Multiply Pipeline Boundary)
  // =========================================================================
  logic        s4_valid;
  logic [5:0]  s4_op;
  logic [3:0]  s4_mode;
  logic [63:0] s4_acc, s4_bypass_res, s4_add_sum, s4_mul_res;
  logic [63:0] s4_csa_sum, s4_csa_carry;
  logic [7:0]  s4_lane_cout, s4_lane_ovf;
  logic [6:0]  s4_pop_count;
  logic        s4_lzc_ge32;

  always_ff @(posedge clk) begin
    if (!rst_n) begin
      s4_valid      <= 1'b0;
      s4_op         <= '0;
      s4_mode       <= '0;
      s4_acc        <= '0;
      s4_bypass_res <= '0;
      s4_add_sum    <= '0;
      s4_mul_res    <= '0;
      s4_csa_sum    <= '0;
      s4_csa_carry  <= '0;
      s4_lane_cout  <= '0;
      s4_lane_ovf   <= '0;
      s4_pop_count  <= '0;
      s4_lzc_ge32   <= 1'b0;
    end else if (clk_en) begin
      s4_valid      <= s3_valid;
      s4_op         <= s3_op;
      s4_mode       <= s3_mode;
      s4_acc        <= s3_acc;
      s4_bypass_res <= s3_bypass_res;
      s4_add_sum    <= s3_add_sum;
      s4_mul_res    <= (s3_op == OP_SAD) ? s3_sad_sum : s3_mul_res;
      s4_csa_sum    <= s3_csa_sum;
      s4_csa_carry  <= s3_csa_carry;
      s4_lane_cout  <= s3_lane_cout;
      s4_lane_ovf   <= s3_lane_ovf;
      s4_pop_count  <= s3_pop_count;
      s4_lzc_ge32   <= s3_lzc_ge32;
    end
  end

  wire       s4_is_signed  = s4_mode[0];
  wire       s4_use_acc_fb = s4_mode[1] && (s4_op != OP_MADD);
  wire [1:0] s4_simd_mode  = s4_mode[3:2];
  wire       s4_is_sub     = (s4_op == OP_SUB) || (s4_op == OP_SUB_SAT);

  // =========================================================================
  // Stage 4 Combinational: Unified 80-bit MAC/SIMD Adder, Fast SIMD CSA-2,
  //                        SIMD Saturation, Result Mux & Status Flags
  // =========================================================================
  logic [71:0] acc_guard_r;
  logic [71:0] acc_in_val;
  logic [71:0] s4_mul_72, mac_sum_72;

  assign acc_in_val = s4_use_acc_fb
                      ? acc_guard_r
                      : (s4_is_signed ? {{8{s4_acc[63]}}, s4_acc} : {8'd0, s4_acc});

  assign s4_mul_72  = (s4_op == OP_SAD)
                      ? {8'd0, s4_mul_res}
                      : (s4_is_signed ? {{8{s4_mul_res[63]}}, s4_mul_res} : {8'd0, s4_mul_res});

  // Single unified 80-bit spacer-bit adder computes BOTH mac_simd_sum and mac_sum_72!
  /* verilator lint_off UNUSEDSIGNAL */
  logic [79:0] mac_ext_a, mac_ext_b, mac_ext_sum;
  /* verilator lint_on UNUSEDSIGNAL */
  logic [63:0] mac_simd_sum;
  logic [7:0]  mac_lane_ovf, mac_lane_cout;

  generate
    for (i = 0; i < 8; i = i + 1) begin : gen_mac_pack
      assign mac_ext_a[i*9 +: 8] = s4_mul_72[i*8 +: 8];
      assign mac_ext_b[i*9 +: 8] = acc_in_val[i*8 +: 8];
      if (i == 7) begin : gen_msp7
        // Propagate carry into guard bits [79:72] in 64b scalar mode
        assign mac_ext_a[71] = (s4_simd_mode == 2'b00) ? 1'b1 : 1'b0;
        assign mac_ext_b[71] = 1'b0;
      end else if ((i % 4) == 3) begin : gen_msp32
        wire brk = (s4_simd_mode != 2'b00);
        assign mac_ext_a[i*9 + 8] = brk ? 1'b0 : 1'b1;
        assign mac_ext_b[i*9 + 8] = 1'b0;
      end else if ((i % 2) == 1) begin : gen_msp16
        wire brk = (s4_simd_mode[1] == 1'b1);
        assign mac_ext_a[i*9 + 8] = brk ? 1'b0 : 1'b1;
        assign mac_ext_b[i*9 + 8] = 1'b0;
      end else begin : gen_msp8
        wire brk = (s4_simd_mode == 2'b11);
        assign mac_ext_a[i*9 + 8] = brk ? 1'b0 : 1'b1;
        assign mac_ext_b[i*9 + 8] = 1'b0;
      end
    end
  endgenerate
  assign mac_ext_a[79:72] = s4_mul_72[71:64];
  assign mac_ext_b[79:72] = acc_in_val[71:64];

  assign mac_ext_sum = mac_ext_a + mac_ext_b;

  generate
    for (i = 0; i < 8; i = i + 1) begin : gen_mac_unpack
      wire [7:0] sum_b = mac_ext_sum[i*9 +: 8];
      assign mac_simd_sum[i*8 +: 8] = sum_b;
      assign mac_lane_cout[i] = mac_ext_sum[i*9 + 8] ^ mac_ext_a[i*9 + 8] ^ mac_ext_b[i*9 + 8];
      assign mac_lane_ovf[i]  = (s4_mul_res[i*8 + 7] == acc_in_val[i*8 + 7]) && (sum_b[7] != s4_mul_res[i*8 + 7]);
    end
  endgenerate

  assign mac_sum_72 = {mac_ext_sum[79:72], mac_simd_sum};

  // Fast Behavioral CSA Stage 2
  logic [63:0] s4_csa2_sum, s4_csa2_carry_r, s4_csa_final_sum;
  /* verilator lint_off UNUSEDSIGNAL */
  logic [71:0] csa_ext_a, csa_ext_b, csa_ext_sum;
  /* verilator lint_on UNUSEDSIGNAL */

  assign s4_csa2_carry_r[0] = 1'b0;
  generate
    for (i = 0; i < 64; i = i + 1) begin : gen_csa_s2_3to2
      assign s4_csa2_sum[i] = s4_csa_sum[i] ^ s4_csa_carry[i] ^ acc_in_val[i];
      if (i < 63) begin : gen_csa2_raw
        wire c_raw = (s4_csa_sum[i] & s4_csa_carry[i]) |
                     (s4_csa_carry[i] & acc_in_val[i]) |
                     (s4_csa_sum[i] & acc_in_val[i]);
        if (((i + 1) % 32) == 0) begin : gen_b32
          assign s4_csa2_carry_r[i+1] = (s4_simd_mode != 2'b00) ? 1'b0 : c_raw;
        end else if (((i + 1) % 16) == 0) begin : gen_b16
          assign s4_csa2_carry_r[i+1] = (s4_simd_mode[1] == 1'b1) ? 1'b0 : c_raw;
        end else if (((i + 1) % 8) == 0) begin : gen_b8
          assign s4_csa2_carry_r[i+1] = (s4_simd_mode == 2'b11) ? 1'b0 : c_raw;
        end else begin : gen_bn
          assign s4_csa2_carry_r[i+1] = c_raw;
        end
      end
    end

    for (i = 0; i < 8; i = i + 1) begin : gen_csa_pack
      assign csa_ext_a[i*9 +: 8] = s4_csa2_sum[i*8 +: 8];
      assign csa_ext_b[i*9 +: 8] = s4_csa2_carry_r[i*8 +: 8];
      if (i == 7) begin : gen_csp7
        assign csa_ext_a[71] = 1'b0;
        assign csa_ext_b[71] = 1'b0;
      end else if ((i % 4) == 3) begin : gen_csp32
        assign csa_ext_a[i*9 + 8] = (s4_simd_mode != 2'b00) ? 1'b0 : 1'b1;
        assign csa_ext_b[i*9 + 8] = 1'b0;
      end else if ((i % 2) == 1) begin : gen_csp16
        assign csa_ext_a[i*9 + 8] = (s4_simd_mode[1] == 1'b1) ? 1'b0 : 1'b1;
        assign csa_ext_b[i*9 + 8] = 1'b0;
      end else begin : gen_csp8
        assign csa_ext_a[i*9 + 8] = (s4_simd_mode == 2'b11) ? 1'b0 : 1'b1;
        assign csa_ext_b[i*9 + 8] = 1'b0;
      end
    end
  endgenerate

  assign csa_ext_sum = csa_ext_a + csa_ext_b;

  generate
    for (i = 0; i < 8; i = i + 1) begin : gen_csa_unpack
      assign s4_csa_final_sum[i*8 +: 8] = csa_ext_sum[i*9 +: 8];
    end
  endgenerate

  // SIMD-aware Saturation for Add/Sub and MAC
  logic [63:0] s4_sadd_64, s4_sadd_32, s4_sadd_16, s4_sadd_8, s4_sat_add_res;
  logic [63:0] s4_smac_64, s4_smac_32, s4_smac_16, s4_smac_8, s4_sat_mac_res;

  always_comb begin
    s4_sadd_64 = s4_add_sum;
    if (s4_is_signed) begin
      if (s4_lane_ovf[7])
        s4_sadd_64 = s4_add_sum[63] ? 64'h7FFF_FFFF_FFFF_FFFF : 64'h8000_0000_0000_0000;
    end else begin
      if (!s4_is_sub && s4_lane_cout[7])
        s4_sadd_64 = 64'hFFFF_FFFF_FFFF_FFFF;
      else if (s4_is_sub && !s4_lane_cout[7])
        s4_sadd_64 = 64'd0;
    end

    s4_smac_64 = mac_sum_72[63:0];
    if (s4_is_signed) begin
      if (mac_sum_72[71:63] != {9{mac_sum_72[63]}})
        s4_smac_64 = mac_sum_72[71] ? 64'h8000_0000_0000_0000 : 64'h7FFF_FFFF_FFFF_FFFF;
    end else begin
      if (mac_sum_72[71:64] != 8'd0)
        s4_smac_64 = 64'hFFFF_FFFF_FFFF_FFFF;
    end
  end

  generate
    for (i = 0; i < 2; i = i + 1) begin : gen_sat32
      wire [31:0] add_v = s4_add_sum[i*32 +: 32];
      wire [31:0] mac_v = mac_simd_sum[i*32 +: 32];
      always_comb begin
        s4_sadd_32[i*32 +: 32] = add_v;
        s4_smac_32[i*32 +: 32] = mac_v;
        if (s4_is_signed) begin
          if (s4_lane_ovf[i*4 + 3])
            s4_sadd_32[i*32 +: 32] = add_v[31] ? 32'h7FFF_FFFF : 32'h8000_0000;
          if (mac_lane_ovf[i*4 + 3])
            s4_smac_32[i*32 +: 32] = mac_v[31] ? 32'h7FFF_FFFF : 32'h8000_0000;
        end else begin
          if (!s4_is_sub && s4_lane_cout[i*4 + 3])
            s4_sadd_32[i*32 +: 32] = 32'hFFFF_FFFF;
          else if (s4_is_sub && !s4_lane_cout[i*4 + 3])
            s4_sadd_32[i*32 +: 32] = 32'd0;
          if (mac_lane_cout[i*4 + 3])
            s4_smac_32[i*32 +: 32] = 32'hFFFF_FFFF;
        end
      end
    end
    for (i = 0; i < 4; i = i + 1) begin : gen_sat16
      wire [15:0] add_v = s4_add_sum[i*16 +: 16];
      wire [15:0] mac_v = mac_simd_sum[i*16 +: 16];
      always_comb begin
        s4_sadd_16[i*16 +: 16] = add_v;
        s4_smac_16[i*16 +: 16] = mac_v;
        if (s4_is_signed) begin
          if (s4_lane_ovf[i*2 + 1])
            s4_sadd_16[i*16 +: 16] = add_v[15] ? 16'h7FFF : 16'h8000;
          if (mac_lane_ovf[i*2 + 1])
            s4_smac_16[i*16 +: 16] = mac_v[15] ? 16'h7FFF : 16'h8000;
        end else begin
          if (!s4_is_sub && s4_lane_cout[i*2 + 1])
            s4_sadd_16[i*16 +: 16] = 16'hFFFF;
          else if (s4_is_sub && !s4_lane_cout[i*2 + 1])
            s4_sadd_16[i*16 +: 16] = 16'd0;
          if (mac_lane_cout[i*2 + 1])
            s4_smac_16[i*16 +: 16] = 16'hFFFF;
        end
      end
    end
    for (i = 0; i < 8; i = i + 1) begin : gen_sat8
      wire [7:0] add_v = s4_add_sum[i*8 +: 8];
      wire [7:0] mac_v = mac_simd_sum[i*8 +: 8];
      always_comb begin
        s4_sadd_8[i*8 +: 8] = add_v;
        s4_smac_8[i*8 +: 8] = mac_v;
        if (s4_is_signed) begin
          if (s4_lane_ovf[i])
            s4_sadd_8[i*8 +: 8] = add_v[7] ? 8'h7F : 8'h80;
          if (mac_lane_ovf[i])
            s4_smac_8[i*8 +: 8] = mac_v[7] ? 8'h7F : 8'h80;
        end else begin
          if (!s4_is_sub && s4_lane_cout[i])
            s4_sadd_8[i*8 +: 8] = 8'hFF;
          else if (s4_is_sub && !s4_lane_cout[i])
            s4_sadd_8[i*8 +: 8] = 8'd0;
          if (mac_lane_cout[i])
            s4_smac_8[i*8 +: 8] = 8'hFF;
        end
      end
    end
  endgenerate

  always_comb begin
    case (s4_simd_mode)
      2'b00: begin s4_sat_add_res = s4_sadd_64; s4_sat_mac_res = s4_smac_64; end
      2'b01: begin s4_sat_add_res = s4_sadd_32; s4_sat_mac_res = s4_smac_32; end
      2'b10: begin s4_sat_add_res = s4_sadd_16; s4_sat_mac_res = s4_smac_16; end
      2'b11: begin s4_sat_add_res = s4_sadd_8;  s4_sat_mac_res = s4_smac_8;  end
    endcase
  end

  // =========================================================================
  // Stage 5: Result Selection Multiplexer & Status Generation
  // =========================================================================
  logic [63:0] result_comb;
  logic [7:0]  flags_comb;
  logic        is_mac_op;
  logic        is_muladd_op;
  logic        guard_ovf;

  assign is_mac_op    = (s4_op == OP_MAC) || (s4_op == OP_MAC_SAT) || (s4_op == OP_PRE_ADD_MAC) || (s4_op == OP_SAD);
  assign is_muladd_op = is_mac_op || (s4_op == OP_MADD);
  assign guard_ovf    = s4_is_signed ? (mac_sum_72[71:63] != {9{mac_sum_72[63]}}) : (mac_sum_72[71:64] != 8'd0);

  always_comb begin
    case (s4_op)
      OP_PASS_A,
      OP_AND,
      OP_OR,
      OP_XOR,
      OP_NAND,
      OP_POPCNT,
      OP_CMP_LTU,
      OP_CMP_LTS,
      OP_CMP_EQ,
      OP_MAX,
      OP_MIN,
      OP_ABS,
      OP_NEG,
      OP_BITREV,
      OP_ADD,
      OP_SUB,
      OP_SHIFT,
      OP_ROUND_SHR,
      OP_SAT_SHL,
      OP_LZC,
      OP_NORM:         result_comb = s4_bypass_res;
      OP_ADD_SAT,
      OP_SUB_SAT:      result_comb = s4_sat_add_res;
      OP_CSA:          result_comb = s4_csa_final_sum;
      OP_CSA_XOR_SH:   result_comb = s4_csa_final_sum ^ s4_bypass_res;
      OP_SAT_PLUS_POP: result_comb = s4_sat_add_res + {57'd0, s4_pop_count};
      OP_NORM_XOR_CSA: result_comb = s4_bypass_res ^ s4_csa_final_sum;
      OP_MUL:          result_comb = s4_mul_res;
      OP_MAC:          result_comb = mac_simd_sum;
      OP_MAC_SAT:      result_comb = s4_sat_mac_res;
      OP_PRE_ADD_MAC:  result_comb = mac_simd_sum;
      OP_SAD:          result_comb = mac_sum_72[63:0];
      OP_MADD:         result_comb = mac_simd_sum;
      OP_ACC_CLR:      result_comb = 64'd0;
      OP_ACC_LOAD:     result_comb = s4_acc;
      default:         result_comb = s4_add_sum;
    endcase

    flags_comb[0]   = (result_comb == 64'd0);                                // Zero flag
    flags_comb[1]   = result_comb[63];                                       // Sign flag
    flags_comb[2]   = is_muladd_op ? mac_lane_cout[7] : s4_lane_cout[7];     // Carry flag
    flags_comb[3]   = is_muladd_op ? mac_lane_ovf[7]  : s4_lane_ovf[7];      // Overflow flag
    flags_comb[4]   = is_muladd_op ? guard_ovf        : s4_lzc_ge32; // Guard ovf (MAC) / LZC>=32
    flags_comb[5]   = s4_pop_count[0];                                       // Parity flag
    flags_comb[7:6] = s4_simd_mode;                                          // Active SIMD mode
  end

  // =========================================================================
  // Stage 5 Registers (Output & 72-bit Internal Accumulator Update)
  // =========================================================================
  always_ff @(posedge clk) begin
    if (!rst_n) begin
      result       <= '0;
      status_flags <= '0;
      valid_out    <= 1'b0;
      acc_guard_r  <= '0;
    end else if (clk_en) begin
      result       <= result_comb;
      status_flags <= flags_comb;
      valid_out    <= s4_valid;
      if (s4_valid) begin
        if (s4_op == OP_ACC_CLR) begin
          acc_guard_r <= 72'd0;
        end else if (s4_op == OP_ACC_LOAD) begin
          acc_guard_r <= s4_is_signed ? {{8{s4_acc[63]}}, s4_acc} : {8'd0, s4_acc};
        end else if (is_mac_op) begin
          if (s4_simd_mode == 2'b00) begin
            acc_guard_r <= (s4_op == OP_MAC_SAT && guard_ovf)
                           ? (s4_is_signed ? {{8{s4_sat_mac_res[63]}}, s4_sat_mac_res} : {8'd0, s4_sat_mac_res})
                           : mac_sum_72;
          end else begin
            acc_guard_r <= {8'd0, (s4_op == OP_MAC_SAT) ? s4_sat_mac_res : mac_simd_sum};
          end
        end
      end
    end
  end

endmodule
