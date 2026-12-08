/***************************************************************
 Project name                  : Switch IP
 File Name                     : switch_scoreboard.sv
 Module/class Name             : switch_scoreboard
 Author                        : Vijay Bogati
 Description                   : Checker: compares destination packets against the reference model's expected packets (per destination, per source), APB read data / pslverr against the model's prediction, and the error pin after every clock edge
***************************************************************/
`ifndef SWITCH_SCOREBOARD_SV
`define SWITCH_SCOREBOARD_SV

`uvm_analysis_imp_decl(_exp)
`uvm_analysis_imp_decl(_csr)
`uvm_analysis_imp_decl(_edge)

//------------------------------------------------------------------
// The scoreboard holds no DUT model. switch_ref_model publishes:
//   exp_pkt  : a forwarded packet, when its header is accepted
//   csr      : the predicted response of each APB access
//   edge     : end of clock edge P, after everything above for P
// Destination packets are buffered in dest_fifo and compared on edge(P)
// for every packet whose last beat was accepted at or before P, so the
// expectation for a packet always exists before the packet is compared.
//------------------------------------------------------------------
class switch_scoreboard extends uvm_scoreboard;
  `uvm_component_utils(switch_scoreboard)

  uvm_analysis_imp_exp  #(switch_exp_pkt,   switch_scoreboard) exp_imp;
  uvm_analysis_imp_csr  #(switch_csr_pred,  switch_scoreboard) csr_imp;
  uvm_analysis_imp_edge #(switch_edge_pred, switch_scoreboard) edge_imp;
  uvm_tlm_analysis_fifo #(stream_tx)                           dest_fifo [4];

  virtual switch_ctrl_if vif;
  switch_coverage        cov;     // optional (has_coverage)

  switch_exp_pkt exp_q    [4][2][$];   // expected packets per dest per src
  int            last_src [4];         // source of the previous packet per dest (-1: none)

  //---------------- statistics ----------------
  int unsigned n_rx_pkts;
  int unsigned n_rx_beats;
  int unsigned n_apb_rd;
  int unsigned n_apb_wr;
  int unsigned n_err_pin_checks;
  int unsigned n_mismatch;

  function new(string name = "switch_scoreboard", uvm_component parent = null);
    super.new(name, parent);
  endfunction

  function void build_phase(uvm_phase phase);
    switch_env_config cfg;
    super.build_phase(phase);
    exp_imp  = new("exp_imp",  this);
    csr_imp  = new("csr_imp",  this);
    edge_imp = new("edge_imp", this);
    foreach (dest_fifo[d]) dest_fifo[d] = new($sformatf("dest_fifo%0d", d), this);
    if (!uvm_config_db#(switch_env_config)::get(this, "", "env_cfg", cfg))
      `uvm_fatal("NOCFG", "switch_env_config not found")
    vif = cfg.ctrl_vif;
    clear_expected();
  endfunction

  function void mismatch(string id, string msg);
    n_mismatch++;
    `uvm_error(id, msg)
  endfunction

  function void clear_expected();
    for (int d = 0; d < 4; d++) begin
      for (int s = 0; s < 2; s++) exp_q[d][s].delete();
      last_src[d] = -1;
    end
  endfunction

  function int pending_pkts();
    int n = 0;
    for (int d = 0; d < 4; d++) for (int s = 0; s < 2; s++) n += exp_q[d][s].size();
    return n;
  endfunction

  //================================================================
  // model -> scoreboard
  //================================================================
  function void write_exp(switch_exp_pkt e);
    exp_q[e.dest][e.src].push_back(e);
  endfunction

  function void write_csr(switch_csr_pred p);
    apb_master_tx a = p.obs;
    if (a.pslverr !== apb_resp_e'(p.exp_err))
      mismatch("SB_PSLVERR", $sformatf("APB %s 0x%03h: pslverr=%0b expected %0b",
                                       a.pwrite.name(), a.paddr, a.pslverr, p.exp_err));
    if (a.pwrite == APB_READ) begin
      n_apb_rd++;
      if (a.prdata !== p.exp_rdata)
        mismatch("SB_CSR_READ", $sformatf("APB read 0x%03h: 0x%08h, model 0x%08h", a.paddr, a.prdata, p.exp_rdata));
    end else begin
      n_apb_wr++;
    end
  endfunction

  // Called from the model's clock thread right after the clocking event
  // that follows edge P, so vif.mon_cb.error is the pin as it settled after P.
  function void write_edge(switch_edge_pred ep);
    stream_tx p;
    if (ep.in_reset) begin
      foreach (dest_fifo[d])
        while (dest_fifo[d].try_peek(p) && p.stamp <= ep.edge_t) void'(dest_fifo[d].try_get(p));
      clear_expected();
      return;
    end
    for (int d = 0; d < 4; d++)
      while (dest_fifo[d].try_peek(p) && p.stamp <= ep.edge_t) begin
        void'(dest_fifo[d].try_get(p));
        check_dest_pkt(d, p);
      end
    if (ep.check_pin) begin
      n_err_pin_checks++;
      if (vif.mon_cb.error !== ep.exp_error)
        mismatch("SB_ERROR_PIN", $sformatf("error pin=%0b after edge %0t, expected %0b (ERR_STATUS=0x%08h ERR_MASK=0x%08h)",
                                           vif.mon_cb.error, ep.edge_t, ep.exp_error, ep.err_status, ep.err_mask));
    end
  endfunction

  //================================================================
  // Destination packet compare
  //================================================================
  function void check_dest_pkt(int d, stream_tx p);
    int s;
    switch_exp_pkt e;
    n_rx_pkts++;
    n_rx_beats += p.beats.size();
    s = int'(p.beats[0][31:28]) - 1;
    if (s < 0 || s > 1) begin
      mismatch("SB_DEST_SRCID", $sformatf("dest%0d: packet header 0x%08h has invalid src_id", d+1, p.beats[0]));
      return;
    end
    if (exp_q[d][s].size() == 0) begin
      mismatch("SB_UNEXPECTED", $sformatf("dest%0d: unexpected packet from src%0d, hdr=0x%08h (%0d beats)",
                                          d+1, s+1, p.beats[0], p.beats.size()));
      return;
    end
    e = exp_q[d][s].pop_front();
    if (!e.complete)
      mismatch("SB_EARLY_END", $sformatf("dest%0d: src%0d packet ended after %0d beats before the source packet ended",
                                         d+1, s+1, p.beats.size()));
    if (e.beats.size() != p.beats.size())
      mismatch("SB_LEN", $sformatf("dest%0d src%0d hdr=0x%08h: %0d beats received, %0d expected",
                                   d+1, s+1, e.beats[0], p.beats.size(), e.beats.size()));
    for (int i = 0; i < e.beats.size() && i < p.beats.size(); i++)
      if (e.beats[i] !== p.beats[i]) begin
        mismatch("SB_DATA", $sformatf("dest%0d src%0d beat %0d: 0x%08h received, 0x%08h expected (corruption/interleave)",
                                      d+1, s+1, i, p.beats[i], e.beats[i]));
        break;
      end
    if (cov != null && d >= 2 && last_src[d] >= 0)
      cov.cg_arb.sample(d, s, last_src[d]);
    last_src[d] = s;
  endfunction

  function void check_phase(uvm_phase phase);
    for (int d = 0; d < 4; d++) for (int s = 0; s < 2; s++)
      if (exp_q[d][s].size() != 0)
        mismatch("SB_LEFTOVER", $sformatf("dest%0d: %0d packet(s) from src%0d never arrived",
                                          d+1, exp_q[d][s].size(), s+1));
  endfunction

  function void report_phase(uvm_phase phase);
    `uvm_info(get_type_name(), $sformatf({"\n----------------- Switch scoreboard -----------------\n",
              " received %0d packets / %0d beats\n",
              " APB      %0d reads checked, %0d writes\n",
              " error pin checks %0d\n",
              " mismatches %0d\n",
              "-----------------------------------------------------"},
              n_rx_pkts, n_rx_beats, n_apb_rd, n_apb_wr, n_err_pin_checks, n_mismatch), UVM_LOW)
  endfunction

endclass : switch_scoreboard

`endif
