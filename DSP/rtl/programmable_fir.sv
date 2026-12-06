////////////////////////////////////////////////////////////////////////////////////////////////
// Module name: programmable_fir
// Author: Jake Bramhall
// Purpose: Implements an FIR by creating a chain of MAC units
//          Taps are fed in by an external register map
//          Allows for representation of any filter that can
//          be implemented by an FIR
//
// Theory of Operation: 
//          Uses fixed point arithmetic to compute the frequency response of a filter. 
//          Currently, this filter only uses the DSP48E1 units found in Xillinx devices, but future
//          implementation should have instead either an inferred or implemented alternative.
//          Coefficients are expected to be pre-calculated and programed into the filter using 
//          the coeffs port. They should be in the form QM.N, where M is the number of integer bits
//          and N is the number of fractional bits. Therefore the width of the coefficients will be
//          M + N + 1 for the sign of the coefficient.
//          Data inputs will be converted to two's complement by the filter by inverting the most 
//          significant bit. When converting back to the output encoding, flip the MSB again.
//
//          e.g.: 8 bit analog input from ADC is transformed to two's complement as follows
//                  filter_in = {~adc_data[7], adc_data[6:0]}
//                Then the filter output is converted to the previous encoding (e.g. data for a dac) as follows
//                  filter_out = {~last_mac[MSB], last_mac[MSB-1:0]}
//          
////////////////////////////////////////////////////////////////////////////////////////////////

