`timescale 1ns / 1ps
module eth_subsystem_40g(
    input wire          sys_rst_n,
    input wire          axil_aclk,
    input wire          qsfp0_refclk_p,
    input wire          qsfp0_refclk_n,
    input wire          qsfp1_refclk_p,
    input wire          qsfp1_refclk_n,

    input  wire [3:0]   qsfp0_rxp_in,                                            // input wire [3 : 0] gt_rxp_in_0
    input  wire [3:0]   qsfp0_rxn_in,                                            // input wire [3 : 0] gt_rxn_in_0
    output wire [3:0]   qsfp0_txp_out,                                          // output wire [3 : 0] gt_txp_out_0
    output wire [3:0]   qsfp0_txn_out,                                          // output wire [3 : 0] gt_txn_out_0
    input  wire [3:0]   qsfp1_rxp_in,                                            // input wire [3 : 0] gt_rxp_in_1
    input  wire [3:0]   qsfp1_rxn_in,                                            // input wire [3 : 0] gt_rxn_in_1
    output wire [3:0]   qsfp1_txp_out,                                          // output wire [3 : 0] gt_txp_out_1
    output wire [3:0]   qsfp1_txn_out,                                          // output wire [3 : 0] gt_txn_out_1

    output wire         cmac0_rx_clk,
    output wire         cmac1_rx_clk,
    output wire         cmac0_tx_clk,
    output wire         cmac1_tx_clk,
    
    output wire         s_axis_tx_tready_0,
    input wire          s_axis_tx_tvalid_0,
    input wire [255:0]  s_axis_tx_tdata_0 ,
    input wire          s_axis_tx_tuser_0 ,
    input wire [31:0]   s_axis_tx_tkeep_0 ,
    input wire          s_axis_tx_tlast_0 ,

    output wire         m_axis_rx_tvalid_0,                                  
    output wire [255:0] m_axis_rx_tdata_0,                                   
    output wire         m_axis_rx_tuser_0,                                   
    output wire [31:0]  m_axis_rx_tkeep_0,                                   
    output wire         m_axis_rx_tlast_0,     
    
    output wire         s_axis_tx_tready_1,
    input wire          s_axis_tx_tvalid_1,
    input wire [255:0]  s_axis_tx_tdata_1 ,
    input wire          s_axis_tx_tuser_1 ,
    input wire [31:0]   s_axis_tx_tkeep_1 ,
    input wire          s_axis_tx_tlast_1 ,

    output wire         m_axis_rx_tvalid_1,                                  
    output wire [255:0] m_axis_rx_tdata_1,                                   
    output wire         m_axis_rx_tuser_1,                                   
    output wire [31:0]  m_axis_rx_tkeep_1,                                   
    output wire         m_axis_rx_tlast_1,

    output wire         link_up_0,
    output wire         link_up_1,

    output wire [1:0]   mod_rst_done


);
    wire        mac0_fsm_reset;
	wire        mac1_fsm_reset;
	wire        mac0_Dynamic_reset;
	wire        mac1_Dynamic_reset;
     
	wire rx_reset_0;
    wire rx_reset_1;
	wire tx_reset_0;
    wire tx_reset_1;	

	
    wire        cmac0_rx_reset;
    wire        cmac1_rx_reset;   
    wire [3:0]  stat_rx_block_lock_0;
    wire [3:0]  stat_rx_block_lock_1;
	wire [3:0]  stat_rx_synced_0;
	wire [3:0]  stat_rx_synced_1;
	wire        stat_rx_misaligned_0;
	wire        stat_rx_misaligned_1;	
	wire        stat_rx_aligned_0;	
	wire        stat_rx_aligned_1;
	
    wire        stat_rx_status_0;
    wire        stat_rx_status_1;
    wire [1:0]  stat_rx_bad_fcs_0;
    wire [1:0]  stat_rx_bad_fcs_1;
    wire        stat_rx_packet_bad_fcs_0;
    wire        stat_rx_packet_bad_fcs_1;
    wire        stat_rx_local_fault_0;                       // output wire stat_rx_local_fault_0
    wire        stat_rx_local_fault_1;                       // output wire stat_rx_local_fault_1
    wire        stat_rx_remote_fault_0;
    wire        stat_rx_remote_fault_1;                       // output wire stat_rx_local_fault_1
    wire        cmac0_tx_reset;
    wire        cmac1_tx_reset;
    wire        stat_tx_frame_error_0;
    wire        stat_tx_frame_error_1;
	wire        stat_tx_underflow_err_0;
	wire        stat_tx_overflow_err_0;
	wire        stat_tx_underflow_err_1;
	wire        stat_tx_overflow_err_1;	

	
	

   wire        ctl_tx_send_rfi_0; 
	assign ctl_tx_send_rfi_0 = ~(&stat_rx_block_lock_0);
    wire        ctl_tx_send_rfi_1; 
	assign ctl_tx_send_rfi_1 = ~(&stat_rx_block_lock_1);

    wire        sys_rst;
    
    assign      link_up_0 = stat_rx_block_lock_0 & stat_rx_status_0; // & !stat_rx_local_fault_0;
    assign      link_up_1 = stat_rx_block_lock_1 & stat_rx_status_1; // & !stat_rx_local_fault_1;

  wire mod_rst_done_t;
  // Reset is clocked by the 125MHz AXI-Lite clock
  generic_reset #(
    .NUM_INPUT_CLK  (2),
    .RESET_DURATION (10)
  ) reset_inst (
    .mod_rstn     (sys_rst_n),
    .mod_rst_done (mod_rst_done_t),
    .clk          ({cmac0_rx_clk, cmac1_rx_clk}),
    .rstn         ({cmac0_rstn, cmac1_rstn})
  );
  assign mod_rst_done = {mod_rst_done_t,mod_rst_done_t};
  
  




  

l_ethernet_0 l_ethernet_inst0 (
    .gt_rxp_in_0(qsfp0_rxp_in[0]),                                            // input wire gt_rxp_in_0
    .gt_rxp_in_1(qsfp0_rxp_in[1]),                                            // input wire gt_rxp_in_1
    .gt_rxp_in_2(qsfp0_rxp_in[2]),                                            // input wire gt_rxp_in_2
    .gt_rxp_in_3(qsfp0_rxp_in[3]),                                            // input wire gt_rxp_in_3
    .gt_rxn_in_0(qsfp0_rxn_in[0]),                                            // input wire gt_rxn_in_0
    .gt_rxn_in_1(qsfp0_rxn_in[1]),                                            // input wire gt_rxn_in_1
    .gt_rxn_in_2(qsfp0_rxn_in[2]),                                            // input wire gt_rxn_in_2
    .gt_rxn_in_3(qsfp0_rxn_in[3]),                                            // input wire gt_rxn_in_3
    .gt_txp_out_0(qsfp0_txp_out[0]),                                          // output wire gt_txp_out_0
    .gt_txp_out_1(qsfp0_txp_out[1]),                                          // output wire gt_txp_out_1
    .gt_txp_out_2(qsfp0_txp_out[2]),                                          // output wire gt_txp_out_2
    .gt_txp_out_3(qsfp0_txp_out[3]),                                          // output wire gt_txp_out_3
    .gt_txn_out_0(qsfp0_txn_out[0]),                                          // output wire gt_txn_out_0
    .gt_txn_out_1(qsfp0_txn_out[1]),                                          // output wire gt_txn_out_1
    .gt_txn_out_2(qsfp0_txn_out[2]),                                          // output wire gt_txn_out_2
    .gt_txn_out_3(qsfp0_txn_out[3]),                                          // output wire gt_txn_out_3

    .txoutclksel_in_0(12'b101101101101),                     // input wire [11 : 0] txoutclksel_in_0
    .rxoutclksel_in_0(12'b101101101101),                     // input wire [11 : 0] rxoutclksel_in_0
    .gtwiz_reset_tx_datapath_0(1'b0),                        // input wire [0 : 0] gtwiz_reset_tx_datapath_0
    .gtwiz_reset_rx_datapath_0(1'b0),                        // input wire [0 : 0] gtwiz_reset_rx_datapath_0
    .rxrecclkout_0(),                                        // output wire [3 : 0] rxrecclkout_0
    .sys_reset(mac0_fsm_reset|mac0_Dynamic_reset),                                     // input wire sys_reset
    .dclk(axil_aclk),                                        // input wire dclk
    .tx_clk_out_0(cmac0_tx_clk),                             // output wire tx_clk_out_0
    .rx_clk_out_0(cmac0_rx_clk),                             // output wire rx_clk_out_0
    .gt_refclk_p(qsfp0_refclk_p),                            // input wire gt_refclk_p
    .gt_refclk_n(qsfp0_refclk_n),                            // input wire gt_refclk_n
    .gt_refclk_out(),                                        // output wire gt_refclk_out
    .gtpowergood_out_0(),                                    // output wire [3 : 0] gtpowergood_out_0
    .rx_reset_0(rx_reset_0),                                       // input wire rx_reset_0
    .user_rx_reset_0(cmac0_rx_reset),                        // output wire user_rx_reset_0

    .rx_axis_tvalid_0(m_axis_rx_tvalid_0 ),                                   // output wire rx_axis_tvalid_0
    .rx_axis_tdata_0( m_axis_rx_tdata_0 ),                                    // output wire [255 : 0] rx_axis_tdata_0
    .rx_axis_tuser_0( m_axis_rx_tuser_0 ),                                    // output wire [0 : 0] rx_axis_tuser_0
    .rx_axis_tkeep_0( m_axis_rx_tkeep_0 ),                                    // output wire [31 : 0] rx_axis_tkeep_0
    .rx_axis_tlast_0( m_axis_rx_tlast_0 ),                                    // output wire rx_axis_tlast_0
    .ctl_rx_test_pattern_0(1'b0),                                             // input wire ctl_rx_test_pattern_0
    .ctl_rx_enable_0(1'b1),                                                   // input wire ctl_rx_enable_0
    .ctl_rx_delete_fcs_0(1'b1),                            // input wire ctl_rx_delete_fcs_0
    .ctl_rx_ignore_fcs_0(1'b0),                            // input wire ctl_rx_ignore_fcs_0
    .ctl_rx_max_packet_len_0(15'd16384),                    // input wire [14 : 0] ctl_rx_max_packet_len_0
    .ctl_rx_min_packet_len_0(8'd64),                    // input wire [7 : 0] ctl_rx_min_packet_len_0
    .ctl_rx_check_sfd_0(1'b1),                              // input wire ctl_rx_check_sfd_0
    .ctl_rx_check_preamble_0(1'b1),                    // input wire ctl_rx_check_preamble_0
    .ctl_rx_process_lfi_0(1'b0),                          // input wire ctl_rx_process_lfi_0
    .ctl_rx_force_resync_0(1'b0),                        // input wire ctl_rx_force_resync_0
    .stat_rx_block_lock_0(stat_rx_block_lock_0),    // output wire [3 : 0] stat_rx_block_lock_0
    .stat_rx_framing_err_valid_0_0(),               // output wire stat_rx_framing_err_valid_0_0
    .stat_rx_framing_err_0_0(),                     // output wire stat_rx_framing_err_0_0
    .stat_rx_framing_err_valid_1_0(),               // output wire stat_rx_framing_err_valid_1_0
    .stat_rx_framing_err_1_0(),                     // output wire stat_rx_framing_err_1_0
    .stat_rx_framing_err_valid_2_0(),               // output wire stat_rx_framing_err_valid_2_0
    .stat_rx_framing_err_2_0(),                     // output wire stat_rx_framing_err_2_0
    .stat_rx_framing_err_valid_3_0(),               // output wire stat_rx_framing_err_valid_3_0
    .stat_rx_framing_err_3_0(),                     // output wire stat_rx_framing_err_3_0
    .stat_rx_vl_demuxed_0(),                        // output wire [3 : 0] stat_rx_vl_demuxed_0
    .stat_rx_vl_number_0_0(),                       // output wire [1 : 0] stat_rx_vl_number_0_0
    .stat_rx_vl_number_1_0(),                       // output wire [1 : 0] stat_rx_vl_number_1_0
    .stat_rx_vl_number_2_0(),                       // output wire [1 : 0] stat_rx_vl_number_2_0
    .stat_rx_vl_number_3_0(),                       // output wire [1 : 0] stat_rx_vl_number_3_0
    .stat_rx_synced_0(stat_rx_synced_0),                            // output wire [3 : 0] stat_rx_synced_0
    .stat_rx_synced_err_0(),                        // output wire [3 : 0] stat_rx_synced_err_0
    .stat_rx_mf_len_err_0(),                        // output wire [3 : 0] stat_rx_mf_len_err_0
    .stat_rx_mf_repeat_err_0(),                     // output wire [3 : 0] stat_rx_mf_repeat_err_0
    .stat_rx_mf_err_0(),                            // output wire [3 : 0] stat_rx_mf_err_0
    .stat_rx_misaligned_0(stat_rx_misaligned_0),                        // output wire stat_rx_misaligned_0
    .stat_rx_aligned_err_0(),                       // output wire stat_rx_aligned_err_0
    .stat_rx_bip_err_0_0(),                         // output wire stat_rx_bip_err_0_0
    .stat_rx_bip_err_1_0(),                         // output wire stat_rx_bip_err_1_0
    .stat_rx_bip_err_2_0(),                         // output wire stat_rx_bip_err_2_0
    .stat_rx_bip_err_3_0(),                         // output wire stat_rx_bip_err_3_0
    .stat_rx_aligned_0(stat_rx_aligned_0),                           // output wire stat_rx_aligned_0
    .stat_rx_hi_ber_0(),                            // output wire stat_rx_hi_ber_0
    .stat_rx_status_0(stat_rx_status_0),                            // output wire stat_rx_status_0
    .stat_rx_bad_code_0(),                          // output wire [1 : 0] stat_rx_bad_code_0
    .stat_rx_total_packets_0(),                     // output wire [1 : 0] stat_rx_total_packets_0
    .stat_rx_total_good_packets_0(),                // output wire stat_rx_total_good_packets_0
    .stat_rx_total_bytes_0(),                       // output wire [5 : 0] stat_rx_total_bytes_0
    .stat_rx_total_good_bytes_0(),                  // output wire [13 : 0] stat_rx_total_good_bytes_0
    .stat_rx_packet_small_0(),                      // output wire [1 : 0] stat_rx_packet_small_0
    .stat_rx_jabber_0(),                            // output wire stat_rx_jabber_0
    .stat_rx_packet_large_0(),                      // output wire stat_rx_packet_large_0
    .stat_rx_oversize_0(),                          // output wire stat_rx_oversize_0
    .stat_rx_undersize_0(),                         // output wire [1 : 0] stat_rx_undersize_0
    .stat_rx_toolong_0(),                           // output wire stat_rx_toolong_0
    .stat_rx_fragment_0(),                          // output wire [1 : 0] stat_rx_fragment_0
    .stat_rx_packet_64_bytes_0(),                   // output wire stat_rx_packet_64_bytes_0
    .stat_rx_packet_65_127_bytes_0(),               // output wire stat_rx_packet_65_127_bytes_0
    .stat_rx_packet_128_255_bytes_0(),              // output wire stat_rx_packet_128_255_bytes_0
    .stat_rx_packet_256_511_bytes_0(),              // output wire stat_rx_packet_256_511_bytes_0
    .stat_rx_packet_512_1023_bytes_0(),             // output wire stat_rx_packet_512_1023_bytes_0
    .stat_rx_packet_1024_1518_bytes_0(),            // output wire stat_rx_packet_1024_1518_bytes_0
    .stat_rx_packet_1519_1522_bytes_0(),            // output wire stat_rx_packet_1519_1522_bytes_0
    .stat_rx_packet_1523_1548_bytes_0(),            // output wire stat_rx_packet_1523_1548_bytes_0
    .stat_rx_bad_fcs_0(stat_rx_bad_fcs_0),          // output wire [1 : 0] stat_rx_bad_fcs_0
    .stat_rx_packet_bad_fcs_0(stat_rx_packet_bad_fcs_0),                    // output wire stat_rx_packet_bad_fcs_0
    .stat_rx_stomped_fcs_0(),                       // output wire [1 : 0] stat_rx_stomped_fcs_0
    .stat_rx_packet_1549_2047_bytes_0(),            // output wire stat_rx_packet_1549_2047_bytes_0
    .stat_rx_packet_2048_4095_bytes_0(),            // output wire stat_rx_packet_2048_4095_bytes_0
    .stat_rx_packet_4096_8191_bytes_0(),            // output wire stat_rx_packet_4096_8191_bytes_0
    .stat_rx_packet_8192_9215_bytes_0(),            // output wire stat_rx_packet_8192_9215_bytes_0
    .stat_rx_bad_preamble_0(),                      // output wire stat_rx_bad_preamble_0
    .stat_rx_bad_sfd_0(),                           // output wire stat_rx_bad_sfd_0
    .stat_rx_got_signal_os_0(),                     // output wire stat_rx_got_signal_os_0
    .stat_rx_test_pattern_mismatch_0(),             // output wire [1 : 0] stat_rx_test_pattern_mismatch_0
    .stat_rx_truncated_0(),                         // output wire stat_rx_truncated_0
    .stat_rx_local_fault_0(stat_rx_local_fault_0),  // output wire stat_rx_local_fault_0
    .stat_rx_remote_fault_0(stat_rx_remote_fault_0),// output wire stat_rx_remote_fault_0
    .stat_rx_internal_local_fault_0(),              // output wire stat_rx_internal_local_fault_0
    .stat_rx_received_local_fault_0(),              // output wire stat_rx_received_local_fault_0
    .tx_reset_0(tx_reset_0),                        // input wire tx_reset_0
    .user_tx_reset_0(cmac0_tx_reset),                             // output wire user_tx_reset_0
    .tx_unfout_0(),                                 // output wire tx_unfout_0

    .tx_axis_tready_0( s_axis_tx_tready_0 ),        // output wire tx_axis_tready_0
    .tx_axis_tvalid_0( s_axis_tx_tvalid_0 ),        // input wire tx_axis_tvalid_0
    .tx_axis_tdata_0(  s_axis_tx_tdata_0  ),        // input wire [255 : 0] tx_axis_tdata_0
    .tx_axis_tuser_0(  s_axis_tx_tuser_0  ),        // input wire [0 : 0] tx_axis_tuser_0
    .tx_axis_tkeep_0(  s_axis_tx_tkeep_0  ),        // input wire [31 : 0] tx_axis_tkeep_0
    .tx_axis_tlast_0(  s_axis_tx_tlast_0  ),        // input wire tx_axis_tlast_0
    .stat_tx_total_packets_0(),                     // output wire stat_tx_total_packets_0
    .stat_tx_total_bytes_0(),                       // output wire [4 : 0] stat_tx_total_bytes_0
    .stat_tx_total_good_packets_0(),                // output wire stat_tx_total_good_packets_0
    .stat_tx_total_good_bytes_0(),                  // output wire [13 : 0] stat_tx_total_good_bytes_0
    .stat_tx_packet_64_bytes_0(),                   // output wire stat_tx_packet_64_bytes_0
    .stat_tx_packet_65_127_bytes_0(),               // output wire stat_tx_packet_65_127_bytes_0
    .stat_tx_packet_128_255_bytes_0(),              // output wire stat_tx_packet_128_255_bytes_0
    .stat_tx_packet_256_511_bytes_0(),              // output wire stat_tx_packet_256_511_bytes_0
    .stat_tx_packet_512_1023_bytes_0(),             // output wire stat_tx_packet_512_1023_bytes_0
    .stat_tx_packet_1024_1518_bytes_0(),            // output wire stat_tx_packet_1024_1518_bytes_0
    .stat_tx_packet_1519_1522_bytes_0(),            // output wire stat_tx_packet_1519_1522_bytes_0
    .stat_tx_packet_1523_1548_bytes_0(),            // output wire stat_tx_packet_1523_1548_bytes_0
    .stat_tx_packet_small_0(),                      // output wire stat_tx_packet_small_0
    .stat_tx_packet_large_0(),                      // output wire stat_tx_packet_large_0
    .stat_tx_packet_2048_4095_bytes_0(),            // output wire stat_tx_packet_2048_4095_bytes_0
    .stat_tx_packet_4096_8191_bytes_0(),            // output wire stat_tx_packet_4096_8191_bytes_0
    .stat_tx_packet_8192_9215_bytes_0(),            // output wire stat_tx_packet_8192_9215_bytes_0
    .stat_tx_bad_fcs_0(),                           // output wire stat_tx_bad_fcs_0
    .stat_tx_frame_error_0(stat_tx_frame_error_0),                       // output wire stat_tx_frame_error_0
    .stat_tx_local_fault_0(),                       // output wire stat_tx_local_fault_0
    .stat_tx_underflow_err_0(stat_tx_underflow_err_0),                     // output wire stat_tx_underflow_err_0
    .stat_tx_overflow_err_0(stat_tx_overflow_err_0),                      // output wire stat_tx_overflow_err_0

    .ctl_tx_test_pattern_0(1'b0),       // input wire ctl_tx_test_pattern_0
    .ctl_tx_enable_0(1'b1),                   // input wire ctl_tx_enable_0
    .ctl_tx_fcs_ins_enable_0(1'b1),   // input wire ctl_tx_fcs_ins_enable_0
    .ctl_tx_send_lfi_0(1'b0),               // input wire ctl_tx_send_lfi_0
//    .ctl_tx_send_rfi_0(ctl_tx_send_rfi_0),               // input wire ctl_tx_send_rfi_0
	.ctl_tx_send_rfi_0(1'b0),               // input wire ctl_tx_send_rfi_0
    .ctl_tx_send_idle_0(1'b0),             // input wire ctl_tx_send_idle_0
    .ctl_tx_ignore_fcs_0(1'b0),           // input wire ctl_tx_ignore_fcs_0
    .gt_loopback_in_0(12'b000000000000),                 // input wire [11 : 0] gt_loopback_in_0
    .rx_core_clk_0(cmac0_rx_clk)                        // input wire rx_core_clk_0
  );




  

l_ethernet_0_pkt_gen_mon i_l_ethernet_0_pkt_gen_mon_0(
    .gen_clk            (cmac0_tx_clk),
    .mon_clk            (cmac0_rx_clk),
    .dclk               (axil_aclk),
    .usr_fsm_clk        (axil_aclk),
    .sys_reset          (~sys_rst_n),
    .rx_reset           (rx_reset_0),
    .user_rx_reset      (cmac0_rx_reset),
    .stat_rx_block_lock (stat_rx_block_lock_0),
    .stat_rx_synced     (stat_rx_synced_0),
    .stat_rx_aligned    (stat_rx_aligned_0),
    .stat_rx_status     (stat_rx_status_0),
    .tx_reset           (tx_reset_0),
    .user_tx_reset      (cmac0_tx_reset),
	.mac_fsm_reset      (mac0_fsm_reset),
	.Dynamic_reset      (mac0_Dynamic_reset)
    );


  l_ethernet_1 l_ethernet_inst1 (
    .gt_rxp_in_0(qsfp1_rxp_in[0]),                                            // input wire gt_rxp_in_0
    .gt_rxp_in_1(qsfp1_rxp_in[1]),                                            // input wire gt_rxp_in_1
    .gt_rxp_in_2(qsfp1_rxp_in[2]),                                            // input wire gt_rxp_in_2
    .gt_rxp_in_3(qsfp1_rxp_in[3]),                                            // input wire gt_rxp_in_3
    .gt_rxn_in_0(qsfp1_rxn_in[0]),                                            // input wire gt_rxn_in_0
    .gt_rxn_in_1(qsfp1_rxn_in[1]),                                            // input wire gt_rxn_in_1
    .gt_rxn_in_2(qsfp1_rxn_in[2]),                                            // input wire gt_rxn_in_2
    .gt_rxn_in_3(qsfp1_rxn_in[3]),                                            // input wire gt_rxn_in_3
    .gt_txp_out_0(qsfp1_txp_out[0]),                                          // output wire gt_txp_out_0
    .gt_txp_out_1(qsfp1_txp_out[1]),                                          // output wire gt_txp_out_1
    .gt_txp_out_2(qsfp1_txp_out[2]),                                          // output wire gt_txp_out_2
    .gt_txp_out_3(qsfp1_txp_out[3]),                                          // output wire gt_txp_out_3
    .gt_txn_out_0(qsfp1_txn_out[0]),                                          // output wire gt_txn_out_0
    .gt_txn_out_1(qsfp1_txn_out[1]),                                          // output wire gt_txn_out_1
    .gt_txn_out_2(qsfp1_txn_out[2]),                                          // output wire gt_txn_out_2
    .gt_txn_out_3(qsfp1_txn_out[3]),                                          // output wire gt_txn_out_3

    .txoutclksel_in_0(12'b101101101101),                     // input wire [11 : 0] txoutclksel_in_0
    .rxoutclksel_in_0(12'b101101101101),                     // input wire [11 : 0] rxoutclksel_in_0
    .gtwiz_reset_tx_datapath_0(1'b0),                        // input wire [0 : 0] gtwiz_reset_tx_datapath_0
    .gtwiz_reset_rx_datapath_0(1'b0),                        // input wire [0 : 0] gtwiz_reset_rx_datapath_0
    .rxrecclkout_0(),                                        // output wire [3 : 0] rxrecclkout_0
    .sys_reset(mac1_fsm_reset|mac1_Dynamic_reset),                                     // input wire sys_reset
    .dclk(axil_aclk),                                        // input wire dclk
    .tx_clk_out_0(cmac1_tx_clk),                             // output wire tx_clk_out_0
    .rx_clk_out_0(cmac1_rx_clk),                             // output wire rx_clk_out_0
    .gt_refclk_p(qsfp1_refclk_p),                            // input wire gt_refclk_p
    .gt_refclk_n(qsfp1_refclk_n),                            // input wire gt_refclk_n
    .gt_refclk_out(),                                        // output wire gt_refclk_out
    .gtpowergood_out_0(),                                    // output wire [3 : 0] gtpowergood_out_0
    .rx_reset_0(rx_reset_1),                                       // input wire rx_reset_0
    .user_rx_reset_0(cmac1_rx_reset),                        // output wire user_rx_reset_0

    .rx_axis_tvalid_0(m_axis_rx_tvalid_1 ),                                   // output wire rx_axis_tvalid_0
    .rx_axis_tdata_0( m_axis_rx_tdata_1 ),                                    // output wire [255 : 0] rx_axis_tdata_0
    .rx_axis_tuser_0( m_axis_rx_tuser_1 ),                                    // output wire [0 : 0] rx_axis_tuser_0
    .rx_axis_tkeep_0( m_axis_rx_tkeep_1 ),                                    // output wire [31 : 0] rx_axis_tkeep_0
    .rx_axis_tlast_0( m_axis_rx_tlast_1 ),                                    // output wire rx_axis_tlast_0
    .ctl_rx_test_pattern_0(1'b0),                                             // input wire ctl_rx_test_pattern_0
    .ctl_rx_enable_0(1'b1),                                                   // input wire ctl_rx_enable_0
    .ctl_rx_delete_fcs_0(1'b1),                            // input wire ctl_rx_delete_fcs_0
    .ctl_rx_ignore_fcs_0(1'b0),                            // input wire ctl_rx_ignore_fcs_0
    .ctl_rx_max_packet_len_0(15'd16384),                    // input wire [14 : 0] ctl_rx_max_packet_len_0
    .ctl_rx_min_packet_len_0(8'd64),                    // input wire [7 : 0] ctl_rx_min_packet_len_0
    .ctl_rx_check_sfd_0(1'b1),                              // input wire ctl_rx_check_sfd_0
    .ctl_rx_check_preamble_0(1'b1),                    // input wire ctl_rx_check_preamble_0
    .ctl_rx_process_lfi_0(1'b0),                          // input wire ctl_rx_process_lfi_0
    .ctl_rx_force_resync_0(1'b0),                        // input wire ctl_rx_force_resync_0
    .stat_rx_block_lock_0(stat_rx_block_lock_1),    // output wire [3 : 0] stat_rx_block_lock_0
    .stat_rx_framing_err_valid_0_0(),               // output wire stat_rx_framing_err_valid_0_0
    .stat_rx_framing_err_0_0(),                     // output wire stat_rx_framing_err_0_0
    .stat_rx_framing_err_valid_1_0(),               // output wire stat_rx_framing_err_valid_1_0
    .stat_rx_framing_err_1_0(),                     // output wire stat_rx_framing_err_1_0
    .stat_rx_framing_err_valid_2_0(),               // output wire stat_rx_framing_err_valid_2_0
    .stat_rx_framing_err_2_0(),                     // output wire stat_rx_framing_err_2_0
    .stat_rx_framing_err_valid_3_0(),               // output wire stat_rx_framing_err_valid_3_0
    .stat_rx_framing_err_3_0(),                     // output wire stat_rx_framing_err_3_0
    .stat_rx_vl_demuxed_0(),                        // output wire [3 : 0] stat_rx_vl_demuxed_0
    .stat_rx_vl_number_0_0(),                       // output wire [1 : 0] stat_rx_vl_number_0_0
    .stat_rx_vl_number_1_0(),                       // output wire [1 : 0] stat_rx_vl_number_1_0
    .stat_rx_vl_number_2_0(),                       // output wire [1 : 0] stat_rx_vl_number_2_0
    .stat_rx_vl_number_3_0(),                       // output wire [1 : 0] stat_rx_vl_number_3_0
    .stat_rx_synced_0(stat_rx_synced_1),                            // output wire [3 : 0] stat_rx_synced_0
    .stat_rx_synced_err_0(),                        // output wire [3 : 0] stat_rx_synced_err_0
    .stat_rx_mf_len_err_0(),                        // output wire [3 : 0] stat_rx_mf_len_err_0
    .stat_rx_mf_repeat_err_0(),                     // output wire [3 : 0] stat_rx_mf_repeat_err_0
    .stat_rx_mf_err_0(),                            // output wire [3 : 0] stat_rx_mf_err_0
    .stat_rx_misaligned_0(stat_rx_misaligned_1),                        // output wire stat_rx_misaligned_0
    .stat_rx_aligned_err_0(),                       // output wire stat_rx_aligned_err_0
    .stat_rx_bip_err_0_0(),                         // output wire stat_rx_bip_err_0_0
    .stat_rx_bip_err_1_0(),                         // output wire stat_rx_bip_err_1_0
    .stat_rx_bip_err_2_0(),                         // output wire stat_rx_bip_err_2_0
    .stat_rx_bip_err_3_0(),                         // output wire stat_rx_bip_err_3_0
    .stat_rx_aligned_0(stat_rx_aligned_1),                           // output wire stat_rx_aligned_0
    .stat_rx_hi_ber_0(),                            // output wire stat_rx_hi_ber_0
    .stat_rx_status_0(stat_rx_status_1),                            // output wire stat_rx_status_0
    .stat_rx_bad_code_0(),                          // output wire [1 : 0] stat_rx_bad_code_0
    .stat_rx_total_packets_0(),                     // output wire [1 : 0] stat_rx_total_packets_0
    .stat_rx_total_good_packets_0(),                // output wire stat_rx_total_good_packets_0
    .stat_rx_total_bytes_0(),                       // output wire [5 : 0] stat_rx_total_bytes_0
    .stat_rx_total_good_bytes_0(),                  // output wire [13 : 0] stat_rx_total_good_bytes_0
    .stat_rx_packet_small_0(),                      // output wire [1 : 0] stat_rx_packet_small_0
    .stat_rx_jabber_0(),                            // output wire stat_rx_jabber_0
    .stat_rx_packet_large_0(),                      // output wire stat_rx_packet_large_0
    .stat_rx_oversize_0(),                          // output wire stat_rx_oversize_0
    .stat_rx_undersize_0(),                         // output wire [1 : 0] stat_rx_undersize_0
    .stat_rx_toolong_0(),                           // output wire stat_rx_toolong_0
    .stat_rx_fragment_0(),                          // output wire [1 : 0] stat_rx_fragment_0
    .stat_rx_packet_64_bytes_0(),                   // output wire stat_rx_packet_64_bytes_0
    .stat_rx_packet_65_127_bytes_0(),               // output wire stat_rx_packet_65_127_bytes_0
    .stat_rx_packet_128_255_bytes_0(),              // output wire stat_rx_packet_128_255_bytes_0
    .stat_rx_packet_256_511_bytes_0(),              // output wire stat_rx_packet_256_511_bytes_0
    .stat_rx_packet_512_1023_bytes_0(),             // output wire stat_rx_packet_512_1023_bytes_0
    .stat_rx_packet_1024_1518_bytes_0(),            // output wire stat_rx_packet_1024_1518_bytes_0
    .stat_rx_packet_1519_1522_bytes_0(),            // output wire stat_rx_packet_1519_1522_bytes_0
    .stat_rx_packet_1523_1548_bytes_0(),            // output wire stat_rx_packet_1523_1548_bytes_0
    .stat_rx_bad_fcs_0(stat_rx_bad_fcs_1),          // output wire [1 : 0] stat_rx_bad_fcs_0
    .stat_rx_packet_bad_fcs_0(stat_rx_packet_bad_fcs_1),                    // output wire stat_rx_packet_bad_fcs_0
    .stat_rx_stomped_fcs_0(),                       // output wire [1 : 0] stat_rx_stomped_fcs_0
    .stat_rx_packet_1549_2047_bytes_0(),            // output wire stat_rx_packet_1549_2047_bytes_0
    .stat_rx_packet_2048_4095_bytes_0(),            // output wire stat_rx_packet_2048_4095_bytes_0
    .stat_rx_packet_4096_8191_bytes_0(),            // output wire stat_rx_packet_4096_8191_bytes_0
    .stat_rx_packet_8192_9215_bytes_0(),            // output wire stat_rx_packet_8192_9215_bytes_0
    .stat_rx_bad_preamble_0(),                      // output wire stat_rx_bad_preamble_0
    .stat_rx_bad_sfd_0(),                           // output wire stat_rx_bad_sfd_0
    .stat_rx_got_signal_os_0(),                     // output wire stat_rx_got_signal_os_0
    .stat_rx_test_pattern_mismatch_0(),             // output wire [1 : 0] stat_rx_test_pattern_mismatch_0
    .stat_rx_truncated_0(),                         // output wire stat_rx_truncated_0
    .stat_rx_local_fault_0(stat_rx_local_fault_1),  // output wire stat_rx_local_fault_0
    .stat_rx_remote_fault_0(stat_rx_remote_fault_1),// output wire stat_rx_remote_fault_0
    .stat_rx_internal_local_fault_0(),              // output wire stat_rx_internal_local_fault_0
    .stat_rx_received_local_fault_0(),              // output wire stat_rx_received_local_fault_0
    .tx_reset_0(tx_reset_1),                        // input wire tx_reset_0
    .user_tx_reset_0(cmac1_tx_reset),                             // output wire user_tx_reset_0
    .tx_unfout_0(),                                 // output wire tx_unfout_0

    .tx_axis_tready_0( s_axis_tx_tready_1 ),        // output wire tx_axis_tready_0
    .tx_axis_tvalid_0( s_axis_tx_tvalid_1 ),        // input wire tx_axis_tvalid_0
    .tx_axis_tdata_0(  s_axis_tx_tdata_1  ),        // input wire [255 : 0] tx_axis_tdata_0
    .tx_axis_tuser_0(  s_axis_tx_tuser_1  ),        // input wire [0 : 0] tx_axis_tuser_0
    .tx_axis_tkeep_0(  s_axis_tx_tkeep_1  ),        // input wire [31 : 0] tx_axis_tkeep_0
    .tx_axis_tlast_0(  s_axis_tx_tlast_1  ),        // input wire tx_axis_tlast_0
    .stat_tx_total_packets_0(),                     // output wire stat_tx_total_packets_0
    .stat_tx_total_bytes_0(),                       // output wire [4 : 0] stat_tx_total_bytes_0
    .stat_tx_total_good_packets_0(),                // output wire stat_tx_total_good_packets_0
    .stat_tx_total_good_bytes_0(),                  // output wire [13 : 0] stat_tx_total_good_bytes_0
    .stat_tx_packet_64_bytes_0(),                   // output wire stat_tx_packet_64_bytes_0
    .stat_tx_packet_65_127_bytes_0(),               // output wire stat_tx_packet_65_127_bytes_0
    .stat_tx_packet_128_255_bytes_0(),              // output wire stat_tx_packet_128_255_bytes_0
    .stat_tx_packet_256_511_bytes_0(),              // output wire stat_tx_packet_256_511_bytes_0
    .stat_tx_packet_512_1023_bytes_0(),             // output wire stat_tx_packet_512_1023_bytes_0
    .stat_tx_packet_1024_1518_bytes_0(),            // output wire stat_tx_packet_1024_1518_bytes_0
    .stat_tx_packet_1519_1522_bytes_0(),            // output wire stat_tx_packet_1519_1522_bytes_0
    .stat_tx_packet_1523_1548_bytes_0(),            // output wire stat_tx_packet_1523_1548_bytes_0
    .stat_tx_packet_small_0(),                      // output wire stat_tx_packet_small_0
    .stat_tx_packet_large_0(),                      // output wire stat_tx_packet_large_0
    .stat_tx_packet_2048_4095_bytes_0(),            // output wire stat_tx_packet_2048_4095_bytes_0
    .stat_tx_packet_4096_8191_bytes_0(),            // output wire stat_tx_packet_4096_8191_bytes_0
    .stat_tx_packet_8192_9215_bytes_0(),            // output wire stat_tx_packet_8192_9215_bytes_0
    .stat_tx_bad_fcs_0(),                           // output wire stat_tx_bad_fcs_0
    .stat_tx_frame_error_0(stat_tx_frame_error_1),                       // output wire stat_tx_frame_error_0
    .stat_tx_local_fault_0(),                       // output wire stat_tx_local_fault_0
    .stat_tx_underflow_err_0(stat_tx_underflow_err_1),                     // output wire stat_tx_underflow_err_0
    .stat_tx_overflow_err_0(stat_tx_overflow_err_1),                      // output wire stat_tx_overflow_err_0

    .ctl_tx_test_pattern_0(1'b0),       // input wire ctl_tx_test_pattern_0
    .ctl_tx_enable_0(1'b1),                   // input wire ctl_tx_enable_0
    .ctl_tx_fcs_ins_enable_0(1'b1),   // input wire ctl_tx_fcs_ins_enable_0
    .ctl_tx_send_lfi_0(1'b0),               // input wire ctl_tx_send_lfi_0
//    .ctl_tx_send_rfi_0(ctl_tx_send_rfi_1),               // input wire ctl_tx_send_rfi_0
    .ctl_tx_send_rfi_0(1'b0),
    .ctl_tx_send_idle_0(1'b0),             // input wire ctl_tx_send_idle_0
    .ctl_tx_ignore_fcs_0(1'b0),           // input wire ctl_tx_ignore_fcs_0
    .gt_loopback_in_0(12'b000000000000),                 // input wire [11 : 0] gt_loopback_in_0
    .rx_core_clk_0(cmac1_rx_clk)                        // input wire rx_core_clk_0
  );

l_ethernet_0_pkt_gen_mon i_l_ethernet_0_pkt_gen_mon_1(
    .gen_clk            (cmac1_tx_clk),
    .mon_clk            (cmac1_rx_clk),
    .dclk               (axil_aclk),
    .usr_fsm_clk        (axil_aclk),
    .sys_reset          (~sys_rst_n),
    .rx_reset           (rx_reset_1),
    .user_rx_reset      (cmac1_rx_reset),
    .stat_rx_block_lock (stat_rx_block_lock_1),
    .stat_rx_synced     (stat_rx_synced_1),
    .stat_rx_aligned    (stat_rx_aligned_1),
    .stat_rx_status     (stat_rx_status_1),
    .tx_reset           (tx_reset_1),
    .user_tx_reset      (cmac1_tx_reset),
	.mac_fsm_reset      (mac1_fsm_reset),
	.Dynamic_reset      (mac1_Dynamic_reset)	
    );
	
endmodule