//
// Cache Unit
// A20 masking, the instruction and data caches, the VIPT load port and request steering
//
`include "z486_platform.svh"
`include "z486_memmap.svh"
module cache_unit
    import z486_pkg::*, z486_cache_map_pkg::*;
#(
    parameter PROTECT_UMA_ROM = 0,
    parameter ENABLE_SHARED_MAILBOX = 0,
    parameter DCACHE_SET_BITS = 7,
    parameter DCACHE_LINE_WRAP = 0,
    parameter ICACHE_SET_BITS = 7,
    parameter ENABLE_DEVICE_MMIO = 0,
    parameter [31:0] DEVICE_MMIO_MASK = 32'hff00_0000,
    `Z486_MEMMAP_PARAMS
)
(
    // Clock, reset and board configuration
    input  logic clk,
    input  logic reset_n,
    input  logic a20_enable,
    input  logic cache_enable,          // Dev menu: L1 caches on
    input  logic device_mmio_enable,
    input  logic [31:0] device_mmio_base,
    input  logic win0_unmapped,         // opens template window 0
    input  logic [31:0] ram_cache_top,  // read only with RAM_BOUND_ENABLE

    // Paging unit: demand data request (physical address, before A20 masking)
    input  logic dcache_req_valid,
    input  logic [31:0] dcache_req_phys_addr_raw,
    input  logic [11:0] dcache_req_preread_offset,
    input  logic dcache_req_preread_priority,
    input  logic dcache_req_write,
    input  logic [3:0] dcache_req_be,
    input  logic [31:0] dcache_req_wdata,
    input  logic dcache_req_is_io,
    input  logic dcache_req_is_inta,
    input  logic dcache_req_is_vga_mem,

    // Execution core: WR_FAST store and VIPT load/RMW preread
    input  logic fast_store_valid,
    input  logic [31:0] fast_store_phys_addr_raw,
    input  logic [3:0] fast_store_be,
    input  logic [31:0] fast_store_wdata,
    output logic fast_store_accepted,
    input  logic dcache_vipt_probe_valid,
    input  logic [11:0] dcache_vipt_probe_offset,
    output logic dcache_vipt_probe_ready,
    output logic dcache_vipt_probe_accepted,
    output logic dcache_vipt_probe_direct_accepted,
    input  logic dcache_vipt_resolve_valid,
    input  logic [31:0] dcache_vipt_resolve_phys_addr_raw,
    output logic dcache_vipt_resolve_hit,
    output logic [31:0] dcache_vipt_resolve_data,
    input  logic dcache_vipt_resolve_fill,      // a miss may fill at once
    output logic dcache_vipt_fill_start,        // the miss's fill started
    output logic dcache_vipt_fill_resp_valid,   // its missing dword
    output logic [31:0] dcache_vipt_fill_resp_data,

    // Paging unit: instruction line request (prefetch)
    input  logic icache_req_valid,
    input  logic [31:0] icache_req_phys_addr_raw,
    output logic icache_req_accepted,
    output logic icache_req_complete,
    output logic [127:0] icache_rdata,
    output logic icache_resp_uncached,  // the completing line was not installed

    // Bus interface unit: request routing and D-cache CPU response
    input  logic x87_req_selected,
    output logic normal_cache_req,
    output logic dcache_req_is_device_mmio,
    output logic dcache_req_is_uncached,  // routed around the L1 as a direct transaction
    output logic dcache_req_unordered,    // may pass older posted stores (the VGA window)
    output logic dcache_req_is_direct,    // template DIRECT class
    output logic [31:0] dcache_req_phys_addr,
    output logic dcache_cpu_ready,
    output logic dcache_cpu_wr_ready,
    output logic dcache_cpu_resp_valid,
    output logic [31:0] dcache_cpu_dout,
    output logic dcache_stores_drained,

    // Bus interface unit: line fills and write-buffer drain (KBA/KBWR/KBRD)
    output logic dcache_mem_valid,
    output logic [31:0] dcache_mem_addr,
    output logic dcache_mem_write,
    output logic [3:0] dcache_mem_be,
    output logic [7:0] dcache_mem_burstcount,
    output logic [31:0] dcache_mem_din,
    input  logic dcache_mem_ready,
    input  logic dcache_mem_resp_valid,
    input  logic dcache_mem_line_resp_valid,
    output logic icache_mem_valid,
    output logic [31:0] icache_mem_addr,
    output logic [3:0] icache_mem_be,
    output logic [7:0] icache_mem_burstcount,
    input  logic icache_mem_ready,
    input  logic icache_mem_resp_valid,
    input  logic icache_mem_line_resp_valid,
    input  logic ext_valid_r,
    input  logic direct_rd_pending,
    input  logic dcache_read_pending,
    input  logic icache_read_pending,
    input  logic [31:0] din,
    input  logic [127:0] line_din,

    // External coherence (snoop invalidation)
    input  logic [31:0] snoop_addr,
    input  logic snoop_valid,
    // I-cache invalidation: the snoop merged with the bus unit's DIRECT-write invalidate
    input  logic [31:0] icache_invalidate_addr,
    input  logic icache_invalidate_valid,
    // While a DIRECT-write invalidate waits, the I-cache takes no lookup: the
    // line it names may still hit with the bytes the write replaced.
    input  logic icache_invalidate_held
);


assign dcache_req_phys_addr = (!a20_enable && !dcache_req_is_io)
                                      ? (dcache_req_phys_addr_raw & ~32'h0010_0000)
                                      : dcache_req_phys_addr_raw;
wire [31:0] dcache_vipt_resolve_phys_addr = !a20_enable
                                      ? (dcache_vipt_resolve_phys_addr_raw & ~32'h0010_0000)
                                      : dcache_vipt_resolve_phys_addr_raw;
wire [31:0] fast_store_phys_addr = !a20_enable
                                      ? (fast_store_phys_addr_raw & ~32'h0010_0000)
                                      : fast_store_phys_addr_raw;
wire [31:0] icache_req_phys_addr = !a20_enable
                                      ? (icache_req_phys_addr_raw & ~32'h0010_0000)
                                      : icache_req_phys_addr_raw;
assign dcache_req_is_device_mmio = ENABLE_DEVICE_MMIO &&
                                  device_mmio_enable &&
                                  ((dcache_req_phys_addr & DEVICE_MMIO_MASK) ==
                                   (device_mmio_base & DEVICE_MMIO_MASK));
wire dcache_vipt_is_device_mmio = ENABLE_DEVICE_MMIO &&
                                   device_mmio_enable &&
                                   ((dcache_vipt_resolve_phys_addr &
                                     DEVICE_MMIO_MASK) ==
                                    (device_mmio_base & DEVICE_MMIO_MASK));

// synthesis translate_off
initial begin
    if (NO_ALLOC_ENABLE &&
        ({1'b0, NO_ALLOC_BOUND} > (33'd1 << `Z486_L1_PHYS_ADDR_BITS)))
        $fatal(1, "z486 NO_ALLOC_BOUND %h exceeds the L1 tag reach %0h (Z486_L1_PHYS_ADDR_BITS=%0d)",
               NO_ALLOC_BOUND, 33'd1 << `Z486_L1_PHYS_ADDR_BITS, `Z486_L1_PHYS_ADDR_BITS);
    if (VGA_BASE[11:0] !== 12'h000 || VGA_TOP[11:0] !== 12'hfff)
        $fatal(1, "z486 VGA window %h-%h is not page-aligned", VGA_BASE, VGA_TOP);
end
// synthesis translate_on

// Memory-map classification. Without template windows every class is
// CACHEABLE and the routing below is upstream's VGA-only verdict.
localparam bit TEMPLATE = VGA_ENABLE | APERTURE_ENABLE | ALIAS_ENABLE |
                          WIN0_ENABLE | NO_ALLOC_ENABLE;

wire [31:0] no_alloc_bound_eff = (RAM_BOUND_ENABLE && (ram_cache_top < NO_ALLOC_BOUND))
                               ? ram_cache_top : NO_ALLOC_BOUND;

function automatic logic [1:0] map_class(input logic [31:0] raw, input logic [31:0] post,
                                         input logic win0_on, input logic [31:0] bound);
    map_class = z486_classify_phys(raw, post, VGA_PRE_WRAP ? raw : post,
        VGA_ENABLE, VGA_CLASS, VGA_BASE, VGA_TOP,
        APERTURE_ENABLE, APERTURE_CLASS, APERTURE_BASE, APERTURE_TOP,
        ALIAS_ENABLE, ALIAS_CLASS,
        ALIAS0_BASE, ALIAS0_TOP, ALIAS1_BASE, ALIAS1_TOP, ALIAS2_BASE, ALIAS2_TOP,
        WIN0_ENABLE && win0_on, WIN0_CLASS, WIN0_BASE, WIN0_TOP,
        NO_ALLOC_ENABLE, NO_ALLOC_CLASS, bound);
endfunction

wire [1:0] dcache_req_class = TEMPLATE ? map_class(dcache_req_phys_addr_raw, dcache_req_phys_addr,
                                                   win0_unmapped, no_alloc_bound_eff)
                                       : Z486_CACHE_CACHEABLE;
wire [1:0] dcache_vipt_class = TEMPLATE ? map_class(dcache_vipt_resolve_phys_addr_raw,
                                                    dcache_vipt_resolve_phys_addr,
                                                    win0_unmapped, no_alloc_bound_eff)
                                        : Z486_CACHE_CACHEABLE;
wire [1:0] icache_req_class = TEMPLATE ? map_class(icache_req_phys_addr_raw, icache_req_phys_addr,
                                                   win0_unmapped, no_alloc_bound_eff)
                                       : Z486_CACHE_CACHEABLE;
// The uncached bit is the OR of the class bits (CACHEABLE is 2'd0): Quartus 17.0
// built `!= CACHEABLE` on a 2-bit class as `!= NO_ALLOC` (old fork 46e0d7a..,
// tests/equiv/cls_uncached_reduce.v there).
// With windows the class alone routes the request: the paging unit's device
// bit only keeps a page off the posted-store and VIPT paths, and is set for
// pages the live class may find cacheable (window 0 closed, an A20 alias), so
// routing on it would write around a valid L1 line.
assign dcache_req_is_uncached = TEMPLATE ? (|dcache_req_class) : dcache_req_is_vga_mem;
assign dcache_req_is_direct = TEMPLATE && (dcache_req_class == Z486_CACHE_DIRECT);
assign dcache_req_unordered = TEMPLATE
    ? (VGA_ENABLE && z486_addr_in_window(VGA_PRE_WRAP ? dcache_req_phys_addr_raw
                                                      : dcache_req_phys_addr,
                                         VGA_BASE, VGA_TOP))
    : dcache_req_is_vga_mem;
wire dcache_vipt_cacheable = !(|dcache_vipt_class);
wire icache_req_no_alloc = TEMPLATE && (icache_req_class == Z486_CACHE_NO_ALLOC);

// synthesis translate_off
// A store taken by the direct store port must be one the demand path would
// have sent into the L1: cacheable under the template with window 0 as it is
// now. The runtime RAM top is left out: above it no line exists and a store
// reaches the platform alike either way.
always @(posedge clk)
    if (reset_n && TEMPLATE && fast_store_valid &&
        (|map_class(fast_store_phys_addr_raw, fast_store_phys_addr, win0_unmapped, NO_ALLOC_BOUND)))
        $fatal(1, "cache_unit: direct-port store to %h, which the template does not classify cacheable (win0_unmapped %b, a20 %b)",
               fast_store_phys_addr_raw, win0_unmapped, a20_enable);
// synthesis translate_on

// dcache_cpu_dout: port
wire        dcache_vipt_resolve_hit_cache;
// dcache_cpu_ready: port
// dcache_cpu_resp_valid: port
// dcache_stores_drained: port
wire [31:0] dcache_store_patch_addr;
wire [31:0] dcache_store_patch_data;
wire  [3:0] dcache_store_patch_be;
wire        dcache_store_patch_valid;
// dcache_mem_addr: port
// dcache_mem_din: port
// dcache_mem_be: port
// dcache_mem_burstcount: port
// dcache_mem_valid: port
// dcache_mem_write: port

wire [127:0] icache_cpu_line;
wire         icache_cpu_ready;
wire         icache_cpu_resp_valid;
// icache_mem_addr: port
// icache_mem_be: port
// icache_mem_burstcount: port
// icache_mem_valid: port

assign dcache_vipt_resolve_hit = dcache_vipt_resolve_hit_cache &&
                                  !dcache_vipt_is_device_mmio &&
                                  dcache_vipt_cacheable;

logic       dcache_cpu_rd_pending;
logic       icache_cpu_rd_pending;

// VGA aperture accesses are device transactions. Bypass the posted L1 store
// queue so an ET4000 bank-register write cannot overtake framebuffer writes.
// The template's uncached windows are routed around the D-cache the same way.
assign normal_cache_req = dcache_req_valid && !dcache_req_is_io &&
                        !dcache_req_is_inta && !dcache_req_is_uncached &&
                        !dcache_req_is_device_mmio &&
                        !x87_req_selected;
wire use_norm_pr = normal_cache_req || dcache_req_preread_priority;
wire dcache_cpu_req = fast_store_valid || normal_cache_req;
wire [31:0] dcache_cpu_addr = normal_cache_req ? dcache_req_phys_addr
                                               : fast_store_phys_addr;
wire [31:0] dcache_cpu_wdata = normal_cache_req ? dcache_req_wdata
                                                : fast_store_wdata;
wire [3:0] dcache_cpu_be = normal_cache_req ? dcache_req_be : fast_store_be;
wire dcache_cpu_write = use_norm_pr ? dcache_req_write : 1'b1;
// WR_FAST already owns a translated physical address.  Its request must also
// own the synchronous RAM preread; leaving the normal paging preread here
// makes the following S_LOOKUP compare against an unrelated set.
wire [11:0] dcache_cpu_preread_offset = use_norm_pr
                                      ? dcache_req_preread_offset
                                      : fast_store_phys_addr[11:0];
wire dcache_cpu_preread_priority = fast_store_valid ||
                                   dcache_req_preread_priority;

wire dcache_read_accept = normal_cache_req && !dcache_req_write && dcache_cpu_ready;
wire icache_read_accept = icache_req_valid && icache_cpu_ready && !icache_invalidate_held;
wire dcache_read_done = dcache_cpu_resp_valid &&
                        (dcache_cpu_rd_pending || dcache_read_accept);
wire icache_read_done = icache_cpu_resp_valid &&
                        (icache_cpu_rd_pending || icache_read_accept);

logic       icache_write_snoop_pending;
logic [31:0] icache_write_snoop_addr_r;
logic [31:0] icache_write_snoop_data_r;
logic  [3:0] icache_write_snoop_be_r;
// Normally the I-cache consumes the D-cache's registered S_LOOKUP store
// directly.  The one-entry pending slot only resolves an external invalidate
// collision (or holds the following store while an older pending patch is
// consumed), preserving invalidate priority without returning to live paging
// request signals.
wire icache_write_patch_valid = !icache_invalidate_valid &&
                                (icache_write_snoop_pending ||
                                 dcache_store_patch_valid);
wire [31:0] icache_write_patch_addr = icache_write_snoop_pending
                                    ? icache_write_snoop_addr_r
                                    : dcache_store_patch_addr;
wire [31:0] icache_write_patch_data = icache_write_snoop_pending
                                    ? icache_write_snoop_data_r
                                    : dcache_store_patch_data;
wire [3:0] icache_write_patch_be = icache_write_snoop_pending
                                 ? icache_write_snoop_be_r
                                 : dcache_store_patch_be;

assign fast_store_accepted = fast_store_valid && dcache_cpu_wr_ready;

assign icache_req_accepted = icache_cpu_ready && !icache_invalidate_held;
assign icache_req_complete = icache_cpu_resp_valid;
assign icache_rdata = icache_cpu_line;

// Cache-side request tracking and the I-cache write-patch slot.
always_ff @(posedge clk) begin
    if (!reset_n) begin
        dcache_cpu_rd_pending <= 1'b0;
        icache_cpu_rd_pending <= 1'b0;
        icache_write_snoop_pending <= 1'b0;
        icache_write_snoop_addr_r <= 32'h0;
        icache_write_snoop_data_r <= 32'h0;
        icache_write_snoop_be_r <= 4'h0;
    end else begin
        if (dcache_store_patch_valid &&
            (icache_invalidate_valid || icache_write_snoop_pending)) begin
            // The pending patch, when present, is consumed on this edge. Keep
            // the newly accepted store for the following cycle.
            icache_write_snoop_pending <= 1'b1;
            icache_write_snoop_addr_r <= dcache_store_patch_addr;
            icache_write_snoop_data_r <= dcache_store_patch_data;
            icache_write_snoop_be_r <= dcache_store_patch_be;
        end else if (icache_write_snoop_pending && !icache_invalidate_valid) begin
            icache_write_snoop_pending <= 1'b0;
        end

        if (dcache_read_accept && !dcache_read_done)
            dcache_cpu_rd_pending <= 1'b1;
        else if (dcache_read_done)
            dcache_cpu_rd_pending <= 1'b0;

        if (icache_read_accept && !icache_read_done)
            icache_cpu_rd_pending <= 1'b1;
        else if (icache_read_done)
            icache_cpu_rd_pending <= 1'b0;
    end
end

l1_cache #(
    .PROTECT_UMA_ROM(PROTECT_UMA_ROM),
    .ENABLE_SHARED_MAILBOX(ENABLE_SHARED_MAILBOX),
    .SET_BITS(DCACHE_SET_BITS),
    .LINE_WRAP(DCACHE_LINE_WRAP)
) dcache_inst (
    .clk(clk),
    .reset(!reset_n),
    .cpu_addr(dcache_cpu_addr),
    .cpu_preread_offset(dcache_cpu_preread_offset),
    .cpu_preread_priority(dcache_cpu_preread_priority),
    .cpu_din(dcache_cpu_wdata),
    .cpu_dout(dcache_cpu_dout),
    .cpu_be(dcache_cpu_be),
    .cpu_valid(dcache_cpu_req),
    .cpu_write(dcache_cpu_write),
    // I/O, INTA, x87, and VGA/device transactions are routed around this
    // cache above, so accepted D-cache requests need no physical-address
    // aperture decode on their register inputs.
    .cpu_uncacheable(1'b0),
    .cpu_ready(dcache_cpu_ready),
    .cpu_wr_ready(dcache_cpu_wr_ready),
    .store_patch_busy(icache_invalidate_valid || icache_write_snoop_pending),
    .cpu_resp_valid(dcache_cpu_resp_valid),
    .stores_drained(dcache_stores_drained),
    .store_patch_addr(dcache_store_patch_addr),
    .store_patch_data(dcache_store_patch_data),
    .store_patch_be(dcache_store_patch_be),
    .store_patch_valid(dcache_store_patch_valid),
    .vipt_probe_offset(dcache_vipt_probe_offset),
    .vipt_probe_valid(dcache_vipt_probe_valid),
    .vipt_probe_ready(dcache_vipt_probe_ready),
    .vipt_probe_accepted(dcache_vipt_probe_accepted),
    .vipt_probe_direct_accepted(dcache_vipt_probe_direct_accepted),
    .vipt_resolve_phys_addr(dcache_vipt_resolve_phys_addr),
    .vipt_resolve_valid(dcache_vipt_resolve_valid),
    .vipt_resolve_data(dcache_vipt_resolve_data),
    .vipt_resolve_hit(dcache_vipt_resolve_hit_cache),
    // Device windows are not cacheable: their misses take the CPU port.
    .vipt_resolve_fill(dcache_vipt_resolve_fill && !dcache_vipt_is_device_mmio &&
                       dcache_vipt_cacheable),
    .vipt_fill_start(dcache_vipt_fill_start),
    .vipt_fill_resp_valid(dcache_vipt_fill_resp_valid),
    .vipt_fill_resp_data(dcache_vipt_fill_resp_data),
    .mem_addr(dcache_mem_addr),
    .mem_din(dcache_mem_din),
    .mem_dout(din),
    .mem_line_dout(line_din),
    .mem_be(dcache_mem_be),
    .mem_burstcount(dcache_mem_burstcount),
    .mem_busy(ext_valid_r || direct_rd_pending || icache_read_pending),
    .mem_valid(dcache_mem_valid),
    .mem_write(dcache_mem_write),
    .mem_ready(dcache_mem_ready),
    .mem_resp_valid(dcache_mem_resp_valid),
    .mem_line_resp_valid(dcache_mem_line_resp_valid),
    .snoop_addr(snoop_addr),
    .snoop_valid(snoop_valid),
    .cache_enable(cache_enable)
);

l1_icache #(
    .ENABLE_SHARED_MAILBOX(ENABLE_SHARED_MAILBOX),
    .SET_BITS(ICACHE_SET_BITS)
) icache_inst (
    .clk(clk),
    .reset(!reset_n),
    .cpu_addr(icache_req_phys_addr),
    .cpu_line(icache_cpu_line),
    .cpu_valid(icache_req_valid && !icache_invalidate_held),
    .cpu_no_alloc(icache_req_no_alloc),
    .cpu_ready(icache_cpu_ready),
    .cpu_resp_valid(icache_cpu_resp_valid),
    .cpu_resp_uncached(icache_resp_uncached),
    .mem_addr(icache_mem_addr),
    .mem_dout(din),
    .mem_line_dout(line_din),
    .mem_be(icache_mem_be),
    .mem_burstcount(icache_mem_burstcount),
    .mem_busy(ext_valid_r || direct_rd_pending || dcache_read_pending ||
              dcache_mem_valid),
    .mem_valid(icache_mem_valid),
    .mem_ready(icache_mem_ready),
    .mem_resp_valid(icache_mem_resp_valid),
    .mem_line_resp_valid(icache_mem_line_resp_valid),
    .patch_addr(icache_write_patch_addr),
    .patch_data(icache_write_patch_data),
    .patch_be(icache_write_patch_be),
    .patch_valid(icache_write_patch_valid),
    .invalidate_addr(icache_invalidate_addr),
    .invalidate_valid(icache_invalidate_valid),
    .cache_enable(cache_enable)
);

endmodule