module programmable_fir #(
    parameter NUM_TAPS = 1,
    parameter COEFF_WIDTH = 16,
    parameter DATA_WIDTH = 16,
    parameter USE_DSP = "yes"
) (
    input logic clk,
    input logic rst_n,
    input logic enable,
    input logic [DATA_WIDTH-1:0] data_in,
    input logic data_in_valid,
    output logic filter_ready,
    input logic [COEFF_WIDTH-1:0] coeffs [NUM_TAPS],
    output logic [DATA_WIDTH-1:0] data_out,
    output logic data_out_valid,
    input logic receiver_ready
);
    localparam DELAY_DEPTH = (NUM_TAPS > 1) ? (2*(NUM_TAPS-1)+1) : 1;
    localparam SUM_WIDTH = 48;                                          // DSP48E1 P bus width
    localparam FRAC_BITS = COEFF_WIDTH - 1;

    // get filter input using two's complement
    logic signed [DATA_WIDTH-1:0] filter_input;
    assign filter_input = {~data_in[DATA_WIDTH-1], data_in[DATA_WIDTH-2:0]};

    // Pipeline advancement handshakes
    logic advance;
    assign advance = enable & data_in_valid & receiver_ready;
    assign filter_ready = enable & receiver_ready;
    assign data_out_valid = 1;

    ///////////////////////////////////////////
    // Tapped delay line: delay_line[k] = x[n-k]
    ///////////////////////////////////////////
    logic signed [DATA_WIDTH-1:0] delay_line [DELAY_DEPTH];

    always_ff @(posedge clk) begin
        if (!rst_n) begin
            for (int i = 0; i < DELAY_DEPTH; i++)
                delay_line[i] <= 'b0;
        end else if (advance) begin
            delay_line[0] <= filter_input;
            for (int i = 1; i < DELAY_DEPTH; i++)
                delay_line[i] <= delay_line[i-1];
        end
    end

    ///////////////////////////////////////////
    // DSP chain
    ///////////////////////////////////////////
    logic signed [SUM_WIDTH-1:0] pcout_chain [NUM_TAPS];

    genvar j;
    generate
        for (j = 0; j < NUM_TAPS; j++) begin : tap
            logic signed [29:0] a_ext;
            logic signed [17:0] b_ext;

            // X = M, Y = M always (use multiplier)
            // Z = 0 for the first slice, Z = PCIN for every slice after (cascade adds)
            localparam logic [6:0] TAP_OPMODE = (j == 0) ? 7'b0000101 : 7'b0010101;

            // signed extend A and B to match the input width of DSP48E1
            assign a_ext = {{(30-DATA_WIDTH){delay_line[2*j][DATA_WIDTH-1]}}, delay_line[2*j]};
            assign b_ext = {{(18-COEFF_WIDTH){coeffs[j][COEFF_WIDTH-1]}}, coeffs[j]};

            if (USE_DSP == "yes" && j == 0) begin : g_dsp_first
                // First slice in the cascade: PCIN is NOT used (OPMODE Z=0
                // selects the constant 0, not PCIN).
                gen_dsp #(
                    .PIPE_A(0), .PIPE_ACASC(0),
                    .PIPE_B(0), .PIPE_BCASC(0),
                    .PIPE_C(0), .PIPE_D(0), .PIPE_AD(0),
                    .PIPE_M(0), .PIPE_P(1), .PIPE_CARRYIN(0),
                    .A_INPUT_SEL("DIRECT"), .B_INPUT_SEL("DIRECT"),
                    .USE_MULT_SEL("MULTIPLY"), .USE_SIMD_SEL("ONE48"),
                    .USE_PATTERN_DETECT_SEL("NO_PATDET")
                ) u_dsp (
                    .clk          (clk),
                    .rst_n        (rst_n),
                    .ce           (advance),
                    .a            (a_ext),
                    .b            (b_ext),
                    .c            (48'sd0),      // unused: Z never selects C here
                    .d            (25'sd0),      // unused: pre-adder bypassed
                    // .acin, .bcin, .pcin, .carrycascin, .multsignin:
                    // intentionally left unconnected -- cascade-only pins,
                    // unused by this slice (A_INPUT/B_INPUT = DIRECT, and
                    // this is the first slice so there is no PCIN source).
                    .inmode       (5'b00000),    // direct mode, no fold TODO: add foldability
                    .opmode       (TAP_OPMODE),
                    .alumode      (4'b0000),     // Z + X + Y + CIN
                    .carryinsel   (3'b000),      // CARRYIN = fabric (tied 0)
                    .carryin      (1'b0),
                    .p            (), .acout(), .bcout(),
                    .pcout        (pcout_chain[j]),
                    .carrycascout (), .multsignout (),
                    .carryout     (), .patterndetect (), .patternbdetect (),
                    .overflow     (), .underflow ()
                );
            end else if (USE_DSP == "yes" && j == NUM_TAPS-1) begin : g_dsp_last
                // Last slice in the cascade: PCOUT is NOT used (OPMODE Z=0
                // selects the constant 0, not PCOUT).
                gen_dsp #(
                    .PIPE_A(0), .PIPE_ACASC(0),
                    .PIPE_B(0), .PIPE_BCASC(0),
                    .PIPE_C(0), .PIPE_D(0), .PIPE_AD(0),
                    .PIPE_M(0), .PIPE_P(1), .PIPE_CARRYIN(0),
                    .A_INPUT_SEL("DIRECT"), .B_INPUT_SEL("DIRECT"),
                    .USE_MULT_SEL("MULTIPLY"), .USE_SIMD_SEL("ONE48"),
                    .USE_PATTERN_DETECT_SEL("NO_PATDET")
                ) u_dsp (
                    .clk          (clk),
                    .rst_n        (rst_n),
                    .ce           (advance),
                    .a            (a_ext),
                    .b            (b_ext),
                    .c            (48'sd0),      // unused: Z never selects C here
                    .d            (25'sd0),      // unused: pre-adder bypassed
                    // .acin, .bcin, .carrycascin, .multsignin: intentionally
                    // left unconnected -- cascade-only pins, unused since
                    // A_INPUT/B_INPUT = DIRECT.
                    .pcin         (pcout_chain[j-1]),
                    .inmode       (5'b00000),    // direct mode, no fold TODO: add foldability
                    .opmode       (TAP_OPMODE),
                    .alumode      (4'b0000),     // Z + X + Y + CIN
                    .carryinsel   (3'b000),      // CARRYIN = fabric (tied 0)
                    .carryin      (1'b0),
                    .p            (pcout_chain[j]), .acout(), .bcout(),
                    .pcout        (),
                    .carrycascout (), .multsignout (),
                    .carryout     (), .patterndetect (), .patternbdetect (),
                    .overflow     (), .underflow ()
                );
            end else if (USE_DSP == "yes") begin : g_dsp_rest
                gen_dsp #(
                    .PIPE_A(0), .PIPE_ACASC(0),
                    .PIPE_B(0), .PIPE_BCASC(0),
                    .PIPE_C(0), .PIPE_D(0), .PIPE_AD(0),
                    .PIPE_M(0), .PIPE_P(1), .PIPE_CARRYIN(0),
                    .A_INPUT_SEL("DIRECT"), .B_INPUT_SEL("DIRECT"),
                    .USE_MULT_SEL("MULTIPLY"), .USE_SIMD_SEL("ONE48"),
                    .USE_PATTERN_DETECT_SEL("NO_PATDET")
                ) u_dsp (
                    .clk          (clk),
                    .rst_n        (rst_n),
                    .ce           (advance),
                    .a            (a_ext),
                    .b            (b_ext),
                    .c            (48'sd0),      // unused: Z never selects C here
                    .d            (25'sd0),      // unused: pre-adder bypassed
                    // .acin, .bcin, .carrycascin, .multsignin: intentionally
                    // left unconnected -- cascade-only pins, unused since
                    // A_INPUT/B_INPUT = DIRECT.
                    .pcin         (pcout_chain[j-1]),
                    .inmode       (5'b00000),    // direct mode, no fold TODO: add foldability
                    .opmode       (TAP_OPMODE),
                    .alumode      (4'b0000),     // Z + X + Y + CIN
                    .carryinsel   (3'b000),      // CARRYIN = fabric (tied 0)
                    .carryin      (1'b0),
                    .p            (), .acout(), .bcout(),
                    .pcout        (pcout_chain[j]),
                    .carrycascout (), .multsignout (),
                    .carryout     (), .patterndetect (), .patternbdetect (),
                    .overflow     (), .underflow ()
                );
            end else begin : g_behav
                // behavioral stand-in with matching latency for targets without DSP48E1
                logic signed [SUM_WIDTH-1:0] prod;
                assign prod = {{(SUM_WIDTH-(DATA_WIDTH+COEFF_WIDTH)){1'b0}},
                               $signed(delay_line[2*j]) * $signed(coeffs[j])};
                always_ff @(posedge clk or negedge rst_n) begin
                    if (!rst_n)
                        pcout_chain[j] <= '0;
                    else if (advance)
                        pcout_chain[j] <= (j == 0) ? $signed(prod)
                                                    : ($signed(prod) + pcout_chain[j-1]);
                end
            end
        end
    endgenerate

    //////////////////////////////////////
    // Output collection and re-encoding
    //////////////////////////////////////
    localparam signed [SUM_WIDTH-1:0] ROUND_CONST = (FRAC_BITS > 0) ? (1 <<< (FRAC_BITS-1)) : 0;
    localparam signed [SUM_WIDTH-1:0] SAT_MAX = (1 <<< (DATA_WIDTH-1)) - 1;
    localparam signed [SUM_WIDTH-1:0] SAT_MIN = -(1 <<< (DATA_WIDTH-1));

    logic signed [SUM_WIDTH-1:0] rounded, shifted;
    logic signed [DATA_WIDTH-1:0] saturated;

    always_comb begin
        // need to round the output up to the scale of the output
        rounded = pcout_chain[NUM_TAPS-1] + ROUND_CONST;
        // Then shift out the insignificant bits
        shifted = rounded >>> FRAC_BITS;
        
        // after shifting, if shifting past the size of the output data, set to the minimum or maximum 
        if (shifted > SAT_MAX)      saturated = SAT_MAX[DATA_WIDTH-1:0];
        else if (shifted < SAT_MIN) saturated = SAT_MIN[DATA_WIDTH-1:0];
        else                        saturated = shifted[DATA_WIDTH-1:0];
    end

    always_ff @(posedge clk) begin
        if (!rst_n) data_out <= {1'b1, {(DATA_WIDTH-1){1'b0}}};
        else if (advance) data_out <= {~saturated[DATA_WIDTH-1], saturated[DATA_WIDTH-2:0]};
    end

    
endmodule