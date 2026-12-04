// =============================================================================
// siphash24_core.sv - SipHash-2-4 keyed MAC, one SipRound per cycle
// -----------------------------------------------------------------------------
// Messages are whole 64-bit words (block sizes are multiples of 8 bytes), little
// endian, exactly as in the software model. Per block:
//     2 cycles per word (c = 2 rounds)  +  2 cycles length word  +  4 cycles finalise
//   = 2*W + 6 cycles. in_ready is high only while the core can absorb a word.
// The key is sampled when the first word of a block is accepted.
// =============================================================================
`timescale 1ns/1ps

module siphash24_core (
  input  logic         clk,
  input  logic         rst_n,
  input  logic [127:0] key,          // key[63:0] = k0 (bytes 0..7), key[127:64] = k1
  input  logic         in_valid,
  input  logic [63:0]  in_data,
  input  logic         in_last,
  output logic         in_ready,
  output logic         tag_valid,
  output logic [63:0]  tag
);

  typedef logic [255:0] vstate_t;    // {v0, v1, v2, v3}

  function automatic logic [63:0] rotl(input logic [63:0] x, input int b);
    return (x << b) | (x >> (64 - b));
  endfunction

  function automatic vstate_t sipround(input vstate_t v);
    logic [63:0] a, b, c, d;
    {a, b, c, d} = v;
    a = a + b; b = rotl(b, 13); b = b ^ a; a = rotl(a, 32);
    c = c + d; d = rotl(d, 16); d = d ^ c;
    a = a + d; d = rotl(d, 21); d = d ^ a;
    c = c + b; b = rotl(b, 17); b = b ^ c; c = rotl(c, 32);
    return {a, b, c, d};
  endfunction

  function automatic vstate_t v_init(input logic [127:0] k);
    return {k[63:0]   ^ 64'h736F_6D65_7073_6575,
            k[127:64] ^ 64'h646F_7261_6E64_6F6D,
            k[63:0]   ^ 64'h6C79_6765_6E65_7261,
            k[127:64] ^ 64'h7465_6462_7974_6573};
  endfunction

  localparam logic [2:0] S_ABSORB = 3'd0, S_R2 = 3'd1, S_LEN1 = 3'd2, S_LEN2 = 3'd3,
                         S_F1 = 3'd4, S_F2 = 3'd5, S_F3 = 3'd6, S_F4 = 3'd7;

  logic [2:0]  st;
  vstate_t     v;
  logic        active;              // a block is in progress (v holds its state)
  logic [63:0] m_q;
  logic        last_q;
  logic [7:0]  len_q;               // message length in bytes, mod 256

  vstate_t     base, rv;
  logic [63:0] b_word;

  assign in_ready = (st == S_ABSORB);
  assign b_word   = {len_q, 56'b0};
  assign base     = active ? v : v_init(key);
  assign rv       = sipround(v);                // plain round on the current state

  always_ff @(posedge clk or negedge rst_n) begin
    if (!rst_n) begin
      st        <= S_ABSORB;
      v         <= '0;
      active    <= 1'b0;
      m_q       <= '0;
      last_q    <= 1'b0;
      len_q     <= '0;
      tag_valid <= 1'b0;
      tag       <= '0;
    end else begin
      tag_valid <= 1'b0;
      case (st)
        S_ABSORB: if (in_valid) begin
          v      <= sipround({base[255:64], base[63:0] ^ in_data});   // v3 ^= m, round 1
          m_q    <= in_data;
          last_q <= in_last;
          len_q  <= (active ? len_q : 8'd0) + 8'd8;
          active <= 1'b1;
          st     <= S_R2;
        end
        S_R2: begin                                                    // round 2, v0 ^= m
          v  <= {rv[255:192] ^ m_q, rv[191:0]};
          st <= last_q ? S_LEN1 : S_ABSORB;
        end
        S_LEN1: begin
          v  <= sipround({v[255:64], v[63:0] ^ b_word});
          st <= S_LEN2;
        end
        S_LEN2: begin
          v  <= {rv[255:192] ^ b_word, rv[191:0]};
          st <= S_F1;
        end
        S_F1: begin
          v  <= sipround({v[255:128], v[127:64] ^ 64'hFF, v[63:0]});   // v2 ^= 0xff
          st <= S_F2;
        end
        S_F2: begin v <= rv; st <= S_F3; end
        S_F3: begin v <= rv; st <= S_F4; end
        S_F4: begin
          v         <= rv;
          tag       <= rv[255:192] ^ rv[191:128] ^ rv[127:64] ^ rv[63:0];
          tag_valid <= 1'b1;
          active    <= 1'b0;
          st        <= S_ABSORB;
        end
        default: st <= S_ABSORB;
      endcase
    end
  end

endmodule
