/***************************************************************
 Project name                  : Switch IP
 File Name                     : stream_tx.sv
 Module/class Name             : stream_tx
 Author                        : Vijay Bogati
 Description                   : Switch packet item: header fields, payload, number of beats actually sent (for early/late last) and the valid-gap rate
***************************************************************/
`ifndef STREAM_TX_SV
`define STREAM_TX_SV

// Packet kind: what the packet is built to exercise. Each kind fixes which
// header check (if any) the packet fails, in the spec 7.1 priority order.
typedef enum int {
  PKT_GOOD,         // forwarded: legal, enabled route, valid size, correct framing
  PKT_SRCID_ERR,    // src_id differs from the arrival port
  PKT_UNMAPPED,     // dest_id in no enabled destination range
  PKT_ILLEGAL,      // dest_id decodes to a hardware-forbidden destination
  PKT_DISABLED,     // allowed by hardware, ROUTE_CFG bit = 0
  PKT_LEN_ZERO,     // payload_size = 0
  PKT_LEN_OVER,     // payload_size > MAX_PAYLOAD
  PKT_EARLY_LAST,   // forwarded, last before payload_size beats
  PKT_LATE_LAST     // forwarded, no last after payload_size beats
} pkt_kind_e;

// fixed hardware permission per source port {d4,d3,d2,d1}: [0] = src1, [1] = src2
localparam bit [3:0] HW_PERM [2] = '{4'b1101, 4'b1110};

