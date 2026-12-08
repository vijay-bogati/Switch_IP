/***************************************************************
 Project name                  : Switch IP
 File Name                     : switch_ref_model.sv
 Module/class Name             : switch_ref_model
 Author                        : Vijay Bogati
 Description                   : Cycle-accurate reference model: CSRs, header checks / drop / truncation per source, ERR_STATUS and the error pin. Consumes APB and source-beat monitor traffic, publishes expected destination packets, APB response predictions and an end-of-edge prediction to the scoreboard. Samples functional coverage.
***************************************************************/
`ifndef SWITCH_REF_MODEL_SV
`define SWITCH_REF_MODEL_SV

//------------------------------------------------------------------
// Timing
//   Edge P is processed at the next clock event (P + 1 cycle). By then
//   every monitor has written its items for P, so no delay or delta-cycle
//   tuning is needed; items already present for the current edge are left
//   in the FIFOs (selected by their monitor timestamp). rst_n for P and the
//   error pin after P are read from switch_ctrl_if.mon_cb.
//
// Ordering inside one clock edge P (all monitors sample just before P):
//   1. APB reads / pslverr are predicted from the model state before P
//   2. pending CFG_OVERLAP (range written at P-1) is evaluated
//   3. accepted source beats run through the ingress model using the
//      configuration before P (forwarded headers publish an expected packet)
//   4. APB writes update the configuration / build the W1C clear mask
//   5. ERR_STATUS = (status & ~clear) | set   (set wins), header capture
//   6. switch_edge_pred(P) is published last: the scoreboard then compares
//      the destination packets ending at P and the error pin after P
//------------------------------------------------------------------
class switch_ref_model extends uvm_component;
  `uvm_component_utils(switch_ref_model)

  // inputs (monitors)
  uvm_tlm_analysis_fifo #(apb_master_tx) apb_fifo;
  uvm_tlm_analysis_fifo #(stream_beat)   src_fifo [2];

  // outputs (scoreboard)
  uvm_analysis_port #(switch_exp_pkt)    exp_pkt_ap;
  uvm_analysis_port #(switch_csr_pred)   csr_ap;
  uvm_analysis_port #(switch_edge_pred)  edge_ap;

  virtual switch_ctrl_if vif;
  switch_coverage        cov;     // optional (has_coverage)

  //---------------- CSR model ----------------
  bit        ctrl_en;
  bit [7:0]  route;
  bit [7:0]  maxp;
  bit [11:0] base  [4];
  bit [11:0] limit [4];
  bit [31:0] err_status;
  bit [31:0] err_mask;
  bit [31:0] err_hdr [2];
  bit [31:0] pkt_cnt [2];
  bit [15:0] drop_cnt[2];
  bit        overlap_pending;

  //---------------- ingress model ----------------
  ing_state_e    st      [2];
  int unsigned   remain  [2];
  int            cur_dest[2];
  bit [31:0]     cur_hdr [2];
  switch_exp_pkt cur_pkt [2];

  //---------------- statistics ----------------
  int unsigned n_hdr [2];
  int unsigned n_fwd [2];
  int unsigned n_drop[2];
  int unsigned n_set_clr_collision;
  int unsigned n_input_err;      // monitor stream inconsistent with the model

  function new(string name = "switch_ref_model", uvm_component parent = null);
    super.new(name, parent);
  endfunction

  function void build_phase(uvm_phase phase);
    switch_env_config cfg;
    super.build_phase(phase);
    apb_fifo   = new("apb_fifo", this);
    foreach (src_fifo[s]) src_fifo[s] = new($sformatf("src_fifo%0d", s), this);
    exp_pkt_ap = new("exp_pkt_ap", this);
    csr_ap     = new("csr_ap", this);
    edge_ap    = new("edge_ap", this);
    if (!uvm_config_db#(switch_env_config)::get(this, "", "env_cfg", cfg))
      `uvm_fatal("NOCFG", "switch_env_config not found")
    vif = cfg.ctrl_vif;
    reset_model();
  endfunction

  //================================================================
  // helpers
  //================================================================
  // the monitor stream itself is inconsistent with the model
  function void input_error(string id, string msg);
    n_input_err++;
    `uvm_error(id, msg)
  endfunction

  function void reset_model();
    ctrl_en  = 0;
    route    = 8'hED;
    maxp     = 8'hFF;
    foreach (base[i]) begin
      base[i]  = 12'(i * 'h100);
      limit[i] = 12'(i * 'h100 + 'hFF);
    end
    err_status      = 0;
    err_mask        = ERR_BITS;
    err_hdr         = '{0, 0};
    pkt_cnt         = '{0, 0};
    drop_cnt        = '{0, 0};
    overlap_pending = 0;
    foreach (st[s]) begin
      st[s]      = ING_IDLE;
      remain[s]  = 0;
      cur_pkt[s] = null;
    end
  endfunction

  function bit mapped(bit [11:0] a);
    a[1:0] = 0;
    return (a inside {CSR_CTRL, CSR_ROUTE_CFG, CSR_MAX_PAYLOAD,
                      [CSR_DEST1_BASE:CSR_DEST4_LIMIT],
                      CSR_ERR_STATUS, CSR_ERR_MASK, CSR_ERR_HDR1, CSR_ERR_HDR2,
                      CSR_PKT_CNT1, CSR_PKT_CNT2, CSR_DROP_CNT, CSR_ID_VERSION});
  endfunction

  function bit [31:0] read_model(bit [11:0] a);
    a[1:0] = 0;
    if (a >= CSR_DEST1_BASE && a <= CSR_DEST4_LIMIT) begin
      int i = (a - CSR_DEST1_BASE) >> 3;
      return a[2] ? {20'b0, limit[i]} : {20'b0, base[i]};
    end
    case (a)
      CSR_CTRL:        return {31'b0, ctrl_en};
      CSR_ROUTE_CFG:   return {24'b0, route};
      CSR_MAX_PAYLOAD: return {24'b0, maxp};
      CSR_ERR_STATUS:  return err_status;
      CSR_ERR_MASK:    return err_mask;
      CSR_ERR_HDR1:    return err_hdr[0];
      CSR_ERR_HDR2:    return err_hdr[1];
      CSR_PKT_CNT1:    return pkt_cnt[0];
      CSR_PKT_CNT2:    return pkt_cnt[1];
      CSR_DROP_CNT:    return {drop_cnt[1], drop_cnt[0]};
      CSR_ID_VERSION:  return ID_VERSION_VAL;
      default:         return 32'h0;
    endcase
  endfunction

  function int decode(bit [11:0] id);
    for (int i = 0; i < 4; i++)
      if (base[i] <= id && id <= limit[i]) return i;
    return 4;   // none
  endfunction

  function bit ranges_overlap();
    for (int a = 0; a < 4; a++)
      for (int b = a + 1; b < 4; b++)
        if (base[a] <= limit[a] && base[b] <= limit[b] &&
            base[a] <= limit[b] && base[b] <= limit[a])
          return 1;
    return 0;
  endfunction

  function bit any_range_disabled();
    foreach (base[i]) if (base[i] > limit[i]) return 1;
    return 0;
  endfunction

  function void count_drop(int s);
    n_drop[s]++;
    if (drop_cnt[s] != 16'hFFFF) drop_cnt[s]++;
  endfunction

  //---------------- coverage (all sampling goes through here) ----------------
  function void sample_pkt(int s, int d, switch_outcome_e oc, bit [7:0] size);
    if (cov != null) cov.cg_pkt.sample(s, d, oc, size);
  endfunction

  function void sample_cfg();
    if (cov != null) cov.cg_cfg.sample(ranges_overlap(), any_range_disabled(), maxp, route);
  endfunction

  function void sample_err(bit [31:0] set, bit [31:0] clr);
    if (cov == null) return;
    for (int i = 0; i < 32; i++) begin
      if (set[i]) cov.cg_err_set.sample(i, err_mask[i]);
      if (clr[i] && (err_status[i] || set[i])) cov.cg_err_clr.sample(i, set[i]);   // incl. set-and-clear in one cycle
    end
  endfunction

  //================================================================
  // Ingress model for one accepted beat. Returns the per-source error
  // bits raised by this beat and the header to capture.
  //================================================================
  function void ingress(int s, stream_beat b, output bit [4:0] e, output bit [31:0] eh);
    e  = 0;
    eh = cur_hdr[s];
    if ((st[s] == ING_IDLE) != b.first)
      input_error("SB_FRAMING", $sformatf("src%0d: monitor/model packet boundary disagree (state %s, first=%0b)",
                                          s+1, st[s].name(), b.first));
    case (st[s])
      ING_IDLE: begin
        bit [3:0]  sid  = b.data[31:28];
        bit [11:0] did  = b.data[27:16];
        bit [7:0]  size = b.data[15:8];
        int        d    = decode(did);
        switch_outcome_e oc;

        if (!ctrl_en)
          input_error("SB_SWITCH_EN", $sformatf("src%0d: header 0x%08h accepted while CTRL.SWITCH_EN=0", s+1, b.data));

        n_hdr[s]++;
        cur_hdr[s] = b.data;
        eh         = b.data;
        sample_cfg();

        // checks in spec priority order; first failure only
        if (size == 0 || size > maxp)                 begin oc = OUT_LEN;      e[E_LEN]      = 1; end
        else if (sid != 4'(s + 1))                    begin oc = OUT_SRCID;    e[E_SRCID]    = 1; end
        else if (d == 4)                              begin oc = OUT_UNMAPPED; e[E_UNMAPPED] = 1; end
        else if (!HW_PERM[s][d])                      begin oc = OUT_ILLEGAL;  e[E_ILLEGAL]  = 1; end
        else if (!route[s*4 + d])                     begin oc = OUT_DISABLED; e[E_DISABLED] = 1; end
        else                                          oc = OUT_FWD;

        if (oc != OUT_FWD) begin
          count_drop(s);
          sample_pkt(s, d, oc, size);
          `uvm_info(get_type_name(), $sformatf("src%0d hdr 0x%08h -> DROP (%s)", s+1, b.data, oc.name()), UVM_HIGH)
          st[s] = b.last ? ING_IDLE : ING_DROP;
        end else begin
          cur_pkt[s]      = switch_exp_pkt::type_id::create("exp_pkt");
          cur_pkt[s].src  = s;
          cur_pkt[s].dest = d;
          cur_pkt[s].beats.push_back(b.data);
          cur_dest[s]     = d;
          `uvm_info(get_type_name(), $sformatf("src%0d hdr 0x%08h -> dest%0d", s+1, b.data, d+1), UVM_HIGH)
          if (b.last) begin
            // last on the header itself: truncated packet
            e[E_LEN] = 1;
            count_drop(s);
            cur_pkt[s].complete = 1;
            sample_pkt(s, d, OUT_EARLY_LAST, size);
            st[s] = ING_IDLE;
          end else begin
            remain[s] = size;
            st[s]     = ING_FWD;
          end
          exp_pkt_ap.write(cur_pkt[s]);
        end
      end

      ING_FWD: begin
        cur_pkt[s].beats.push_back(b.data);
        if (remain[s] == 1) begin
          cur_pkt[s].complete = 1;          // DUT forces last on this beat
          if (b.last) begin
            n_fwd[s]++;
            pkt_cnt[s]++;
            sample_pkt(s, cur_dest[s], OUT_FWD, cur_hdr[s][15:8]);
            st[s] = ING_IDLE;
          end else begin
            e[E_LEN] = 1;
            count_drop(s);
            sample_pkt(s, cur_dest[s], OUT_LATE_LAST, cur_hdr[s][15:8]);
            st[s] = ING_DROP;
          end
        end else if (b.last) begin
          e[E_LEN] = 1;
          count_drop(s);
          cur_pkt[s].complete = 1;
          sample_pkt(s, cur_dest[s], OUT_EARLY_LAST, cur_hdr[s][15:8]);
          st[s] = ING_IDLE;
        end
        remain[s]--;
      end

      ING_DROP: begin
        if (b.last) st[s] = ING_IDLE;
      end
    endcase
  endfunction

  //================================================================
  // APB write -> configuration / W1C clear mask
  //================================================================
  function void apb_write(apb_master_tx t, ref bit [31:0] clr);
    bit [11:0] a = {t.paddr[11:2], 2'b00};
    bit [31:0] m = {{8{t.pstrb[3]}}, {8{t.pstrb[2]}}, {8{t.pstrb[1]}}, {8{t.pstrb[0]}}};
    bit [31:0] w = t.pwdata;
    if (!mapped(a)) return;
    if (a >= CSR_DEST1_BASE && a <= CSR_DEST4_LIMIT) begin
      int i = (a - CSR_DEST1_BASE) >> 3;
      if (a[2]) begin
        if (t.pstrb[0]) limit[i][7:0]  = w[7:0];
        if (t.pstrb[1]) limit[i][11:8] = w[11:8];
      end else begin
        if (t.pstrb[0]) base[i][7:0]   = w[7:0];
        if (t.pstrb[1]) base[i][11:8]  = w[11:8];
      end
      overlap_pending = 1;
      return;
    end
    case (a)
      CSR_CTRL:        if (t.pstrb[0]) ctrl_en = w[0];
      CSR_ROUTE_CFG:   if (t.pstrb[0]) route   = w[7:0] & ROUTE_WMASK;
      CSR_MAX_PAYLOAD: if (t.pstrb[0]) maxp    = w[7:0];
      CSR_ERR_MASK:    err_mask = ((err_mask & ~m) | (w & m)) & ERR_BITS;
      CSR_ERR_STATUS:  clr |= (w & m & ERR_BITS);
      default: ;       // RO: ignored
    endcase
  endfunction

  //================================================================
  // Main loop: edge P is finished at the next clock event
  //================================================================
  task run_phase(uvm_phase phase);
    time p_t;
    bit  p_seen = 0;
    bit  p_run;
    forever begin
      @(vif.mon_cb);
      if (p_seen) finish_edge(p_t, p_run, vif.mon_cb.rst_n === 1'b1);
      p_t    = $time;
      p_run  = (vif.mon_cb.rst_n === 1'b1);   // rst_n going into this edge
      p_seen = 1;
    end
  endtask

  // run      : the DUT was out of reset at edge t
  // pin_ok   : no reset arrived between t and now, so the error pin sampled
  //            now is the value the DUT settled to after t
  function void finish_edge(time t, bit run, bit pin_ok);
    switch_edge_pred ep = switch_edge_pred::type_id::create("edge");
    ep.edge_t = t;
    if (!run) begin
      reset_model();
      discard_upto(t);
      ep.in_reset = 1;
    end else begin
      process_edge(t);
      ep.check_pin = pin_ok;
    end
    ep.err_status = err_status;
    ep.err_mask   = err_mask;
    ep.exp_error  = |(err_status & err_mask);
    edge_ap.write(ep);
  endfunction

  function void discard_upto(time t);
    apb_master_tx a;
    stream_beat   b;
    while (apb_fifo.try_peek(a) && a.stamp <= t) void'(apb_fifo.try_get(a));
    foreach (src_fifo[s])
      while (src_fifo[s].try_peek(b) && b.stamp <= t) void'(src_fifo[s].try_get(b));
  endfunction

  function void process_edge(time t);
    apb_master_tx apb_q[$];
    stream_beat   beat [2];
    bit [31:0]    set = 0;
    bit [31:0]    clr = 0;
    bit [4:0]     e5  [2];
    bit [31:0]    eh  [2];
    bit [31:0]    kept;

    // collect everything the monitors sampled at edge t
    begin
      apb_master_tx a;
      stream_beat   b;
      while (apb_fifo.try_peek(a) && a.stamp <= t) begin
        void'(apb_fifo.try_get(a));
        if (a.stamp != t) input_error("SB_TIME", $sformatf("APB access stamped %0t processed at edge %0t", a.stamp, t));
        apb_q.push_back(a);
      end
      foreach (src_fifo[s]) begin
        beat[s] = null;
        while (src_fifo[s].try_peek(b) && b.stamp <= t) begin
          void'(src_fifo[s].try_get(b));
          if (b.stamp != t)    input_error("SB_TIME", $sformatf("src%0d beat stamped %0t processed at edge %0t", s+1, b.stamp, t));
          if (beat[s] != null) input_error("SB_TIME", $sformatf("src%0d: two beats in one cycle", s+1));
          beat[s] = b;
        end
      end
    end

    // 1. APB responses predicted from the state before this edge
    foreach (apb_q[i]) begin
      switch_csr_pred p = switch_csr_pred::type_id::create("csr_pred");
      p.obs       = apb_q[i];
      p.exp_err   = !mapped(apb_q[i].paddr);
      p.exp_rdata = read_model(apb_q[i].paddr);
      csr_ap.write(p);
    end

    // 2. overlap check one clock after a range write
    if (overlap_pending) begin
      overlap_pending = 0;
      if (ranges_overlap()) set[E_OVERLAP] = 1;
    end

    // 3. source beats with the configuration before this edge
    foreach (beat[s]) begin
      e5[s] = 0;
      eh[s] = 0;
      if (beat[s] != null) ingress(s, beat[s], e5[s], eh[s]);
    end
    set |= {19'b0, e5[1], 3'b0, e5[0]};

    // 4. APB writes
    foreach (apb_q[i])
      if (apb_q[i].pwrite == APB_WRITE) apb_write(apb_q[i], clr);

    // 5. status update: set wins over clear; first-error header capture
    kept = err_status & ~clr;
    if (|e5[0] && !(|kept[4:0]))  err_hdr[0] = eh[0];
    if (|e5[1] && !(|kept[12:8])) err_hdr[1] = eh[1];
    if (set & clr) n_set_clr_collision++;
    sample_err(set, clr);
    err_status = kept | set;
  endfunction

  function void report_phase(uvm_phase phase);
    `uvm_info(get_type_name(), $sformatf({"\n----------------- Switch reference model ------------\n",
              " headers  src1=%0d src2=%0d\n",
              " fwd      src1=%0d src2=%0d\n",
              " dropped  src1=%0d src2=%0d\n",
              " set/clear collisions %0d, input errors %0d\n",
              "-----------------------------------------------------"},
              n_hdr[0], n_hdr[1], n_fwd[0], n_fwd[1], n_drop[0], n_drop[1],
              n_set_clr_collision, n_input_err), UVM_LOW)
  endfunction

endclass : switch_ref_model

`endif
