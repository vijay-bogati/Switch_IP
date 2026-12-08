/***************************************************************
 Project name                  : Switch IP
 File Name                     : switch_env_types.sv
 Module/class Name             : switch_outcome_e, ing_state_e, switch_exp_pkt, switch_csr_pred, switch_edge_pred
 Author                        : Vijay Bogati
 Description                   : Environment-wide constants, packet outcome enum and the transactions the reference model publishes to the scoreboard
***************************************************************/
`ifndef SWITCH_ENV_TYPES_SV
`define SWITCH_ENV_TYPES_SV

// CSR offsets
localparam bit [11:0] CSR_CTRL        = 12'h000;
localparam bit [11:0] CSR_ROUTE_CFG   = 12'h004;
localparam bit [11:0] CSR_MAX_PAYLOAD = 12'h008;
localparam bit [11:0] CSR_DEST1_BASE  = 12'h010;   // + 8*n, LIMIT at +4
localparam bit [11:0] CSR_DEST4_LIMIT = 12'h02C;
localparam bit [11:0] CSR_ERR_STATUS  = 12'h030;
localparam bit [11:0] CSR_ERR_MASK    = 12'h034;
localparam bit [11:0] CSR_ERR_HDR1    = 12'h038;
localparam bit [11:0] CSR_ERR_HDR2    = 12'h03C;
localparam bit [11:0] CSR_PKT_CNT1    = 12'h040;
localparam bit [11:0] CSR_PKT_CNT2    = 12'h044;
localparam bit [11:0] CSR_DROP_CNT    = 12'h048;
localparam bit [11:0] CSR_ID_VERSION  = 12'h04C;

localparam bit [31:0] ID_VERSION_VAL  = 32'h5357_0100;
localparam bit [31:0] ERR_BITS        = 32'h0001_1F1F;
localparam bit [7:0]  ROUTE_WMASK     = 8'hED;

// per-source ERR_STATUS bit positions (src2 = +8)
localparam int E_ILLEGAL  = 0;
localparam int E_DISABLED = 1;
localparam int E_UNMAPPED = 2;
localparam int E_SRCID    = 3;
localparam int E_LEN      = 4;
localparam int E_OVERLAP  = 16;

typedef enum int {
  OUT_FWD,          // forwarded, well formed
  OUT_LEN,          // payload_size 0 or > MAX_PAYLOAD (header)
  OUT_SRCID,
  OUT_UNMAPPED,
  OUT_ILLEGAL,
  OUT_DISABLED,
  OUT_EARLY_LAST,   // truncated: last before payload_size beats
  OUT_LATE_LAST     // truncated: no last after payload_size beats
} switch_outcome_e;

typedef enum int { ING_IDLE, ING_FWD, ING_DROP } ing_state_e;

//------------------------------------------------------------------
// Reference model -> scoreboard transactions
//------------------------------------------------------------------

// Expected packet at one destination. Published by the model when the
// header is accepted; the model keeps the handle and appends payload beats
// / sets 'complete' as the source packet proceeds (never after the matching
// destination packet can have ended: the DUT has 1 clock of latency).
class switch_exp_pkt extends uvm_object;
  `uvm_object_utils(switch_exp_pkt)
  int        src;
  int        dest;
  bit [31:0] beats[$];
  bit        complete;
  function new(string name = "switch_exp_pkt");
    super.new(name);
  endfunction
  function string convert2string();
    return $sformatf("exp src%0d->dest%0d hdr=0x%08h beats=%0d complete=%0b",
                     src+1, dest+1, beats.size() ? beats[0] : 0, beats.size(), complete);
  endfunction
endclass

// Predicted APB response for one observed access (model state before the edge)
class switch_csr_pred extends uvm_object;
  `uvm_object_utils(switch_csr_pred)
  apb_master_tx obs;
  bit           exp_err;
  bit [31:0]    exp_rdata;
  function new(string name = "switch_csr_pred");
    super.new(name);
  endfunction
endclass

// End of one clock edge: everything the model had to say about edge_t has
// been published. Carries the predicted error pin after the edge.
class switch_edge_pred extends uvm_object;
  `uvm_object_utils(switch_edge_pred)
  time       edge_t;
  bit        in_reset;     // edge_t was inside reset: drop all expectations
  bit        check_pin;    // no reset arrived before the pin could be observed
  bit        exp_error;
  bit [31:0] err_status;
  bit [31:0] err_mask;
  function new(string name = "switch_edge_pred");
    super.new(name);
  endfunction
endclass

`endif
