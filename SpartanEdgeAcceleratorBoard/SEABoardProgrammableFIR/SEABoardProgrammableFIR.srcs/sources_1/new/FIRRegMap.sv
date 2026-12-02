////////////////////////////////////////////////
// Module name: FIRRegMap
// Write-only register map for the programmable FIR.
//
//   Addr         Register   Bits
//   0x00         CONTROL    [0] soft_reset    - one-cycle pulse; clears shadow + active
//                                               coefficients and enable_filter
//                           [1] enable_filter - level, rewritten on every CONTROL write
//                           [2] commit        - one-cycle pulse; copies all shadow
//                                               coefficients to the taps at once
//   0x10..0x10+N-1  COEFF[n]  coefficient n, written to the SHADOW bank; takes effect
//                             on the next commit
//
// Typical sequence: write all coefficients, then write CONTROL = 0x6 (enable + commit).
// To update coefficients while running, write them and then CONTROL = 0x6 again.
// Writes to any other address are ignored.
////////////////////////////////////////////////

module FIRRegMap #(
    parameter NUM_COEFFS  = 20,
    parameter COEFF_WIDTH = 16,
    parameter ADDR_WIDTH  = 8       // must match the QSPI address phase width
) (
    input logic clk,
    input logic rst_n,

    // Host Register Bus (from QSPI bridge)
    input logic [ADDR_WIDTH-1:0]    addr,
    input logic                     wr_en,      // already qualified by command decode
    input logic [COEFF_WIDTH-1:0]   wr_data,

    // Hardware side
    output logic                    enable_filter,
    output logic                    soft_reset,
    output logic [COEFF_WIDTH-1:0]  coeffs_to_taps [NUM_COEFFS]
);
    localparam logic [ADDR_WIDTH-1:0] CONTROL_REG = 'h00;
    localparam logic [ADDR_WIDTH-1:0] COEFF_BASE  = 'h10;
    localparam COEFF_IDX_WIDTH = $clog2(NUM_COEFFS);

    // CONTROL bit positions
    localparam CTRL_SOFT_RESET = 0;
    localparam CTRL_ENABLE     = 1;
    localparam CTRL_COMMIT     = 2;

    logic commit;
    logic write_control, write_coeffs;
    logic [COEFF_IDX_WIDTH-1:0] coeff_idx;
    logic [COEFF_WIDTH-1:0] coeffs_shadow [NUM_COEFFS];

    ////////////////////////////////////////////////
    // Address decoding
    ////////////////////////////////////////////////
    assign write_control = wr_en && (addr == CONTROL_REG);
    // explicit upper bound. Previously anything >= 0x10 counted as a coefficient
    // write, so addresses past the last coefficient indexed outside the array.
    assign write_coeffs  = wr_en && (addr >= COEFF_BASE) && (addr < COEFF_BASE + NUM_COEFFS);
    assign coeff_idx     = addr - COEFF_BASE;   // only used when write_coeffs, so in range

    ////////////////////////////////////////////////
    // Control register
    ////////////////////////////////////////////////
    // soft_reset and commit are self-clearing one-cycle pulses.
    // control port was 4 bits and wr_data was truncated into it; top connected only
    // 2 of them. Now each control bit is its own named signal.
    always_ff @(posedge clk) begin : control_reg
        if (!rst_n) begin
            enable_filter <= 1'b0;
            soft_reset    <= 1'b0;
            commit        <= 1'b0;
        end else begin
            soft_reset <= 1'b0;
            commit     <= 1'b0;
            if (soft_reset) begin
                enable_filter <= 1'b0;      // soft reset also disables the filter
            end else if (write_control) begin
                soft_reset    <= wr_data[CTRL_SOFT_RESET];
                enable_filter <= wr_data[CTRL_ENABLE];
                commit        <= wr_data[CTRL_COMMIT];
            end
        end
    end

    ////////////////////////////////////////////////
    // Coefficient registers (shadow + active)
    ////////////////////////////////////////////////
    // SPI writes land in the shadow bank. All taps are updated together on commit,
    // so the filter never runs with a mix of old and new coefficients.
    always_ff @(posedge clk) begin : coeff_reg
        if (!rst_n || soft_reset) begin
            for (int i = 0; i < NUM_COEFFS; i++) begin
                coeffs_shadow[i]  <= '0;
                coeffs_to_taps[i] <= '0;
            end
        end else begin
            if (write_coeffs) begin
                coeffs_shadow[coeff_idx] <= wr_data;
            end
            if (commit) begin
                for (int i = 0; i < NUM_COEFFS; i++) coeffs_to_taps[i] <= coeffs_shadow[i];
            end
        end
    end

    // Status register TODO

endmodule
