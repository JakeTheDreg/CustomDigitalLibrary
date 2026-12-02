////////////////////////////////////////////////
// Module name: gen_addmac
// Author: Jake Bramhall
// Purpose: Wrapper for Xillinx AddMac macro
//          TODO: create lut implementation
//          P = (A + D) * B + C
////////////////////////////////////////////////
module gen_mac #(
    parameter NUM_TAPS = 1,
    parameter PREADD_WIDTH = 25,
    parameter MULTIPLIER_WIDTH = 18,
    parameter P_DATA_WIDTH = PREADD_WIDTH+MULTIPLIER_WIDTH,     // If > 48, will not use a single DSP slice and LUT won't synth at 100MHz 
    parameter USE_DSP = "yes",
    parameter DSP_LATENCY = 1                              // set pipeline latency of DSP48, only available if USE_DSP = "yes"
) (
    input logic clk,
    input logic rst_n,
    input logic [PREADD_WIDTH-1:0] a_data,
    input logic [MULTIPLIER_WIDTH-1:0] b_data,
    input logic [PREADD_WIDTH-1:0] d_data,
    input logic carryin,
    output logic [P_DATA_WIDTH-1:0] p_data
);
    logic dsp_rst = !rst_n;         // reset is active High for DSP slices
    ADDMACC_MACRO #(
        .DEVICE("7SERIES"),                     // Target Device: "7SERIES" 
        .LATENCY(DSP_LATENCY),                  // Desired clock cycle latency, 0-4
        .WIDTH_PREADD(PREADD_WIDTH),            // Pre-adder input width, 1-25
        .WIDTH_MULTIPLIER(MULTIPLIER_WIDTH),    // Multiplier input width, 1-18
        .WIDTH_PRODUCT(P_DATA_WIDTH)            // MACC output width, 1-48
    ) ADDMACC_MACRO_inst (
        .PRODUCT(p_data),                       // MACC result output, width defined by WIDTH_PRODUCT parameter
        .CARRYIN(carryin),                      // 1-bit carry-in input
        .CLK(clk),                              // 1-bit clock input
        .CE(1),                                 // 1-bit clock enable input
        .LOAD(1),                               // 1-bit accumulator load input
        .LOAD_DATA(c_data),                     // Accumulator load data input, width defined by WIDTH_PRODUCT parameter
        .MULTIPLIER(b_data),                    // Multiplier data input, width defined by WIDTH_MULTIPLIER parameter
        .PREADD2(d_data),                       // Preadder data input, width defined by WIDTH_PREADD parameter
        .PREADD1(a_data),                       // Preadder data input, width defined by WIDTH_PREADD parameter
        .RST(dsp_rst)                           // 1-bit active high synchronous reset
    );
    
endmodule