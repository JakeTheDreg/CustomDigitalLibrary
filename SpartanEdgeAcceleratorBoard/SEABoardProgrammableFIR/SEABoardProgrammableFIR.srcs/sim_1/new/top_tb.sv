`timescale 1ns / 1ns

import qspi_pkg::*;

module top_tb();

    localparam ADC_WIDTH    = 8;
    localparam DAC_WIDTH    = 12;
    localparam NUM_TAPS     = 20;
    localparam SCLK_PERIOD  = 200;                  // ns -> 5 MHz
    localparam [3:0] CMD_WRITE    = 4'h1;
    localparam [7:0] CONTROL_ADDR = 8'h00;
    localparam [7:0] COEFF_BASE   = 8'h10;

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
        .VREF_LOW(0.0),
        .VREF_HIGH(2.0),
        .MODEL_OUTPUT_TIMING(0)
    ) adc_interface (
        .clk(adc_clk),
        .en_n(adc_en_n),
        .data(adc_data)
    );

    logic dac_clk, dac_data, dac_sync_n;
    dac_if #(
        .WIDTH(DAC_WIDTH),
        .AVDD(3.3),
        .T_SETUP(0),
        .T_HOLD(0)
    ) dac_interface (
        .sclk(dac_clk),
        .din(dac_data),
        .sync_n(dac_sync_n)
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
    // Monitors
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

    always @(dac_interface.frame_done)
        $display("[%0t] DAC frame: pd=%0b code=%0d vout=%f V", $time, dac_interface.pd, dac_interface.code, dac_interface.vout);

    ////////////////////////////////////////////////
    // Helpers
    ////////////////////////////////////////////////
    int errors = 0;

    function automatic logic [15:0] coeff_val(int i);
        return 16'(32 + 2*i);
    endfunction

    task automatic write_reg(input logic [7:0] addr, input logic [15:0] data, input logic [3:0] cmd = CMD_WRITE);
        qspi_interface.send_data(.cmd(cmd), .addr(addr), .data(data), .sclk_period(SCLK_PERIOD));
    endtask

    task automatic check_taps(input bit expect_loaded, input string tag);
        logic [15:0] exp_val;
        for (int i = 0; i < NUM_TAPS; i++) begin
            exp_val = expect_loaded ? coeff_val(i) : 16'h0000;
            if (dut.coeffs_to_taps[i] !== exp_val) begin
                errors++;
                $error("[%s] tap %0d = %h, expected %h", tag, i, dut.coeffs_to_taps[i], exp_val);
            end
        end
    endtask

    ////////////////////////////////////////////////
    // Test
    ////////////////////////////////////////////////
    initial begin : test
        wait (rst_n === 1'b1);
        wait (dut.clk_locked === 1'b1);             // PLL lock is not instantaneous
        repeat (20) @(posedge dut.sys_clk);

        adc_interface.set_vin(1.0);                 // mid-scale for a 0-2 V range

        // load the shadow bank
        for (int i = 0; i < NUM_TAPS; i++) write_reg(COEFF_BASE + i, coeff_val(i));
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
        #50_000;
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

        if (errors == 0) $display("PASS");
        else             $display("FAIL: %0d errors", errors);
        $finish;
    end

endmodule
