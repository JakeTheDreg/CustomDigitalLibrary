`timescale 1ns / 1ps
////////////////////////////////////////////////
// Interface name: adc_if
// Purpose: Simulation model of an ADC1173-style pipelined ADC with parameterizable
//          resolution. Drive the analog input in volts (real) through `vin` or set_vin().
//
//          Behavior (ADC1173 datasheet):
//            - VIN is sampled on the FALLING edge of clk
//            - straight-binary output, quantized between VREF_LOW and VREF_HIGH, clamped
//            - pipeline latency 2.5 clocks = LATENCY_EDGES (3) rising edges after the sample
//            - after each rising edge, the old data is held for T_OH, is X until T_OD,
//              then the new data is valid
//            - data is tri-stated while en_n is high (OE pin, active low)
//            - warns if clk runs faster than MAX_CLK_MHZ
//
//          Not modeled: OE enable/disable delays (tEN/tDIS), noise, INL/DNL, jitter.
//          Set MODEL_OUTPUT_TIMING = 0 to get clean data (no X window) while debugging logic.
//
//          Defaults VREF_LOW/VREF_HIGH (0 V / 2 V) are placeholders: set them to the
//          reference range your board actually applies.
////////////////////////////////////////////////
interface adc_if #(
    parameter int  WIDTH               = 8,
    parameter real VREF_LOW            = 0.0,
    parameter real VREF_HIGH           = 2.0,
    parameter int  LATENCY_EDGES       = 3,       // must be >= 2
    parameter real T_OH                = 15.0,    // ns, output hold after CLK rise
    parameter real T_OD                = 28.0,    // ns, output delay after CLK rise (max)
    parameter real MAX_CLK_MHZ         = 15.0,    // guaranteed max conversion rate
    parameter bit  MODEL_OUTPUT_TIMING = 1
) (
    input  logic            clk,      // from FPGA. Board name ADC_CLK
    input  logic            en_n,     // from FPGA. Board name ADC_EN (ADC OE, active low)
    output wire [WIDTH-1:0] data      // to FPGA.   Board name ADC_D*
);

    localparam real     LSB      = (VREF_HIGH - VREF_LOW) / (2.0 ** WIDTH);
    localparam longint  MAX_CODE = (64'd1 << WIDTH) - 1;

    // Analog input in volts. Test generators write this.
    real vin = 0.0;

    ////////////////////////////////////////////////
    // Conversion helpers (callable from the testbench)
    ////////////////////////////////////////////////
    function automatic logic [WIDTH-1:0] volts_to_code(real v);
        real    scaled;
        longint code;
        if (v != v) return 'x;                          // NaN in -> unknown out
        scaled = (v - VREF_LOW) / LSB;
        if (scaled <= 0.0)               code = 0;
        else if (scaled >= 2.0 ** WIDTH) code = MAX_CODE;
        else                             code = longint'($floor(scaled));
        return code[WIDTH-1:0];
    endfunction

    // Center of the code's bin, in volts. NaN if the code has X/Z bits.
    function automatic real code_to_volts(logic [WIDTH-1:0] code);
        if ($isunknown(code)) return $bitstoreal(64'h7FF8_0000_0000_0000);
        return VREF_LOW + (real'(code) + 0.5) * LSB;
    endfunction

    task automatic set_vin(real v);
        vin = v;
    endtask

    ////////////////////////////////////////////////
    // Converter core
    ////////////////////////////////////////////////
    logic [WIDTH-1:0] cap = '0;                    // sample captured on the falling edge
    logic [WIDTH-1:0] pipe [LATENCY_EDGES-1];      // stages between cap and the output
    logic [WIDTH-1:0] next_code;
    logic [WIDTH-1:0] data_int = '0;

    initial for (int i = 0; i < LATENCY_EDGES-1; i++) pipe[i] = '0;

    always @(negedge clk) cap <= volts_to_code(vin);

    always @(posedge clk) begin
        next_code = pipe[LATENCY_EDGES-2];
        for (int i = LATENCY_EDGES-2; i > 0; i--) pipe[i] = pipe[i-1];
        pipe[0] = cap;
        if (MODEL_OUTPUT_TIMING) begin
            #(T_OH)        data_int = 'x;
            #(T_OD - T_OH) data_int = next_code;
        end else begin
            data_int = next_code;
        end
    end

    // OE is active low; X on en_n propagates as X
    assign data = (en_n === 1'b0) ? data_int :
                  (en_n === 1'b1) ? {WIDTH{1'bz}} : {WIDTH{1'bx}};

    ////////////////////////////////////////////////
    // Clock rate check
    ////////////////////////////////////////////////
    real t_now;
    real t_prev = -1.0;
    bit  rate_warned = 0;
    always @(posedge clk) begin
        t_now = $realtime;
        if (!rate_warned && t_prev >= 0.0 && (t_now - t_prev) < 1000.0 / MAX_CLK_MHZ) begin
            rate_warned = 1;
            $warning("[adc_if] clk period %0.1f ns exceeds the %0.1f MHz guaranteed max conversion rate (datasheet lists 20 MHz typical). Further occurrences suppressed.",
                     t_now - t_prev, MAX_CLK_MHZ);
        end
        t_prev = t_now;
    end

endinterface
