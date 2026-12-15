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

// Generic 64-bit ALU Benchmark for Logic Synthesis & Depth Optimization
//
// Models a comprehensive 64-bit datapath containing chained operand alignment,
// multi-operand arithmetic, carry propagation, barrel shifting, priority encoding,
// post-normalization, arithmetic saturation, and multi-function result multiplexing.

module generic_64b_alu (
    input  logic        clk,
    input  logic        rst_n,
    input  logic [5:0]  op,
    input  logic [3:0]  mode,
    input  logic [63:0] src_a,
    input  logic [63:0] src_b,
    input  logic [63:0] src_c,
    input  logic [63:0] src_acc,
    output logic [63:0] result,
    output logic [7:0]  status_flags
);

  // Input pipeline registers
  logic [5:0]  op_r;
  logic [3:0]  mode_r;
  logic [63:0] a_r, b_r, c_r, acc_r;
  logic [63:0] result_comb;
  logic [7:0]  flags_comb;

  always_ff @(posedge clk) begin
    if (!rst_n) begin
      op_r         <= '0;
      mode_r       <= '0;
      a_r          <= '0;
      b_r          <= '0;
      c_r          <= '0;
      acc_r        <= '0;
      result       <= '0;
      status_flags <= '0;
    end else begin
      op_r         <= op;
      mode_r       <= mode;
      a_r          <= src_a;
      b_r          <= src_b;
      c_r          <= src_c;
      acc_r        <= src_acc;
      result       <= result_comb;
      status_flags <= flags_comb;
    end
  end

  // =========================================================================
  // Stage 1: Operand Conditioning & Pre-alignment
  // =========================================================================
  logic [63:0] a_prep, b_prep, c_prep;
  logic [5:0]  shift_amount;

  always_comb begin
    shift_amount = b_r[5:0] ^ mode_r[3:0];

    // Conditional pre-inversion or rotation
    if (mode_r[0]) begin
      a_prep = ~a_r;
    end else if (mode_r[1]) begin
      a_prep = (a_r << shift_amount[2:0]) | (a_r >> (64 - shift_amount[2:0]));
    end else begin
      a_prep = a_r;
    end

    if (mode_r[2]) begin
      b_prep = ~b_r;
    end else begin
      b_prep = b_r;
    end

    c_prep = c_r ^ {64{mode_r[3]}};
  end

  // =========================================================================
  // Stage 2: Arithmetic & Bit-Manipulation Functional Units
  // =========================================================================

  // 2a. 64-bit Adder/Subtractor with Carry-In
  logic [64:0] add_carry;
  logic [63:0] add_sum;
  assign add_carry[0] = mode_r[0];
  genvar i;
  generate
    for (i = 0; i < 64; i = i + 1) begin : gen_adder
      assign add_sum[i] = a_prep[i] ^ b_prep[i] ^ add_carry[i];
      assign add_carry[i+1] = (a_prep[i] & b_prep[i]) | (add_carry[i] & (a_prep[i] ^ b_prep[i]));
    end
  endgenerate

  // 2b. Multi-Operand Carry-Save Accumulator: (A + B + C + ACC)
  logic [64:0] csa_stage1_sum;
  logic [64:0] csa_stage1_carry;
  genvar j;
  generate
    for (j = 0; j < 64; j = j + 1) begin : gen_csa
      assign csa_stage1_sum[j]       = a_prep[j] ^ b_prep[j] ^ c_prep[j];
      assign csa_stage1_carry[j+1]   = (a_prep[j] & b_prep[j]) | (b_prep[j] & c_prep[j]) | (a_prep[j] & c_prep[j]);
    end
  endgenerate
  assign csa_stage1_carry[0] = 1'b0;
  assign csa_stage1_sum[64]  = 1'b0;

  logic [65:0] csa_stage2_carry;
  logic [63:0] csa_final_sum;
  assign csa_stage2_carry[0] = 1'b0;
  generate
    for (i = 0; i < 64; i = i + 1) begin : gen_csa_add
      logic s_in;
      assign s_in = csa_stage1_sum[i] ^ csa_stage1_carry[i] ^ acc_r[i];
      assign csa_final_sum[i] = s_in ^ csa_stage2_carry[i];
      assign csa_stage2_carry[i+1] = ((csa_stage1_sum[i] ^ csa_stage1_carry[i]) & acc_r[i]) |
                                     (csa_stage2_carry[i] & ((csa_stage1_sum[i] ^ csa_stage1_carry[i]) ^ acc_r[i]));
    end
  endgenerate

  // 2c. 64-bit Barrel Shifter / Rotator
  logic [63:0] shift_res;
  always_comb begin
    case (mode_r[1:0])
      2'b00: shift_res = a_r << shift_amount;
      2'b01: shift_res = a_r >> shift_amount;
      2'b10: shift_res = $signed(a_r) >>> shift_amount;
      2'b11: shift_res = (a_r << shift_amount) | (a_r >> (64 - shift_amount));
    endcase
  end

  // 2d. 64-bit Leading Zero Counter
  logic [6:0] lead_zeros;
  always_comb begin
    lead_zeros = 7'd64;
    for (int k = 63; k >= 0; k = k - 1) begin
      if (add_sum[k]) begin
        lead_zeros = 7'd63 - k[6:0];
        break;
      end
    end
  end

  // 2e. 64-bit Population Count
  logic [6:0] pop_count;
  always_comb begin
    pop_count = '0;
    for (int p = 0; p < 64; p = p + 1) begin
      pop_count = pop_count + {6'd0, a_r[p]};
    end
  end

  // =========================================================================
  // Stage 3: Normalization & Arithmetic Saturation
  // =========================================================================
  logic [63:0] norm_val;
  always_comb begin
    norm_val = add_sum << lead_zeros[5:0];
  end

  logic [63:0] sat_res;
  always_comb begin
    if (mode_r[0] == 1'b0 && add_carry[64] != add_carry[63]) begin
      // Signed overflow clamp
      sat_res = add_carry[64] ? 64'h8000_0000_0000_0000 : 64'h7FFF_FFFF_FFFF_FFFF;
    end else if (mode_r[0] == 1'b1 && add_carry[64]) begin
      // Unsigned overflow clamp
      sat_res = 64'hFFFF_FFFF_FFFF_FFFF;
    end else begin
      sat_res = add_sum;
    end
  end

  // =========================================================================
  // Stage 4: Result Selection Multiplexer & Status Generation
  // =========================================================================
  always_comb begin
    case (op_r)
      6'd0:  result_comb = a_r;
      6'd1:  result_comb = a_r & b_r;
      6'd2:  result_comb = a_r | b_r;
      6'd3:  result_comb = a_r ^ b_r;
      6'd4:  result_comb = ~(a_r & b_r);
      6'd5:  result_comb = add_sum;
      6'd6:  result_comb = sat_res;
      6'd7:  result_comb = csa_final_sum;
      6'd8:  result_comb = shift_res;
      6'd9:  result_comb = {57'd0, lead_zeros};
      6'd10: result_comb = {57'd0, pop_count};
      6'd11: result_comb = norm_val;
      6'd12: result_comb = (a_r < b_r) ? 64'd1 : 64'd0;
      6'd13: result_comb = ($signed(a_r) < $signed(b_r)) ? 64'd1 : 64'd0;
      6'd14: result_comb = (a_r == b_r) ? 64'd1 : 64'd0;
      6'd15: result_comb = (a_r > b_r) ? a_r : b_r;
      6'd16: result_comb = (a_r < b_r) ? a_r : b_r;
      6'd17: result_comb = csa_final_sum ^ shift_res;
      6'd18: result_comb = sat_res + {57'd0, pop_count};
      6'd19: result_comb = norm_val ^ csa_final_sum;
      default: result_comb = add_sum;
    endcase

    flags_comb[0] = (result_comb == 64'd0);          // Zero flag
    flags_comb[1] = result_comb[63];                 // Sign flag
    flags_comb[2] = add_carry[64];                   // Carry flag
    flags_comb[3] = add_carry[64] ^ add_carry[63];   // Overflow flag
    flags_comb[4] = |lead_zeros[6:5];
    flags_comb[5] = pop_count[0];                    // Parity flag
    flags_comb[7:6] = mode_r[1:0];
  end

endmodule

