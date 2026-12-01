/***************************************************************
 Project name                  : Switch IP
 File Name                     : stream_seqs.sv
 Module/class Name             : stream_base_seq, stream_pkt_seq
 Author                        : Vijay Bogati
 Description                   : Stream sequences: one packet, either directed (header fields given) or built from a packet kind and the DUT configuration
***************************************************************/
`ifndef STREAM_SEQS_SV
`define STREAM_SEQS_SV

class stream_base_seq extends uvm_sequence #(stream_tx);
  `uvm_object_utils(stream_base_seq)
  function new(string name = "stream_base_seq");
    super.new(name);
  endfunction
endclass : stream_base_seq

class stream_pkt_seq extends stream_base_seq;
  `uvm_object_utils(stream_pkt_seq)

  // Kind mode: the caller passes 'tx' with use_kind = 1 and the DUT
  // configuration filled in; the seq picks the kind and randomizes.
  // Directed mode (tx == null): the header fields below are sent as given.
  stream_tx    tx;

  // directed mode
  bit [3:0]    src_id;
  bit [11:0]   dest_id;
  bit [7:0]    payload_size;
  int unsigned num_beats;

  // kind mode
  int          kind     = -1;     // pkt_kind_e value; -1 = random, PKT_GOOD weighted by good_pct
  int unsigned good_pct = 100;
  int unsigned max_size = 255;    // cap on payload_size (except LEN_OVER)

  int unsigned gap_pct  = 0;

  function new(string name = "stream_pkt_seq");
    super.new(name);
  endfunction

  task body();
    if (tx == null) tx = stream_tx::type_id::create("tx");
    tx.gap_pct = gap_pct;
    start_item(tx);
    if (tx.use_kind) begin
      if (!tx.randomize() with {
            if (local::kind >= 0) kind == pkt_kind_e'(local::kind);
            else kind dist {PKT_GOOD := local::good_pct, [PKT_SRCID_ERR:PKT_LATE_LAST] :/ (100 - local::good_pct)};
            kind != PKT_LEN_OVER -> payload_size <= local::max_size;
          })
        `uvm_fatal(get_type_name(), $sformatf("no legal packet of kind %0d for port %0d in this configuration", kind, tx.port))
    end else begin
      if (!tx.randomize() with {
            src_id       == local::src_id;
            dest_id      == local::dest_id;
            payload_size == local::payload_size;
            num_beats    == local::num_beats;
          })
        `uvm_fatal(get_type_name(), "stream_tx randomize failed")
    end
    finish_item(tx);
  endtask
endclass : stream_pkt_seq

`endif
