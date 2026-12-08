/***************************************************************
 Project name                  : Switch IP
 File Name                     : switch_err_expect.sv
 Module/class Name             : switch_err_expect
 Author                        : Vijay Bogati
 Description                   : Expected-error catcher for negative tests: a sequence declares how many UVM_ERRORs of a given ID it expects; those are demoted to UVM_INFO and tagged [EXPECTED], any further ones stay errors, and expected errors that never fired are reported
***************************************************************/
`ifndef SWITCH_ERR_EXPECT_SV
`define SWITCH_ERR_EXPECT_SV

//------------------------------------------------------------------
// Usage (from a virtual sequence):
//   expect_error("SB_PSLVERR", 1);     // before the stimulus
//   ... stimulus that must trigger exactly one SB_PSLVERR ...
//   check_expected_errors();           // optional: check now and re-arm
// Anything still outstanding is checked again in the env's check_phase.
//------------------------------------------------------------------
class switch_err_expect extends uvm_report_catcher;
  `uvm_object_utils(switch_err_expect)

  protected int unsigned exp_n [string];   // errors expected per ID
  protected int unsigned hit_n [string];   // errors absorbed per ID

  function new(string name = "switch_err_expect");
    super.new(name);
  endfunction

  function void expect_error(string id, int unsigned n = 1);
    if (!exp_n.exists(id)) begin
      exp_n[id] = 0;
      hit_n[id] = 0;
    end
    exp_n[id] += n;
  endfunction

  virtual function action_e catch();
    string id = get_id();
    if (get_severity() == UVM_ERROR && exp_n.exists(id) && hit_n[id] < exp_n[id]) begin
      hit_n[id]++;
      set_severity(UVM_INFO);
      set_action(UVM_DISPLAY);
      set_message({"[EXPECTED] ", get_message()});
    end
    return THROW;
  endfunction

  // report every ID whose expected count was not reached, then forget them
  function void check_all(string where = "");
    foreach (exp_n[id])
      if (hit_n[id] != exp_n[id])
        `uvm_error("ERR_EXPECT", $sformatf("%s%0d %s error(s) expected, %0d seen",
                                           (where == "") ? "" : {where, ": "}, exp_n[id], id, hit_n[id]))
    exp_n.delete();
    hit_n.delete();
  endfunction

endclass : switch_err_expect

`endif
