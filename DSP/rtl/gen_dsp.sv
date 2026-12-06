////////////////////////////////////////////////////////////////////////////////
// Module: gen_dsp
// Author: Jake Bramhall
// Purpose: DSP48E1 (7 series: Artix-7 / Kintex-7 / Virtex-7 / Spartan-7)
// Reference:   UG479, "7 Series DSP48E1 Slice User Guide" (v1.10, 2018-03-27)
// =============================================================================
//
// Summary
// -------
// General-purpose DSP48E1 wrapper intended for a programmable FIR filter
// (or any MACC-based datapath) where the tap coefficients, filter length,
// and fold/direct mode must be changed at RUNTIME from a regmap, without
// re-synthesizing the design. To support that, this wrapper always enables
// the pre-adder path (USE_DPORT = "TRUE") and exposes every port that
// UG479 defines as dynamically controllable. Every value that UG479
// defines as a synthesis-time ATTRIBUTE is instead exposed here as a
// Verilog parameter with a fixed, sensible default for a pipelined
// MACC/FIR-tap use case (three input/output pipeline stages, all
// registers enabled per UG479 "Designing for Performance").
//
////////////////////////////////////////////////////////////////////////////////
// CHANGEABLE AT RUNTIME
////////////////////////////////////////////////////////////////////////////////
// These are ordinary logic inputs to this module. Because INMODEREG,
// ALUMODEREG, OPMODEREG, and CARRYINSELREG are all fixed to 1 below,
// changing any of these on one clock edge (subject to the matching CE)
// takes effect glitch-free on the next PCLK edge. Source table 2-2
//
//   a, b, c, d   : data operands (tap sample(s), coefficient, etc.)
//   pcin, acin, bcin : cascade-in from an upstream gen_dsp instance
//   inmode[4:0]        : selects pre-adder function & A/B register mux.
//
//   THIS is the fold/no-fold switch:
//                            INMODE[0]   : select A1 vs A2 register
//                                          (pipeline alignment only)
//                            INMODE[1]   : force pre-adder A input to 0
//                                          (use for an unpaired center tap
//                                          in an odd-length folded filter --
//                                          degenerates AD to D alone)
//                            INMODE[2]   : 0 = does not use preadder, "direct mode"
//                                          1 = uses preadder for folded/symmetrical
//                            INMODE[3]   : 0 = pre-adder does D+A,
//                                          1 = pre-adder does D-A
//                                          (add for symmetric coefficients,
//                                          subtract for antisymmetric /
//                                          Hilbert-type coefficients)
//                            INMODE[4]   : select B1 vs B2 register
//                                          (pipeline alignment only)
//
//                          See Table 2-5 / Table 2-6 of UG479 for the full
//                          encoding. USE_DPORT must be TRUE (fixed below)
//                          for INMODE[3:1] to have any pre-adder effect;
//                          this is enforced by this wrapper's parameters.
//   opmode[6:0]        : selects X/Y/Z-mux inputs to the 2nd-stage adder
//                          (i.e., multiply-add vs. accumulate vs. pass C
//                          vs. cascade-in from PCIN, etc. -- Tables 2-7/8/9)
//   alumode[3:0]       : selects add/subtract/logic-unit function of the
//                          2nd-stage ALU (Table 2-10 / 2-13)
//   carryinsel[2:0]    : selects the carry-in source (Table 2-11)
//   carryin            : fabric carry-in (used only if carryinsel=000)
//
//   SPECIAL CASES FOR RUNTIME SIGNALS:
//
//   Clock enables: all set to 1, as if I define the register I want it to run continuously.
//                  Scheduling can be handled outside the dsp block
//   resets: all resets are handled by the single reset signal at the top of the module
//
////////////////////////////////////////////////////////////////////////////////
// FIXED AT SYNTHESIS TIME
////////////////////////////////////////////////////////////////////////////////
// UG479 Table 2-3 defines these as static attributes on the DSP48E1
// primitive -- they configure physical multiplexers and register banks
// that do not exist as dynamic signals in hardware. Changing any of
// these requires re-synthesizing this module; there is no register or
// port that can change them after bitstream generation.
//
//   PIPE_A / PIPE_ACASC     -> AREG / ACASCREG   (0,1,2 -- see UG479 rule:
//                              ACASCREG must equal AREG or AREG-1)
//   PIPE_B / PIPE_BCASC     -> BREG / BCASCREG   (same rule as A)
//   PIPE_C                  -> CREG              (0 or 1)
//   PIPE_D                  -> DREG              (0 or 1)
//   PIPE_AD                 -> ADREG             (0 or 1; the pre-adder's
//                                                 own output register)
//   PIPE_M                  -> MREG              (0 or 1; multiplier output)
//   PIPE_P                  -> PREG              (0 or 1; final output)
//   PIPE_INMODE             -> INMODEREG         (fixed to 1 below so that
//                                                 INMODE changes are
//                                                 registered/glitch-free)
//   PIPE_ALUMODE            -> ALUMODEREG        (fixed to 1, same reason)
//   PIPE_OPMODE/CARRYINSEL  -> OPMODEREG /
//                              CARRYINSELREG     (fixed to 1, same reason)
//   PIPE_CARRYIN            -> CARRYINREG        (fixed to 1)
//   A_INPUT_SEL             -> A_INPUT   ("DIRECT" or "CASCADE" -- chooses
//                                          whether A comes from the A port
//                                          or from ACIN of the upstream
//                                          slice; fixed per instance
//                                          depending on its position in a
//                                          cascade chain)
//   B_INPUT_SEL             -> B_INPUT   (same, for B/BCIN)
//   USE_DPORT_EN            -> USE_DPORT (fixed to "TRUE" in this wrapper
//                                          -- REQUIRED for the runtime
//                                          fold/direct switch above to
//                                          exist in hardware at all. There
//                                          is no resource cost to leaving
//                                          this TRUE even in a slice that
//                                          always runs in direct mode.)
//   USE_MULT_SEL            -> USE_MULT  ("MULTIPLY","DYNAMIC","NONE" --
//                                          set to NONE only if this slice
//                                          is being used purely as an
//                                          adder/logic unit, to save power)
//   USE_SIMD_SEL            -> USE_SIMD  ("ONE48","TWO24","FOUR12" -- static
//                                          split of the ALU; not related to
//                                          FIR folding)
//   Pattern-detector params -> AUTORESET_PATDET, MASK, PATTERN, SEL_MASK,
//                              SEL_PATTERN, USE_PATTERN_DETECT
//                              (all left at power-up defaults / disabled;
//                              expose as parameters if rounding/saturation
//                              detection via the pattern detector is later
//                              needed -- see UG479 "Embedded Functions")
//
////////////////////////////////////////////////////////////////////////////////
// FIR-FOLDING USAGE NOTES SPECIFIC TO THIS WRAPPER
////////////////////////////////////////////////////////////////////////////////
//  * Direct (unfolded) tap:      a = x[n-k], d = don't care,
//                                 inmode = 5'b00000  (A2, pre-adder unused)
//  * Folded symmetric tap:       a = x[n-k], d = x[n-(N-1-k)],
//                                 inmode = 5'b00100  (D + A2)
//  * Folded antisymmetric tap:   inmode = 5'b01100   (D - A2)
//  * Unpaired center tap, odd N: a = don't-care, d = x[n-center],
//                                 inmode = 5'b00110  (force A=0, pass D)
//  Drive inmode identically on every slice from one regmap "fold_enable"
//  bit (fanned out) so all taps switch mode on the same clock edge; route
//  the center-tap exception (if odd length is supported) from a separate
//  per-slice override so only that one slice bypasses the pre-adder sum.
//  The pre-adder itself has NO saturation logic (UG479, "Pre-adder", p.40)
//  -- keep a/d within signed 24-bit range (sign-extended) so D+/-A
//  cannot overflow the 25-bit pre-adder.
//
// Coefficients belong on the B input (18-bit) in this datapath convention;
// the (pre-added) sample pair drives A/D so that the wider 25-bit pre-adder
// operand carries the two summed 8/9-bit ADC samples, and the narrower
// 18-bit B operand carries the signed coefficient.
////////////////////////////////////////////////////////////////////////////////

