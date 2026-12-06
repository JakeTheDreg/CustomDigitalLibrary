////////////////////////////////////////////////
// Interface name: dac_if
// Purpose: Simulation model of a DACx311-family DAC (DAC5311 = 8 bit, DAC6311 = 10 bit,
//          DAC7311 = 12 bit) with a parameterizable resolution. Decodes the serial frame
//          the FPGA sends and exposes the resulting output voltage as a real (`vout`).
//
//          Behavior (DACx311 datasheet):
//            - SYNC falling edge starts a write; DIN is clocked in on each SCLK FALLING edge
//            - 16-bit frame, MSB first: PD1 PD0 | WIDTH data bits | (14-WIDTH) don't-care bits
//            - the DAC updates on the 16th falling edge
//            - SYNC rising before the 16th falling edge is an interrupt: the write is ignored
//            - vout = AVDD * code / 2^WIDTH (supply is the reference); power-on state is 0 V
//            - PD: 00 normal, 01 1k to GND, 10 100k to GND, 11 Hi-Z. In any power-down mode
//              vout reads 0.0 and `pd` / `hiz` show the mode. The DAC register is only
//              loaded by normal-mode frames, so it is unaffected while powered down.
//
//          Checks (warnings, counted in timing_errors / frames_aborted):
//            SCLK cycle time (t1), SYNC high time (t8), 16th SCLK fall to SYNC fall (t9),
//            frame length, X/Z on DIN, and DIN setup/hold around the falling edge.
//
//          AVDD defaults to 3.3 V: set it to your board's DAC supply. T_SETUP / T_HOLD are
//          taken from the DAC8x311 sister-part timing table. Check them against the
//          DAC7311 Timing Requirements before trusting setup/hold warnings.
////////////////////////////////////////////////
interface dac_if #(
    parameter int  WIDTH   = 12,
    parameter real AVDD    = 3.3,
    parameter real T_SETUP = 5.0,     // ns, DIN valid before SCLK falling edge
    parameter real T_HOLD  = 4.5      // ns, DIN held after SCLK falling edge
) (
    input logic sclk,                 // from FPGA. Board name DAC_SCLK
    input logic din,                  // from FPGA. Board name DAC_DIN
    input logic sync_n                // from FPGA. Board name DAC_SYNC
);

    localparam int  FRAME_BITS = 16;
    localparam real T1_MIN = (AVDD <= 3.6) ? 50.0 : 20.0;   // ns, SCLK cycle time
    localparam real T8_MIN = (AVDD <= 3.6) ? 50.0 : 20.0;   // ns, SYNC high time
    localparam real T9_MIN = 100.0;                         // ns, 16th SCLK fall to SYNC fall

    // Observable state
    real              vout = 0.0;
    logic [WIDTH-1:0] code = '0;
    logic [1:0]       pd   = 2'b00;
    bit               hiz  = 0;
    int               frames_ok      = 0;
    int               frames_aborted = 0;
    int               timing_errors  = 0;
    event             frame_done;                 // fires when a valid frame is applied

    // Internal state
    logic [FRAME_BITS-1:0] shift = '0;
    int  bit_count    = 0;
    bit  extra_warned = 0;
    real t_sync_rise  = -1.0e9;
    real t_sclk_fall  = -1.0e9;
    real t_din_chg    = -1.0e9;
    real t_frame_end  = -1.0e9;

    task automatic wait_frame();
        @(frame_done);
    endtask

    // SYNC falling edge: start of a write sequence
    always @(negedge sync_n) begin
        if ($realtime - t_sync_rise < T8_MIN) begin
            timing_errors++;
            $warning("[dac_if] SYNC high time %0.1f ns < %0.1f ns (t8)", $realtime - t_sync_rise, T8_MIN);
        end
        if ($realtime - t_frame_end < T9_MIN) begin
            timing_errors++;
            $warning("[dac_if] 16th SCLK fall to SYNC fall %0.1f ns < %0.1f ns (t9)", $realtime - t_frame_end, T9_MIN);
        end
        bit_count    = 0;
        extra_warned = 0;
        shift        = '0;
    end

    // SYNC rising edge: end of sequence, or an interrupt if the frame was incomplete
    always @(posedge sync_n) begin
        t_sync_rise = $realtime;
        if (bit_count != 0 && bit_count < FRAME_BITS) begin
            frames_aborted++;
            $warning("[dac_if] SYNC rose after %0d of %0d falling edges, write ignored", bit_count, FRAME_BITS);
        end
        bit_count = 0;
    end

    // DIN is sampled on SCLK falling edges while SYNC is low
    always @(negedge sclk) begin
        if (sync_n === 1'b0) begin
            if (bit_count >= 1 && $realtime - t_sclk_fall < T1_MIN) begin
                timing_errors++;
                $warning("[dac_if] SCLK cycle time %0.1f ns < %0.1f ns (t1)", $realtime - t_sclk_fall, T1_MIN);
            end
            if ($realtime - t_din_chg < T_SETUP) begin
                timing_errors++;
                $warning("[dac_if] DIN changed %0.1f ns before SCLK fall, setup is %0.1f ns", $realtime - t_din_chg, T_SETUP);
            end
            t_sclk_fall = $realtime;

            if (bit_count < FRAME_BITS) begin
                shift = {shift[FRAME_BITS-2:0], din};
                bit_count++;
                if (bit_count == FRAME_BITS) begin
                    t_frame_end = $realtime;
                    if ($isunknown(shift)) begin
                        $error("[dac_if] frame contains X/Z bits (%b), ignored", shift);
                    end else begin
                        pd  = shift[15:14];
                        hiz = (pd == 2'b11);
                        if (pd == 2'b00) begin
                            code = shift[13 -: WIDTH];
                            vout = AVDD * real'(code) / (2.0 ** WIDTH);
                        end else begin
                            vout = 0.0;
                        end
                        frames_ok++;
                        -> frame_done;
                    end
                end
            end else if (!extra_warned) begin
                extra_warned = 1;
                $warning("[dac_if] more than %0d SCLK falling edges in one SYNC low period", FRAME_BITS);
            end
        end
    end

    // DIN hold check: DIN must not change too soon after a falling edge
    always @(din) begin
        if (sync_n === 1'b0 && $realtime - t_sclk_fall < T_HOLD) begin
            timing_errors++;
            $warning("[dac_if] DIN changed %0.1f ns after SCLK fall, hold is %0.1f ns", $realtime - t_sclk_fall, T_HOLD);
        end
        t_din_chg = $realtime;
    end

endinterface
