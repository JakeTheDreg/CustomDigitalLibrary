`timescale 1ns / 1ns

import qspi_pkg::*;

module top_tb();

    ////////////////////////////////////////////////
    // Test selection
    ////////////////////////////////////////////////
    // Choose with +TEST=static or +TEST=lowpass. DEFAULT_TEST is used when no plusarg is given.
    // Vivado: Settings > Simulation > xsim.simulate.xsim.more_options = -testplusarg TEST=lowpass
    localparam string DEFAULT_TEST = "lowpass";

    ////////////////////////////////////////////////
    // Configuration
    ////////////////////////////////////////////////
    localparam real PI = 3.14159265358979323846;

    localparam ADC_WIDTH   = 8;
    localparam DAC_WIDTH   = 12;
    localparam NUM_TAPS    = 20;
    localparam bit  ADC_OUTPUT_TIMING = 1;         // 0 = no X window on ADC data (for A/B debug)
    localparam real ADC_VREF_LOW  = 0.0;
    localparam real ADC_VREF_HIGH = 2.0;
    localparam real DAC_AVDD      = 3.3;
    localparam SCLK_PERIOD = 200;                  // ns -> 5 MHz
    localparam [3:0] CMD_WRITE    = 4'h1;
    localparam [7:0] CONTROL_ADDR = 8'h00;
    localparam [7:0] COEFF_BASE   = 8'h10;

    // Input levels (volts). MID_V is the static test level and the sine's DC offset.
    localparam real MID_V       = 1.0;
    localparam real SIG_AMP_V   = 0.6;
    localparam real NOISE_RMS_V = 0.08;

    // Low-pass test
    localparam real LP_CUTOFF         = 0.05;      // cutoff, cycles per filter sample
    localparam int  SAMPLES_PER_CYCLE = 100;       // DAC frames per sine cycle
    localparam int  NUM_CYCLES        = 8;         // cycles recorded
    localparam int  WARMUP_FRAMES     = 40;        // DC frames before measuring the frame rate
    localparam int  SETTLE_FRAMES     = 60;        // frames after switching to the sine, not recorded
    localparam real PASS_FRACTION     = 0.6;       // measured noise reduction must reach this share of ideal
    localparam string CSV_FILE        = "lowpass_result.csv";

    logic clk;
    logic rst_n;

    ////////////////////////////////////////////////
    // Interfaces
    ////////////////////////////////////////////////
    qspi_t qspi_bus;
    qspi_if qspi_interface (
        .bus(qspi_bus)
    );

    logic adc_clk, adc_en_n;
    wire [ADC_WIDTH-1:0] adc_data;
    adc_if #(
        .WIDTH(ADC_WIDTH),
        .VREF_LOW(ADC_VREF_LOW),
        .VREF_HIGH(ADC_VREF_HIGH),
        .MODEL_OUTPUT_TIMING(ADC_OUTPUT_TIMING)
    ) adc_interface (
        .clk(adc_clk),
        .en_n(adc_en_n),
        .data(adc_data)
    );

    logic dac_clk, dac_data, dac_sync_n;
    dac_if #(
        .WIDTH(DAC_WIDTH),
        .AVDD(DAC_AVDD)
    ) dac_interface (
        .sclk(dac_clk),
        .din(dac_data),
        .sync_n(dac_sync_n)
    );

    ////////////////////////////////////////////////
    // ADC input generators (only one is run at a time)
    ////////////////////////////////////////////////
    logic dc_run   = 0;
    logic sine_run = 0;

    adc_dc_gen #(
        .LEVEL_V(MID_V)
    ) dc_gen (
        .adc(adc_interface),
        .run(dc_run)
    );

    adc_sine_gen #(
        .OFFSET_V(MID_V),
        .AMPLITUDE_V(SIG_AMP_V),
        .NOISE_RMS_V(NOISE_RMS_V),
        .SEED(12345)
    ) sine_gen (
        .adc(adc_interface),
        .run(sine_run)
    );

    ////////////////////////////////////////////////
    // DUT
    ////////////////////////////////////////////////
    top #(
        .ADC_DATA_WIDTH(ADC_WIDTH)
    ) dut (
        .clk(clk),                          // 100MHz board clock
        .rst_n(rst_n),
        .enable(1'b1),
        .esp32_spi_clk(qspi_bus.sclk),
        .esp32_d(qspi_bus.mosi),
        .esp32_q(qspi_bus.miso),
        .esp32_wp(qspi_bus.wp),
        .esp32_hd(qspi_bus.hd),
        .esp32_cs_n(qspi_bus.csb),
        .adc_data(adc_data),
        .adc_en_n(adc_en_n),
        .adc_clk(adc_clk),
        .dac_clk(dac_clk),
        .dac_data(dac_data),
        .dac_sync_n(dac_sync_n)
    );

    ////////////////////////////////////////////////
    // Clock and reset
    ////////////////////////////////////////////////
    initial begin : clk_gen
        clk = 0;
        forever #5 clk = !clk;              // 100MHz
    end

    initial begin : rst_gen
        qspi_interface.reset();             // drive CS/SCLK idle from t=0
        rst_n = 0;
        #100;
        rst_n = 1;
    end

    ////////////////////////////////////////////////
    // Monitors and DAC recorder
    ////////////////////////////////////////////////
    logic [3:0] monitor_cmd;
    logic [7:0] monitor_addr;
    logic [15:0] monitor_data;
    initial begin : qspi_monitor
        forever begin
            qspi_interface.monitor(.cmd(monitor_cmd), .addr(monitor_addr), .data(monitor_data));
            $display("[%0t] QSPI transaction: cmd=%0h, addr=%0h, data=%0h", $time, monitor_cmd, monitor_addr, monitor_data);
        end
    end

    bit  verbose_dac = 1;                   // print every DAC frame (the low-pass test turns this off)
    bit  recording   = 0;
    real t_q[$];                            // recorded DAC frame times (ns)
    real y_q[$];                            // recorded DAC output (V)
    real vin_q[$];                          // ADC analog input at the same instants (V)

    always @(dac_interface.frame_done) begin
        if (verbose_dac)
            $display("[%0t] DAC frame: pd=%0b code=%0d vout=%f V", $time, dac_interface.pd, dac_interface.code, dac_interface.vout);
        if (recording) begin
            t_q.push_back($realtime);
            y_q.push_back(dac_interface.vout);
            vin_q.push_back(adc_interface.vin);
        end
    end

    ////////////////////////////////////////////////
    // Helpers
    ////////////////////////////////////////////////
    int errors = 0;
    logic [15:0] coeff_set [NUM_TAPS];      // coefficients the current test intends to load

    task automatic write_reg(input logic [7:0] addr, input logic [15:0] data, input logic [3:0] cmd = CMD_WRITE);
        qspi_interface.send_data(.cmd(cmd), .addr(addr), .data(data), .sclk_period(SCLK_PERIOD));
    endtask

    task automatic load_coeffs();
        for (int i = 0; i < NUM_TAPS; i++) write_reg(COEFF_BASE + i, coeff_set[i]);
    endtask

    task automatic check_taps(input bit expect_loaded, input string tag);
        logic [15:0] exp_val;
        for (int i = 0; i < NUM_TAPS; i++) begin
            exp_val = expect_loaded ? coeff_set[i] : 16'h0000;
            if (dut.coeffs_to_taps[i] !== exp_val) begin
                errors++;
                $error("[%s] tap %0d = %h, expected %h", tag, i, dut.coeffs_to_taps[i], exp_val);
            end
        end
    endtask

    // Debug: one-line view of every stage from reset to the DAC pin
    task automatic snapshot(input string tag);
        $display("[%0t] SNAP %s: sys_rst_n=%b datapath_rst_n=%b pipeline_enable=%b | adc_en_n=%b adc_clk=%b adc_bus=%b adc_core=%b | adc_2_filter=%b adc_valid=%b filter_ready=%b | filter_valid=%b filter_2_dac=%b dac_ready=%b | dac_sync_n=%b dac_data=%b",
                 $time, tag, dut.sys_rst_n, dut.datapath_rst_n, dut.pipeline_enable,
                 adc_en_n, adc_clk, adc_data, adc_interface.data_int,
                 dut.adc_2_filter_data, dut.adc_data_valid, dut.filter_ready,
                 dut.filter_data_valid, dut.filter_2_dac_data, dut.dac_ready,
                 dac_sync_n, dac_data);
    endtask

    task automatic report_sys_clk_period();
        time t0, t1;
        @(posedge dut.sys_clk); t0 = $time;
        @(posedge dut.sys_clk); t1 = $time;
        $display("[%0t] sys_clk period = %0d ns", $time, t1 - t0);
    endtask

    task automatic finish_test();
        if (errors == 0) $display("PASS");
        else             $display("FAIL: %0d errors", errors);
        $finish;
    endtask

    ////////////////////////////////////////////////
    // Test: static (control path + DC input)
    ////////////////////////////////////////////////
    task automatic test_static();
        for (int i = 0; i < NUM_TAPS; i++) coeff_set[i] = 16'(32 + 2*i);
        dc_gen.level_v = MID_V;                     // mid-scale for a 0-2 V range
        dc_run = 1;

        // load the shadow bank
        load_coeffs();
        check_taps(0, "before commit");             // shadow writes must not reach the taps

        // frames that must be ignored
        write_reg(COEFF_BASE, 16'hFFFF, 4'h0);      // wrong command
        write_reg(COEFF_BASE + NUM_TAPS, 16'hFFFF); // first address past the last coefficient
        write_reg(8'hFF, 16'hFFFF);                 // far out of range

        // enable + commit
        write_reg(CONTROL_ADDR, 16'h0006);
        repeat (20) @(posedge dut.sys_clk);
        check_taps(1, "after commit");
        if (dut.enable_filter !== 1'b1) begin
            errors++;
            $error("enable_filter not set after control write");
        end

        // let the datapath run
        snapshot("after commit");
        #5_000;
        snapshot("5us after enable");
        #45_000;
        snapshot("50us after enable");
        $display("[%0t] ADC vin=%f V -> code=%0d. DAC vout=%f V, frames_ok=%0d, aborted=%0d, timing_errors=%0d",
                 $time, adc_interface.vin, adc_interface.volts_to_code(adc_interface.vin),
                 dac_interface.vout, dac_interface.frames_ok, dac_interface.frames_aborted,
                 dac_interface.timing_errors);

        // soft reset
        write_reg(CONTROL_ADDR, 16'h0001);
        repeat (20) @(posedge dut.sys_clk);
        check_taps(0, "after soft reset");
        if (dut.enable_filter !== 1'b0) begin
            errors++;
            $error("enable_filter still set after soft reset");
        end
        dc_run = 0;
    endtask

    ////////////////////////////////////////////////
    // Test: lowpass (noisy sinusoid in, smoothed sinusoid out)
    ////////////////////////////////////////////////
    real lp_noise_reduction;                // ideal white-noise reduction of the designed taps (x)

    // Hamming-windowed sinc, quantized to Q0.15 and trimmed so the taps sum to exactly 1.0
    task automatic design_lowpass();
        real h [NUM_TAPS];
        real m, sinc, win, sum, c, ng;
        int  q [NUM_TAPS];
        int  qsum;

        sum = 0.0;
        for (int n = 0; n < NUM_TAPS; n++) begin
            m    = n - (NUM_TAPS - 1) / 2.0;
            sinc = (m == 0.0) ? 2.0 * LP_CUTOFF : $sin(2.0 * PI * LP_CUTOFF * m) / (PI * m);
            win  = 0.54 - 0.46 * $cos(2.0 * PI * n / (NUM_TAPS - 1));
            h[n] = sinc * win;
            sum += h[n];
        end

        qsum = 0;
        for (int n = 0; n < NUM_TAPS; n++) begin
            q[n] = $rtoi($floor(h[n] / sum * 32768.0 + 0.5));
            qsum += q[n];
        end
        q[NUM_TAPS/2] += (32768 - qsum);        // rounding error goes into a center tap

        ng = 0.0;
        for (int n = 0; n < NUM_TAPS; n++) begin
            coeff_set[n] = q[n][15:0];
            c = q[n] / 32768.0;
            ng += c * c;
        end
        lp_noise_reduction = 1.0 / $sqrt(ng);
    endtask

    // Average time between DAC frames over n frames
    task automatic measure_frame_period(input int n, output real period_ns);
        real t_first, t_last;
        dac_interface.wait_frame();
        t_first = $realtime;
        repeat (n) dac_interface.wait_frame();
        t_last = $realtime;
        period_ns = (t_last - t_first) / n;
    endtask

    function automatic real det3(real a11, a12, a13, a21, a22, a23, a31, a32, a33);
        return a11 * (a22 * a33 - a23 * a32)
             - a12 * (a21 * a33 - a23 * a31)
             + a13 * (a21 * a32 - a22 * a31);
    endfunction

    // Least-squares fit of y = a*sin(w*t) + b*cos(w*t) + dc over the recorded DAC frames.
    // Uses the real frame timestamps, so uneven frame spacing does not matter.
    // t is measured from the first recorded frame; w is in rad/ns.
    function automatic void fit_tone(input real w, output real a, output real b, output real dc, output real resid_rms);
        real ss, sc, s1, cc, c1, n, ys, yc, y1;
        real s, c, t, y, t0, d, e, sq;
        n  = t_q.size();
        t0 = t_q[0];
        ss = 0; sc = 0; s1 = 0; cc = 0; c1 = 0; ys = 0; yc = 0; y1 = 0;
        for (int i = 0; i < t_q.size(); i++) begin
            t = t_q[i] - t0;
            y = y_q[i];
            s = $sin(w * t);
            c = $cos(w * t);
            ss += s * s;  sc += s * c;  s1 += s;
            cc += c * c;  c1 += c;
            ys += y * s;  yc += y * c;  y1 += y;
        end
        d  = det3(ss, sc, s1,  sc, cc, c1,  s1, c1, n);
        a  = det3(ys, sc, s1,  yc, cc, c1,  y1, c1, n) / d;
        b  = det3(ss, ys, s1,  sc, yc, c1,  s1, y1, n) / d;
        dc = det3(ss, sc, ys,  sc, cc, yc,  s1, c1, y1) / d;
        sq = 0;
        for (int i = 0; i < t_q.size(); i++) begin
            t  = t_q[i] - t0;
            e  = y_q[i] - (a * $sin(w * t) + b * $cos(w * t) + dc);
            sq += e * e;
        end
        resid_rms = $sqrt(sq / n);
    endfunction

    task automatic test_lowpass();
        real t_s, f_sig, w, fa, fb, fdc, r_out, a_out, nsr_in, nsr_out, measured, dac_lsb, t0;
        int  fd;

        verbose_dac = 0;

        design_lowpass();
        $write("Low-pass coefficients (Q0.15):");
        for (int n = 0; n < NUM_TAPS; n++) $write(" %0d", $signed(coeff_set[n]));
        $write("\n");
        $display("Ideal white-noise reduction for these taps: %0.2fx (%0.1f dB)",
                 lp_noise_reduction, 20.0 * $log10(lp_noise_reduction));

        // load coefficients and enable while a DC level is applied
        dc_gen.level_v = MID_V;
        dc_run = 1;
        load_coeffs();
        write_reg(CONTROL_ADDR, 16'h0006);          // enable + commit
        repeat (20) @(posedge dut.sys_clk);
        check_taps(1, "lowpass coefficients");
        snapshot("lowpass enabled");

        // steady state on DC, then measure how fast the pipeline produces DAC frames
        repeat (WARMUP_FRAMES) dac_interface.wait_frame();
        measure_frame_period(32, t_s);
        f_sig = 1.0e9 / (t_s * SAMPLES_PER_CYCLE);
        $display("DAC frame period %0.1f ns -> sine at %0.3f kHz (%0d frames per cycle)",
                 t_s, f_sig / 1.0e3, SAMPLES_PER_CYCLE);

        // switch to the noisy sinusoid. It starts at the DC level, so there is no step.
        sine_gen.freq_hz = f_sig;
        sine_run = 1;
        dc_run   = 0;
        repeat (SETTLE_FRAMES) dac_interface.wait_frame();

        // record
        t_q.delete();
        y_q.delete();
        vin_q.delete();
        recording = 1;
        repeat (NUM_CYCLES * SAMPLES_PER_CYCLE) dac_interface.wait_frame();
        recording = 0;
        sine_run  = 0;

        if (t_q.size() < (NUM_CYCLES * SAMPLES_PER_CYCLE) / 2) begin
            errors++;
            $error("only %0d DAC frames recorded", t_q.size());
            return;
        end

        // fit and score
        w = 2.0 * PI * f_sig * 1.0e-9;
        fit_tone(w, fa, fb, fdc, r_out);
        a_out = $sqrt(fa * fa + fb * fb);

        fd = $fopen(CSV_FILE, "w");
        if (fd != 0) begin
            t0 = t_q[0];
            $fdisplay(fd, "time_ns,adc_vin_v,dac_vout_v,fit_v");
            for (int i = 0; i < t_q.size(); i++)
                $fdisplay(fd, "%0f,%0f,%0f,%0f", t_q[i], vin_q[i], y_q[i],
                          fa * $sin(w * (t_q[i] - t0)) + fb * $cos(w * (t_q[i] - t0)) + fdc);
            $fclose(fd);
            $display("Wrote %0d frames to %s", t_q.size(), CSV_FILE);
        end

        dac_lsb = DAC_AVDD / (2.0 ** DAC_WIDTH);
        if (!(a_out >= 16.0 * dac_lsb)) begin
            errors++;
            $error("output tone amplitude %f V is too small (stuck or X output?)", a_out);
        end else begin
            nsr_in   = NOISE_RMS_V / SIG_AMP_V;
            nsr_out  = r_out / a_out;
            measured = nsr_in / nsr_out;
            $display("Output tone: amplitude %0.4f V, offset %0.4f V, residual %0.5f V rms",
                     a_out, fdc, r_out);
            $display("Noise/signal: input %0.4f, output %0.4f -> %0.2fx better (%0.1f dB), ideal %0.2fx",
                     nsr_in, nsr_out, measured, 20.0 * $log10(measured), lp_noise_reduction);
            if (!(measured >= PASS_FRACTION * lp_noise_reduction)) begin
                errors++;
                $error("noise reduction %0.2fx is below %0.0f%% of the ideal %0.2fx",
                       measured, PASS_FRACTION * 100.0, lp_noise_reduction);
            end
        end
        $display("DAC checks: frames_ok=%0d aborted=%0d timing_errors=%0d",
                 dac_interface.frames_ok, dac_interface.frames_aborted, dac_interface.timing_errors);
    endtask

    ////////////////////////////////////////////////
    // Test runner
    ////////////////////////////////////////////////
    string test_name;

    initial begin : test_main
        if (!$value$plusargs("TEST=%s", test_name)) test_name = DEFAULT_TEST;
        $display("[%0t] Running test '%s'", $time, test_name);

        fork
            begin : watchdog
                #((test_name == "lowpass") ? 200_000_000 : 1_000_000);
                errors++;
                $error("watchdog timeout");
                finish_test();
            end
        join_none

        wait (rst_n === 1'b1);
        wait (dut.clk_locked === 1'b1);             // PLL lock is not instantaneous
        repeat (20) @(posedge dut.sys_clk);
        report_sys_clk_period();
        snapshot("after lock");

        if      (test_name == "static")  test_static();
        else if (test_name == "lowpass") test_lowpass();
        else begin
            errors++;
            $error("Unknown test '%s'. Use +TEST=static or +TEST=lowpass", test_name);
        end

        finish_test();
    end

endmodule