module gen_dsp #(
    // ---- Synthesis-time-only structural parameters (see header above) ----
    parameter PIPE_A          = 2,          // AREG:      0,1,2
    parameter PIPE_ACASC      = 1,          // ACASCREG:  must be AREG or AREG-1
    parameter PIPE_B          = 2,          // BREG:      0,1,2
    parameter PIPE_BCASC      = 1,          // BCASCREG:  must be BREG or BREG-1
    parameter PIPE_C          = 1,          // CREG:      0,1
    parameter PIPE_D          = 1,          // DREG:      0,1
    parameter PIPE_AD         = 1,          // ADREG:     0,1
    parameter PIPE_M          = 1,          // MREG:      0,1
    parameter PIPE_P          = 1,          // PREG:      0,1
    parameter PIPE_CARRYIN    = 1,          // CARRYINREG:0,1
    parameter A_INPUT_SEL     = "DIRECT",   // "DIRECT" or "CASCADE"
    parameter B_INPUT_SEL     = "DIRECT",   // "DIRECT" or "CASCADE"
    parameter USE_MULT_SEL    = "MULTIPLY", // "MULTIPLY","DYNAMIC","NONE"
    parameter USE_SIMD_SEL    = "ONE48",    // "ONE48","TWO24","FOUR12"
    // Pattern detector left disabled by default -- expose more parameters
    // here if convergent rounding / overflow flagging via PATTERNDETECT
    // is needed later (UG479 "Pattern Detect Logic").
    parameter USE_PATTERN_DETECT_SEL = "NPATDET"
) (
    input  wire                clk,
    input  wire                rst_n,
    input  wire                ce,      // clock enable for pipeline registers

    // ---- Data ports (runtime) ----
    input  wire signed [29:0]  a,
    input  wire signed [17:0]  b,
    input  wire signed [47:0]  c,
    input  wire signed [24:0]  d,

    // ---- Cascade data ports (runtime values; routing fixed by
    //      A_INPUT_SEL/B_INPUT_SEL at synthesis time) ----
    input  wire signed [29:0]  acin,
    input  wire signed [17:0]  bcin,
    input  wire        [47:0]  pcin,
    input  wire                carrycascin,
    input  wire                multsignin,

    // ---- Dynamic control (runtime, registered -- glitch-free) ----
    input  wire [4:0]          inmode,
    input  wire [6:0]          opmode,
    input  wire [3:0]          alumode,
    input  wire [2:0]          carryinsel,
    input  wire                carryin,

    // ---- Primary output ----
    output wire signed [47:0]  p,

    // ---- Cascade outputs (feed acin/bcin/pcin/etc. of the next
    //      gen_dsp instance in the chain) ----
    output wire signed [29:0]  acout,
    output wire signed [17:0]  bcout,
    output wire        [47:0]  pcout,
    output wire                carrycascout,
    output wire                multsignout,

    // ---- Status (runtime outputs; meaningful only if
    //      USE_PATTERN_DETECT_SEL = "PATDET") ----
    output wire [3:0]          carryout,
    output wire                patterndetect,
    output wire                patternbdetect,
    output wire                overflow,
    output wire                underflow
);

    // DSP48E1 expects an active high reset. Wrapper uses active low. 
    logic dsp_rst;
    assign dsp_rst = !rst_n;

    DSP48E1 #(
        // ---- Feature Control Attributes: Data Path Selection ----
        .A_INPUT(A_INPUT_SEL),
        .B_INPUT(B_INPUT_SEL),
        .USE_DPORT("TRUE"),           // MUST be TRUE: enables runtime
                                       // fold/direct pre-adder switching
                                       // via inmode. See header.
        .USE_MULT(USE_MULT_SEL),
        .USE_SIMD(USE_SIMD_SEL),

        // ---- Pattern Detector Attributes (disabled by default) ----
        .AUTORESET_PATDET("NO_RESET"),
        .MASK(48'h3fffffffffff),
        .PATTERN(48'h000000000000),
        .SEL_MASK("MASK"),
        .SEL_PATTERN("PATTERN"),
        .USE_PATTERN_DETECT(USE_PATTERN_DETECT_SEL),

        // ---- Register Control Attributes ----
        // INMODEREG/ALUMODEREG/OPMODEREG/CARRYINSELREG/CARRYINREG are
        // pinned to 1 (not parameterized) so that every runtime control
        // signal listed in the header is registered and glitch-free.
        .ACASCREG(PIPE_ACASC),
        .ADREG(PIPE_AD),
        .ALUMODEREG(1),
        .AREG(PIPE_A),
        .BCASCREG(PIPE_BCASC),
        .BREG(PIPE_B),
        .CARRYINREG(PIPE_CARRYIN),
        .CARRYINSELREG(1),
        .CREG(PIPE_C),
        .DREG(PIPE_D),
        .INMODEREG(1),
        .MREG(PIPE_M),
        .OPMODEREG(1),
        .PREG(PIPE_P)
    ) DSP48E1_inst (
        // Cascade outputs
        .ACOUT(acout),
        .BCOUT(bcout),
        .CARRYCASCOUT(carrycascout),
        .MULTSIGNOUT(multsignout),
        .PCOUT(pcout),

        // Status outputs
        .OVERFLOW(overflow),
        .PATTERNBDETECT(patternbdetect),
        .PATTERNDETECT(patterndetect),
        .UNDERFLOW(underflow),
        .CARRYOUT(carryout),
        .P(p),

        // Cascade inputs
        .ACIN(acin),
        .BCIN(bcin),
        .CARRYCASCIN(carrycascin),
        .MULTSIGNIN(multsignin),
        .PCIN(pcin),

        // Dynamic control inputs
        .ALUMODE(alumode),
        .CARRYINSEL(carryinsel),
        .CLK(clk),
        .INMODE(inmode),
        .OPMODE(opmode),

        // Data inputs
        .A(a),
        .B(b),
        .C(c),
        .CARRYIN(carryin),
        .D(d),

        // clock enables
        .CEA1(ce),
        .CEA2(ce),
        .CEAD(ce),
        .CEB1(ce),
        .CEB2(ce),
        .CEC(ce),
        .CED(ce),
        .CEM(ce),
        .CEP(ce),
        .CEALUMODE(1),
        .CECARRYIN(1),
        .CECTRL(1),
        .CEINMODE(1),

        // Resets
        .RSTA(dsp_rst),
        .RSTALLCARRYIN(dsp_rst),
        .RSTALUMODE(dsp_rst),
        .RSTB(dsp_rst),
        .RSTC(dsp_rst),
        .RSTCTRL(dsp_rst),
        .RSTD(dsp_rst),
        .RSTINMODE(dsp_rst),
        .RSTM(dsp_rst),
        .RSTP(dsp_rst)
    );

endmodule