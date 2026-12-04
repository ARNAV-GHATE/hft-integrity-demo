// =============================================================================
// crc32_core.sv - CRC-32 (IEEE 802.3, reflected, same as zlib.crc32) - 64 bits/cycle
// -----------------------------------------------------------------------------
// One 64-bit word per cycle, little-endian byte order (byte 0 = in_data[7:0]),
// matching the software model's weight-memory layout. in_first restarts the CRC
// on the first word of a block; tag is valid the cycle after the last word.
// The next block's first word may be accepted in the same cycle the previous tag
// is produced, so throughput is exactly one word per cycle.
// =============================================================================
`timescale 1ns/1ps

module crc32_core (
  input  logic        clk,
  input  logic        rst_n,
  input  logic        in_valid,
  input  logic [63:0] in_data,
  input  logic        in_first,
  input  logic        in_last,
  output logic        tag_valid,
  output logic [31:0] tag
);

  localparam logic [31:0] POLY = 32'hEDB8_8320;   // reflected 0x04C11DB7

  // 64 bit-serial LFSR steps unrolled into one XOR network.
  function automatic logic [31:0] crc_step64(input logic [31:0] c, input logic [63:0] d);
    logic [31:0] s;
    s = c;
    for (int i = 0; i < 64; i++)
      s = (s[0] ^ d[i]) ? ((s >> 1) ^ POLY) : (s >> 1);
    return s;
  endfunction

  logic [31:0] state;
  logic [31:0] nxt;

  assign nxt = crc_step64(in_first ? 32'hFFFF_FFFF : state, in_data);

  always_ff @(posedge clk or negedge rst_n) begin
    if (!rst_n) begin
      state     <= 32'hFFFF_FFFF;
      tag_valid <= 1'b0;
      tag       <= '0;
    end else begin
      tag_valid <= in_valid && in_last;
      if (in_valid) begin
        state <= nxt;
        if (in_last) tag <= ~nxt;
      end
    end
  end

endmodule
