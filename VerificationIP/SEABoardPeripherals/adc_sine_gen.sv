////////////////////////////////////////////////
// Module name: adc_sine_gen
// Purpose: Drives adc_if.vin with a noisy sinusoid:
//              vin = OFFSET_V + AMPLITUDE_V * sin(phase) + noise_rms_v * N(0,1)
//          A new value is produced on every rising edge of the ADC clock, one half
//          period before the ADC samples it, so every conversion sees fresh noise.
//
//          - Phase advances with simulated time, so the tone frequency is independent of
//            the ADC clock rate. freq_hz can be changed at runtime without a phase jump.
//          - Noise is Gaussian (Box-Muller) from a built-in xorshift32 generator, so a
//            given SEED reproduces the same run in any simulator.
//          - Only drives vin while `run` is high. Another generator may own vin otherwise.
//
//          Connect: adc_sine_gen #(...) g (.adc(adc_interface), .run(run_signal));
//          Runtime knobs (hierarchical writes): freq_hz, noise_rms_v
////////////////////////////////////////////////
module adc_sine_gen #(
    parameter real OFFSET_V    = 1.0,       // DC level (center of the sine), volts
    parameter real AMPLITUDE_V = 0.6,       // peak amplitude, volts
    parameter real FREQ_HZ     = 10.0e3,    // initial tone frequency
    parameter real NOISE_RMS_V = 0.08,      // initial noise, volts RMS
    parameter int  SEED        = 1
) (
    adc_if      adc,
    input logic run
);

    localparam real PI = 3.14159265358979323846;

    // Runtime-adjustable
    real freq_hz     = FREQ_HZ;
    real noise_rms_v = NOISE_RMS_V;

    ////////////////////////////////////////////////
    // Random numbers
    ////////////////////////////////////////////////
    bit [31:0] rng = (SEED == 0) ? 32'h1 : SEED;      // xorshift32 state, must be non-zero

    function automatic real rand_u();                 // uniform in (0,1)
        rng ^= rng << 13;
        rng ^= rng >> 17;
        rng ^= rng << 5;
        return (real'(rng) + 0.5) / 4294967296.0;
    endfunction

    function automatic real gauss();                  // standard normal
        real u1, u2;
        u1 = rand_u();
        u2 = rand_u();
        return $sqrt(-2.0 * $ln(u1)) * $cos(2.0 * PI * u2);
    endfunction

    ////////////////////////////////////////////////
    // Generator
    ////////////////////////////////////////////////
    real phase    = 0.0;      // radians
    real t_prev   = 0.0;
    real t_now;
    bit  was_running = 0;

    always @(posedge adc.clk) begin
        t_now = $realtime;
        if (run) begin
            if (was_running) begin
                phase = phase + 2.0 * PI * freq_hz * (t_now - t_prev) * 1.0e-9;
                phase = phase - 2.0 * PI * $floor(phase / (2.0 * PI));
            end
            adc.vin = OFFSET_V + AMPLITUDE_V * $sin(phase) + noise_rms_v * gauss();
        end
        was_running = run;
        t_prev = t_now;
    end

endmodule