class stream_tx extends uvm_sequence_item;

  // header beat: {src_id[31:28], dest_id[27:16], payload_size[15:8], rsvd[7:0]}
  rand bit [3:0]    src_id;
  rand bit [11:0]   dest_id;
  rand bit [7:0]    payload_size;
  bit [7:0]         rsvd = 8'h00;     // reserved: always 0

  // payload beats actually sent; last is driven on beat num_beats
  // (0 = last on the header). num_beats != payload_size gives early/late last.
  rand int unsigned num_beats;
  rand bit [31:0]   payload[];

  // % of beats the driver precedes with 1-3 idle (valid = 0) cycles
  int unsigned      gap_pct = 0;

  // monitor-side view
  bit [31:0]        beats[$];        // all observed beats, header first
  time              stamp;           // clock edge at which the last beat was accepted

  //--------------------------------------------------------------
  // Kind mode (use_kind = 1): the packet is built from 'kind' and the
  // DUT configuration below (filled from the RAL mirror by the vseq).
  // Directed mode (use_kind = 0): the sequence sets the header fields.
  //--------------------------------------------------------------
  bit               use_kind    = 0;
  rand pkt_kind_e   kind;
  rand bit [1:0]    tgt;                      // destination index the dest_id decodes to
  int unsigned      port        = 1;          // arrival port id (1 = src1, 2 = src2)
  bit [3:0]         route_en    = 4'b1111;    // ROUTE_CFG bits for this port
  bit [11:0]        base  [4]   = '{12'h000, 12'h100, 12'h200, 12'h300};
  bit [11:0]        limit [4]   = '{12'h0FF, 12'h1FF, 12'h2FF, 12'h3FF};
  bit [7:0]         max_payload = 8'hFF;

  //------------------------- packet shape -------------------------
  // well formed by default: one payload beat per payload_size
  constraint c_beats   { soft num_beats == payload_size; }

  constraint c_payload { payload.size() == num_beats; }

  //------------------------- kind mode ----------------------------
  // src_id: correct for the port, except for a source-ID error
  constraint c_src_id {
    if (use_kind) {
      if (kind == PKT_SRCID_ERR) src_id != port;
      else                       src_id == port;
    }
  }

  // dest_id: inside range tgt and outside every lower range (lowest
  // destination wins on overlap); outside all ranges when unmapped.
  // SRCID and LEN errors are found before decode, so dest_id stays random.
  // A range with BASE > LIMIT is empty, i.e. disabled.
  constraint c_dest_id {
    if (use_kind) {
      if (kind == PKT_UNMAPPED) {
        foreach (base[i]) !(dest_id inside {[base[i]:limit[i]]});
      }
      else if (!(kind inside {PKT_SRCID_ERR, PKT_LEN_ZERO, PKT_LEN_OVER})) {
        foreach (base[i]) {
          (i == tgt) ->  (dest_id inside {[base[i]:limit[i]]});
          (i <  tgt) -> !(dest_id inside {[base[i]:limit[i]]});
        }
      }
    }
  }

  // which destination the decoded range must be
  constraint c_route {
    if (use_kind) {
      if (kind inside {PKT_GOOD, PKT_EARLY_LAST, PKT_LATE_LAST}) HW_PERM[port-1][tgt] && route_en[tgt];
      if (kind == PKT_ILLEGAL)                                  !HW_PERM[port-1][tgt];
      if (kind == PKT_DISABLED)                                  HW_PERM[port-1][tgt] && !route_en[tgt];
    }
  }

  // payload_size: valid except for the two length errors
  constraint c_size {
    if (use_kind) {
      if      (kind == PKT_LEN_ZERO) payload_size == 0;
      else if (kind == PKT_LEN_OVER) payload_size >  max_payload;
      else                           payload_size inside {[1:max_payload]};
    }
  }

  // early / late last, short body for length errors (others: c_beats)
  constraint c_framing {
    if (use_kind) {
      if      (kind == PKT_EARLY_LAST) num_beats <  payload_size;
      else if (kind == PKT_LATE_LAST)  num_beats inside {[payload_size + 1 : payload_size + 4]};
      else if (kind inside {PKT_LEN_ZERO, PKT_LEN_OVER}) num_beats <= 4;
    }
  }

  // pick the destination first, so packets spread evenly over destinations
  // instead of favouring the largest address range
  constraint c_order { solve tgt before dest_id; }

  `uvm_object_utils_begin(stream_tx)
    `uvm_field_int      (src_id,       UVM_ALL_ON | UVM_HEX)
    `uvm_field_int      (dest_id,      UVM_ALL_ON | UVM_HEX)
    `uvm_field_int      (payload_size, UVM_ALL_ON | UVM_DEC)
    `uvm_field_int      (rsvd,         UVM_ALL_ON | UVM_HEX)
    `uvm_field_int      (num_beats,    UVM_ALL_ON | UVM_DEC)
    `uvm_field_enum     (pkt_kind_e, kind, UVM_ALL_ON | UVM_NOCOMPARE)
    `uvm_field_array_int(payload,      UVM_ALL_ON | UVM_HEX)
    `uvm_field_queue_int(beats,        UVM_ALL_ON | UVM_HEX)
  `uvm_object_utils_end

  function new(string name = "stream_tx");
    super.new(name);
  endfunction

  function bit [31:0] header();
    return {src_id, dest_id, payload_size, rsvd};
  endfunction

  // beat i as driven on the bus (0 = header)
  function bit [31:0] beat(int unsigned i);
    return (i == 0) ? header() : payload[i-1];
  endfunction

  function string convert2string();
    if (beats.size() != 0)
      return $sformatf("observed pkt hdr=0x%08h beats=%0d", beats[0], beats.size());
    return $sformatf("pkt %s src_id=%0h dest_id=0x%03h size=%0d sent_beats=%0d",
                     use_kind ? kind.name() : "DIRECTED", src_id, dest_id, payload_size, num_beats);
  endfunction

endclass : stream_tx

// stream_beat — single accepted beat published by the stream monitor with its sample time
class stream_beat extends uvm_sequence_item;
  `uvm_object_utils(stream_beat)

  bit [31:0] data;
  bit        last;
  bit        first;
  time       stamp;

  function new(string name = "stream_beat");
    super.new(name);
  endfunction

  function string convert2string();
    return $sformatf("beat data=0x%08h last=%0b first=%0b @%0t", data, last, first, stamp);
  endfunction

endclass : stream_beat

`endif
