////////////////////////////////////////////////
// Module name: adc_dc_gen
// Purpose: Holds adc_if.vin at a constant level while `run` is high. This is the input
//          for the static (control-path) test. The level can be changed at runtime
//          through level_v and is applied immediately while running.
//
//          Connect: adc_dc_gen #(.LEVEL_V(1.0)) g (.adc(adc_interface), .run(run_signal));
////////////////////////////////////////////////
module adc_dc_gen #(
    parameter real LEVEL_V = 1.0
) (
    adc_if      adc,
    input logic run
);

    real level_v = LEVEL_V;

    always @(run, level_v) begin
        if (run) adc.vin = level_v;
    end

endmodule
