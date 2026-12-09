library IEEE;
use IEEE.std_logic_1164.all;
use IEEE.std_logic_unsigned.all;
use IEEE.std_logic_arith.all;  

library UNISIM;
use UNISIM.VCOMPONENTS.ALL;

entity Pre_resolver is
  port (
    clk                      : in  std_logic;
    cmac_rx_clk              : in  std_logic;
    reset                    : in  std_logic;
    
    cmac_rx_dataout          : in  std_logic_vector(511 downto 0);
    cmac_rx_enaout           : in  std_logic;           
    cmac_rx_sopout           : in  std_logic;
    cmac_rx_eopout           : in  std_logic;
    cmac_rx_errout           : in  std_logic;
    cmac_rx_mtyout           : in  std_logic_vector(5 downto 0);	
    
	rx_ena                 	 : out std_logic;
	rx_sop                   : out std_logic;
	rx_eop                   : out std_logic;
	rx_data                  : out std_logic_vector(511 downto 0);
	rx_rem                   : out std_logic_vector(5 downto 0);
	rx_len                   : out std_logic_vector(10 downto 0)
	
    );
end Pre_resolver;  

architecture Pre_resolver of Pre_resolver is

  signal rx_dataout                                 : std_logic_vector(511 downto 0);
  signal rx_enaout                                  : std_logic;
  signal rx_sopout                                  : std_logic;
  signal rx_eopout                                  : std_logic;
  signal rx_errout                                  : std_logic;
  signal rx_mtyout                                  : std_logic_vector(5 downto 0);	

  signal d1_rx_dataout                              : std_logic_vector(511 downto 0);
  signal d1_rx_enaout                               : std_logic;
  signal d1_rx_sopout                               : std_logic;
  signal d1_rx_eopout                               : std_logic;
  signal d1_rx_errout                               : std_logic;
  signal d1_rx_mtyout                               : std_logic_vector(5 downto 0);
                                                       
  signal Tfg_Rx_Pkt_Rdy                             :std_logic;
  signal D1_Tfg_Rx_Pkt_Rdy                          :std_logic;
  
  signal Ilkn_Rx_Buf_W_Data                         : std_logic_vector(519 downto 0);
  signal Ilkn_Rx_Buf_W_Addr                         : std_logic_vector(8 downto 0);
  signal Ilkn_Rx_Buf_Start_Addr                     : std_logic_vector(8 downto 0);
  signal Ilkn_Rx_Buf_Wen                            : std_logic;
  signal D1_Ilkn_Rx_Buf_Wen                         : std_logic;
  signal Ilkn_Rx_Buf_Wen_Flag                       : std_logic;
  signal Interlaken_Ilkn_Rx_Buf_R_Addr              : std_logic_vector(8 downto 0);
  signal temp_Ilkn_Rx_Buf_Wen                       : std_logic_vector(0 downto 0);  
                
  signal Pkt_Wr_Total_Len                           : std_logic_vector (13 downto 0);
  signal D1_Pkt_Wr_Total_Len                        : std_logic_vector (13 downto 0);  
  signal Ilkn_Rx_Buf_Wr_Cnt                         : std_logic_vector (8 downto 0);
  signal D1_Ilkn_Rx_Buf_Wr_Cnt                      : std_logic_vector (8 downto 0);
  
  signal Ilkn_Rx_Ctrl_Wen                           : std_logic;
  signal Ilkn_Rx_Ctrl_W_Data                        : std_logic_vector (34 downto 0);
  signal Ilkn_Rx_Ctrl_Empty                         : std_logic;
  signal Ilkn_Rx_Ctrl_Empty0                        : std_logic;
  signal Ilkn_Rx_Ctrl_Empty1                        : std_logic;
  signal Ilkn_Rx_Ctrl_Ren                           : std_logic;
                
  signal Ilkn_Rx_Buf_R_Addr                         : std_logic_vector (8 downto 0);
  signal Ilkn_Rx_Buf_Rd_Cnt                         : std_logic_vector (8 downto 0);
  signal D1_Ilkn_Rx_Buf_Rd_Cnt                      : std_logic_vector (8 downto 0);
  signal D2_Ilkn_Rx_Buf_Rd_Cnt                      : std_logic_vector (8 downto 0);
  signal Ilkn_Rx_Buf_R_Period                       : std_logic;
  signal D1_Ilkn_Rx_Buf_R_Period                    : std_logic;
  signal D2_Ilkn_Rx_Buf_R_Period                    : std_logic;
  signal Ilkn_Rx_Buf_R_Data                         : std_logic_vector(527 downto 0);
                
  signal Ilkn_Rd_Total_Len_cache                    : std_logic_vector (13 downto 0);
  signal D1_Ilkn_Rd_Total_Len_cache                 : std_logic_vector (13 downto 0);
  signal D2_Ilkn_Rd_Total_Len_cache                 : std_logic_vector (13 downto 0);

  signal Ilkn_Rd_crcerr_cache                       : std_logic;
  signal d1_Ilkn_Rd_crcerr_cache                    : std_logic;
  signal d2_Ilkn_Rd_crcerr_cache                    : std_logic;
                
  signal rx_rd_addr_gray                            : std_logic_vector(8 downto 0);
  signal rx_wr_rd_addr                              : std_logic_vector(8 downto 0);  
  signal TD_Ilkn_Rx_Buf_R_Addr                      : std_logic_vector (8 DOWNTO 0);
  signal Temp_Ilkn_Rx_Buf_R_Addr                    : std_logic_vector (8 DOWNTO 0);
  signal Ilkn_Rx_Buf_AFull                          : std_logic;
  signal Ilkn_Rx_Buf_Full                           : std_logic;      

  signal Ilkn_Rx_Buf_R_Gap                          : std_logic_vector(1 downto 0);
  signal Ilkn_Rx_Buf_R_Start                        : std_logic;
  signal Ilkn_Rx_Buf_R_End                          : std_logic;
  signal D1_Ilkn_Rx_Buf_R_End                       : std_logic;  
  signal D2_Ilkn_Rx_Buf_R_End                       : std_logic;  
  signal Ilkn_Rx_Ctrl_R_Data                        : std_logic_vector(34 downto 0);
                                       
  signal Ilkn_Rx_Buf_Rd_Cnt_cache                   : std_logic_vector (8 downto 0);
  signal D1_Ilkn_Rx_Buf_Rd_Cnt_cache                : std_logic_vector (8 downto 0);
  signal D2_Ilkn_Rx_Buf_Rd_Cnt_cache                : std_logic_vector (8 downto 0);  
				
  attribute mark_debug : string;
  



  function gray_to_bin (
    gray : std_logic_vector)
    return std_logic_vector is
    variable binary : std_logic_vector(gray'range);
     
    begin
      for i in gray'high downto gray'low loop
        if i = gray'high then
          binary(i) := gray(i);
        else
          binary(i) := binary(i+1) xor gray(i);
        end if;
      end loop;  -- i
    return binary;
  end gray_to_bin;

  function bin_to_gray (
    bin : std_logic_vector)
    return std_logic_vector is
    variable gray : std_logic_vector(bin'range);
      
    begin
      for i in bin'range loop
        if i = bin'left then
          gray(i) := bin(i);
        else
          gray(i) := bin(i+1) xor bin(i);
        end if;
      end loop;  -- i
    return gray;
  end bin_to_gray;

  signal d1_reset : std_logic;
  signal d2_reset : std_logic;

    begin

    Tfg_Rx_Pkt_Rdy            <= '1';
  
    --------------------------------------------------------
    --Ilkn BUF Write,Seperate data from cmac_rx_clk to clk
    --------------------------------------------------------  

    process(reset,cmac_rx_clk)
    begin
        if reset = '1' then
            Ilkn_Rx_Buf_AFull <= '0';
        elsif rising_edge(cmac_rx_clk) then
            if (rx_wr_rd_addr - Ilkn_Rx_Buf_W_Addr) < "010011100" and (rx_wr_rd_addr - Ilkn_Rx_Buf_W_Addr) /= "000000000" then  
                Ilkn_Rx_Buf_AFull <= '1';
            else 
                Ilkn_Rx_Buf_AFull <= '0';
            end if;  
        end if;
    end process;
    


    process(clk)
    begin
        if rising_edge(clk) then
            rx_rd_addr_gray <= bin_to_gray(std_logic_vector(Ilkn_Rx_Buf_R_Addr));
        end if;
    end process;

    process(cmac_rx_clk)
    begin
        if rising_edge(cmac_rx_clk) then

            Temp_Ilkn_Rx_Buf_R_Addr <= rx_rd_addr_gray;
            TD_Ilkn_Rx_Buf_R_Addr   <= Temp_Ilkn_Rx_Buf_R_Addr;  
        end if;
    end process;

    rx_wr_rd_addr <= gray_to_bin(std_logic_vector(TD_Ilkn_Rx_Buf_R_Addr));

    process(reset,cmac_rx_clk)
    begin
        if reset = '1' then
            Ilkn_Rx_Buf_Full  <= '0';
        elsif rising_edge(cmac_rx_clk) then
            if rx_sopout = '1' and rx_enaout = '1' then
                if Ilkn_Rx_Buf_AFull = '1' then
                    Ilkn_Rx_Buf_Full  <= '1';
                else
                    Ilkn_Rx_Buf_Full  <= '0';
                end if;
            end if;
        end if;
    end process;



    process(cmac_rx_clk)
    begin
        if rising_edge(cmac_rx_clk) then
            if Ilkn_Rx_Buf_Full = '0' and d1_rx_sopout = '1' and d1_rx_eopout /= '1' and d1_rx_enaout = '1' and D1_Tfg_Rx_Pkt_Rdy = '1' then
                Ilkn_Rx_Buf_Wen_Flag    <= '1';
            elsif d1_rx_eopout = '1' and d1_rx_enaout = '1' then
                Ilkn_Rx_Buf_Wen_Flag    <= '0';    
            end if;            
        end if;
    end process;

    process(cmac_rx_clk)
    begin
        if rising_edge(cmac_rx_clk) then
            if Ilkn_Rx_Buf_Full = '0' and d1_rx_sopout = '1' and d1_rx_enaout = '1' and D1_Tfg_Rx_Pkt_Rdy = '1' then
                Ilkn_Rx_Buf_Wen    <= '1';
            elsif d1_rx_enaout = '1' and Ilkn_Rx_Buf_Wen_Flag = '1' then
                Ilkn_Rx_Buf_Wen    <= '1';        
            else
                Ilkn_Rx_Buf_Wen    <= '0';          
            end if;    
        end if;
    end process;
    
    process(cmac_rx_clk)
    begin
        if rising_edge(cmac_rx_clk) then
            Ilkn_Rx_Buf_W_Data(519 downto 514) <= d1_rx_mtyout;      
            Ilkn_Rx_Buf_W_Data(513)            <= d1_rx_sopout;      
            Ilkn_Rx_Buf_W_Data(512)            <= d1_rx_eopout;      
            Ilkn_Rx_Buf_W_Data(511 downto 0)   <= d1_rx_dataout;    
        end if;
    end process;

    process(reset,cmac_rx_clk)
    begin
        if reset = '1' then
            Ilkn_Rx_Buf_W_Addr <= (others => '0');
        elsif rising_edge(cmac_rx_clk) then
            if Ilkn_Rx_Buf_Wen = '1' then          
                Ilkn_Rx_Buf_W_Addr  <= Ilkn_Rx_Buf_W_Addr + '1';      
            end if;       
        end if;
    end process;

    process(cmac_rx_clk)
    begin
        if rising_edge(cmac_rx_clk) then
            if d2_rx_sopout = '1' and d2_rx_enaout = '1' then
                Ilkn_Rx_Buf_Start_Addr  <= Ilkn_Rx_Buf_W_Addr;
            end if;   
        end if;
    end process;

    process(cmac_rx_clk)
    begin
        if rising_edge(cmac_rx_clk) then
            if d1_rx_sopout = '1' and d1_rx_eopout = '1'then
                Ilkn_Rx_Buf_Wr_Cnt  <= "000000001";
                Pkt_Wr_Total_Len  <= "00000001000000" - d1_rx_mtyout;
            elsif d1_rx_sopout = '1' then
                Ilkn_Rx_Buf_Wr_Cnt  <= "000000001";
                Pkt_Wr_Total_Len  <= "00000001000000";
            elsif d1_rx_enaout = '1' and d1_rx_eopout = '0' then
                Ilkn_Rx_Buf_Wr_Cnt  <= Ilkn_Rx_Buf_Wr_Cnt + '1';
                Pkt_Wr_Total_Len  <= Pkt_Wr_Total_Len  + "00000001000000";
            elsif d1_rx_enaout = '1' and d1_rx_eopout = '1' then
                Ilkn_Rx_Buf_Wr_Cnt  <= Ilkn_Rx_Buf_Wr_Cnt + '1';
                Pkt_Wr_Total_Len  <= Pkt_Wr_Total_Len  + "00000001000000" - d1_rx_mtyout;          
            end if;  
        end if;
    end process;

    process(cmac_rx_clk)
    begin
        if rising_edge(cmac_rx_clk) then
            if d3_rx_eopout = '1' and d3_rx_enaout = '1' and D1_Ilkn_Rx_Buf_Wen = '1' then
                Ilkn_Rx_Ctrl_Wen          <= '1';
                Ilkn_Rx_Ctrl_W_Data(34)            <= '0' ;
                Ilkn_Rx_Ctrl_W_Data(33)            <= d3_rx_errout;
                Ilkn_Rx_Ctrl_W_Data(32 downto 19)  <= D1_Pkt_Wr_Total_Len;
                Ilkn_Rx_Ctrl_W_Data(18 downto 10)  <= D1_Ilkn_Rx_Buf_Wr_Cnt;  
                Ilkn_Rx_Ctrl_W_Data(9 downto 0)    <= '0' & Ilkn_Rx_Buf_Start_Addr;
            else
                Ilkn_Rx_Ctrl_Wen      <= '0';
            end if;  
        end if;
    end process;

  Ilkn_Rx_Buf0  : sdp_ram
    generic map(
        ADDR_WIDTH      => 9,
        DATA_WIDTH      => 520,
        DATA_DEEP       => 512,
        READ_LATENCY_B  => 2,
        CLOCK_MODE      => "independent_clock",
        MEMORY_TYPE     => "block"  -- block distributed auto ultra
        )
    port map (
        dina      => Ilkn_Rx_Buf_W_Data,   
        addrb     => Interlaken_Ilkn_Rx_Buf_R_Addr,
        clkb      => clk,
        rstb      => reset,
        addra     => Ilkn_Rx_Buf_W_Addr,
        clka      => cmac_rx_clk,
        wea       => temp_Ilkn_Rx_Buf_Wen, 
        doutb     => Ilkn_Rx_Buf_R_Data 
    );
  temp_Ilkn_Rx_Buf_Wen <= "1" when Ilkn_Rx_Buf_Wen = '1' else "0";
  

  process(cmac_rx_clk,reset)
  begin
      if reset = '1' then
          d1_reset <= '1';
          d2_reset <= '1';
      elsif rising_edge(cmac_rx_clk) then
          d1_reset <= '0';
          d2_reset <= d1_reset;
      end if;
  end process;

--  Ilkn_Rx_Ctrl0  : fifo_dp_512x32   
  Ilkn_Rx_Ctrl0  : fifo_async   
    generic map(
        DATA_WIDTH          => 35,
        WRITE_DEPTH         => 512,
        WRITE_DEPTH_WIDTH   => 9,
        PROG_FULL_THRESH    => 400,
        FIFO_MEMORY_TYPE    => "block"  -- block distributed auto ultra
        )
    port map (
        rst                 => d2_reset,   
        wr_clk              => cmac_rx_clk,   
        rd_clk              => clk,                   
        din                 => Ilkn_Rx_Ctrl_W_Data,   
        wr_en               => Ilkn_Rx_Ctrl_Wen,           
        rd_en               => Ilkn_Rx_Ctrl_Ren, 
        dout                => Ilkn_Rx_Ctrl_R_Data,	
        prog_full           => open,
        wr_data_count       => open,    
        rd_data_count       => open,    
        full                => open,
        empty               => Ilkn_Rx_Ctrl_Empty    
    );                                

    --------------------------------------------------------
    --Ilkn BUF Read,Seperate data from cmac_rx_clk to clk
    --------------------------------------------------------  
    process(clk)
    begin
        if rising_edge(clk) then
            if Ilkn_Rx_Buf_R_Start = '1' then
                Ilkn_Rx_Buf_R_Start      <= '0';
            elsif Ilkn_Rx_Ctrl_Empty = '0' and Ilkn_Rx_Buf_R_Period = '1' and Ilkn_Rx_Buf_R_End = '1' and Ilkn_Rx_Buf_R_Gap = "00" then
                Ilkn_Rx_Buf_R_Start      <= '1';
            elsif Ilkn_Rx_Ctrl_Empty = '0' and Ilkn_Rx_Buf_R_Period = '0' and Ilkn_Rx_Buf_R_Gap = "00" then
                Ilkn_Rx_Buf_R_Start      <= '1';
            else
                Ilkn_Rx_Buf_R_Start      <= '0';
            end if;
        end if;
    end process;

    Ilkn_Rx_Ctrl_Ren <= Ilkn_Rx_Buf_R_Start; 

    process(reset,clk)
    begin
        if reset = '1' then
            Ilkn_Rx_Buf_R_Gap <= "00";
        elsif rising_edge(clk) then
            if Ilkn_Rx_Buf_R_Start = '1' then
                Ilkn_Rx_Buf_R_Gap <= "10";
            elsif Ilkn_Rx_Buf_R_Gap /= "00" then
                Ilkn_Rx_Buf_R_Gap <= Ilkn_Rx_Buf_R_Gap - '1';
            end if;
        end if;
    end process;

    process(reset,clk)
    begin
        if reset = '1' then
            Ilkn_Rx_Buf_R_Period <= '0';
        elsif rising_edge(clk) then
            if Ilkn_Rx_Buf_R_Start = '1' then 
                Ilkn_Rx_Buf_R_Period     <= '1';  
            elsif Ilkn_Rx_Buf_R_End = '1' and Ilkn_Rx_Buf_R_Period = '1' then
                Ilkn_Rx_Buf_R_Period     <= '0';
            end if;
        end if;
    end process;

    process(reset,clk)
    begin
        if reset = '1' then
            Ilkn_Rx_Buf_R_Addr <= (others => '0');
        elsif rising_edge(clk) then
            if Ilkn_Rx_Buf_R_Start = '1' then
                Ilkn_Rx_Buf_R_Addr    <= Ilkn_Rx_Ctrl_R_Data(8 downto 0);  
            elsif Ilkn_Rx_Buf_R_Period = '1' then
                Ilkn_Rx_Buf_R_Addr    <= Ilkn_Rx_Buf_R_Addr + '1';
            end if;
        end if;
    end process;

    process(clk)
    begin
        if rising_edge(clk) then
            if Ilkn_Rx_Buf_R_Start = '1' then
                Ilkn_Rx_Buf_Rd_Cnt  <=  "000000001";
            elsif Ilkn_Rx_Buf_R_Period = '1' then
                Ilkn_Rx_Buf_Rd_Cnt  <= Ilkn_Rx_Buf_Rd_Cnt + '1';
            elsif Ilkn_Rx_Buf_R_End = '1' then
                Ilkn_Rx_Buf_Rd_Cnt  <= (others =>'0');
            end if;
        end if;
    end process;

    process(clk)
    begin
        if rising_edge(clk) then
            if Ilkn_Rx_Buf_R_Start = '1' and Ilkn_Rx_Ctrl_R_Data(18 downto 10) = "000000001" then
                Ilkn_Rx_Buf_R_End      <= '1';
            elsif (Ilkn_Rx_Buf_Rd_Cnt = Ilkn_Rx_Buf_Rd_Cnt_cache - 1) and Ilkn_Rx_Buf_R_Period = '1' and Ilkn_Rx_Buf_Rd_Cnt /= 0 then
                Ilkn_Rx_Buf_R_End    <= '1';
            else
                Ilkn_Rx_Buf_R_End    <= '0';
            end if;
        end if;
    end process;
     
    process(clk)
    begin
        if rising_edge(clk) then
            if Ilkn_Rx_Buf_R_Start = '1' then
                Ilkn_Rd_Total_Len_cache  <= Ilkn_Rx_Ctrl_R_Data(32 downto 19);
                Ilkn_Rx_Buf_Rd_Cnt_cache <= Ilkn_Rx_Ctrl_R_Data(18 downto 10);
                Ilkn_Rd_crcerr_cache     <= Ilkn_Rx_Ctrl_R_Data(33);
            end if; 

            D1_Ilkn_Rd_Total_Len_cache  <= Ilkn_Rd_Total_Len_cache;
            D2_Ilkn_Rd_Total_Len_cache  <= D1_Ilkn_Rd_Total_Len_cache;
            D1_Ilkn_Rx_Buf_Rd_Cnt_cache <= Ilkn_Rx_Buf_Rd_Cnt_cache;
            D2_Ilkn_Rx_Buf_Rd_Cnt_cache <= D1_Ilkn_Rx_Buf_Rd_Cnt_cache;
            d1_Ilkn_Rd_crcerr_cache     <= Ilkn_Rd_crcerr_cache;
            d2_Ilkn_Rd_crcerr_cache     <= d1_Ilkn_Rd_crcerr_cache;

        end if;
    end process;

    process(clk)
    begin
        if rising_edge(clk) then

            if D2_Ilkn_Rx_Buf_R_Period = '1' then
                rx_ena  <= '1';
            else
                rx_ena  <= '0';  
            end if;

            if D2_Ilkn_Rx_Buf_Rd_Cnt = 1 and D2_Ilkn_Rx_Buf_R_Period = '1'  then
                rx_sop  <= '1';
            else
                rx_sop  <= '0';
            end if;

            if D2_Ilkn_Rx_Buf_R_End = '1' and D2_Ilkn_Rx_Buf_R_Period = '1' then
                rx_eop  <= '1';
            else
                rx_eop  <= '0';  
            end if;

            rx_dat    <= Ilkn_Rx_Buf_R_Data(511 downto 0);
            rx_rem    <= Ilkn_Rx_Buf_R_Data(519 downto 514);
   

            if D2_Ilkn_Rx_Buf_Rd_Cnt = 1 and D2_Ilkn_Rx_Buf_R_Period = '1'  then
                rx_len  <= D2_Ilkn_Rd_Total_Len_cache(10 downto 0);
            end if;

        end if;
    end process;


	
	process(cmac_rx_clk)
    begin
        if rising_edge(cmac_rx_clk) then
			rx_dataout <= cmac_rx_dataout;
			rx_enaout  <= cmac_rx_enaout;
			rx_sopout  <= cmac_rx_sopout;
			rx_eopout  <= cmac_rx_eopout;
			rx_errout  <= cmac_rx_errout;
			rx_mtyout  <= cmac_rx_mtyout
		end if;
	end process;
	
	process(cmac_rx_clk)
    begin
        if rising_edge(cmac_rx_clk) then
            if rx_enaout= '1' and rx_eopout = '1' and Inner_Pkt_mod_Modify_En = '0' then
                case rx_mtyout is 
                    when "000000" => d1_rx_dataout <= rx_dataout(511 downto 0);
                    when "000001" => d1_rx_dataout <= rx_dataout(511 downto 8)  & x"00";
                    when "000010" => d1_rx_dataout <= rx_dataout(511 downto 16) & x"0000";
                    when "000011" => d1_rx_dataout <= rx_dataout(511 downto 24) & x"000000";
                    when "000100" => d1_rx_dataout <= rx_dataout(511 downto 32) & x"00000000";
                    when "000101" => d1_rx_dataout <= rx_dataout(511 downto 40) & x"0000000000";
                    when "000110" => d1_rx_dataout <= rx_dataout(511 downto 48) & x"000000000000";
                    when "000111" => d1_rx_dataout <= rx_dataout(511 downto 56) & x"00000000000000";
                    when "001000" => d1_rx_dataout <= rx_dataout(511 downto 64) & x"0000000000000000";
                    when "001001" => d1_rx_dataout <= rx_dataout(511 downto 72) & x"000000000000000000";
                    when "001010" => d1_rx_dataout <= rx_dataout(511 downto 80) & x"00000000000000000000";
                    when "001011" => d1_rx_dataout <= rx_dataout(511 downto 88) & x"0000000000000000000000";
                    when "001100" => d1_rx_dataout <= rx_dataout(511 downto 96) & x"000000000000000000000000";
                    when "001101" => d1_rx_dataout <= rx_dataout(511 downto 104) & x"00000000000000000000000000";
                    when "001110" => d1_rx_dataout <= rx_dataout(511 downto 112) & x"0000000000000000000000000000";
                    when "001111" => d1_rx_dataout <= rx_dataout(511 downto 120) & x"000000000000000000000000000000";
                    when "010000" => d1_rx_dataout <= rx_dataout(511 downto 128) & x"00000000000000000000000000000000";
                    when "010001" => d1_rx_dataout <= rx_dataout(511 downto 136) & x"0000000000000000000000000000000000";
                    when "010010" => d1_rx_dataout <= rx_dataout(511 downto 144) & x"000000000000000000000000000000000000";
                    when "010011" => d1_rx_dataout <= rx_dataout(511 downto 152) & x"00000000000000000000000000000000000000";
                    when "010100" => d1_rx_dataout <= rx_dataout(511 downto 160) & x"0000000000000000000000000000000000000000";
                    when "010101" => d1_rx_dataout <= rx_dataout(511 downto 168) & x"000000000000000000000000000000000000000000";
                    when "010110" => d1_rx_dataout <= rx_dataout(511 downto 176) & x"00000000000000000000000000000000000000000000";
                    when "010111" => d1_rx_dataout <= rx_dataout(511 downto 184) & x"0000000000000000000000000000000000000000000000";
                    when "011000" => d1_rx_dataout <= rx_dataout(511 downto 192) & x"000000000000000000000000000000000000000000000000";
                    when "011001" => d1_rx_dataout <= rx_dataout(511 downto 200) & x"00000000000000000000000000000000000000000000000000";
                    when "011010" => d1_rx_dataout <= rx_dataout(511 downto 208) & x"0000000000000000000000000000000000000000000000000000";  
                    when "011011" => d1_rx_dataout <= rx_dataout(511 downto 216) & x"000000000000000000000000000000000000000000000000000000";
                    when "011100" => d1_rx_dataout <= rx_dataout(511 downto 224) & x"00000000000000000000000000000000000000000000000000000000"; 
                    when "011101" => d1_rx_dataout <= rx_dataout(511 downto 232) & x"0000000000000000000000000000000000000000000000000000000000";
                    when "011110" => d1_rx_dataout <= rx_dataout(511 downto 240) & x"000000000000000000000000000000000000000000000000000000000000";
                    when "011111" => d1_rx_dataout <= rx_dataout(511 downto 248) & x"00000000000000000000000000000000000000000000000000000000000000";
                    when "100000" => d1_rx_dataout <= rx_dataout(511 downto 256+0) & x"0000000000000000000000000000000000000000000000000000000000000000";
                    when "100001" => d1_rx_dataout <= rx_dataout(511 downto 256+8) & x"0000000000000000000000000000000000000000000000000000000000000000" 
                                                                                    & x"00";
                    when "100010" => d1_rx_dataout <= rx_dataout(511 downto 256+16) & x"0000000000000000000000000000000000000000000000000000000000000000" 
                                                                                     & x"0000";
                    when "100011" => d1_rx_dataout <= rx_dataout(511 downto 256+24) & x"0000000000000000000000000000000000000000000000000000000000000000" 
                                                                                     & x"000000";
                    when "100100" => d1_rx_dataout <= rx_dataout(511 downto 256+32) & x"0000000000000000000000000000000000000000000000000000000000000000" 
                                                                                     & x"00000000";
                    when "100101" => d1_rx_dataout <= rx_dataout(511 downto 256+40) & x"0000000000000000000000000000000000000000000000000000000000000000" 
                                                                                     & x"0000000000";
                    when "100110" => d1_rx_dataout <= rx_dataout(511 downto 256+48) & x"0000000000000000000000000000000000000000000000000000000000000000" 
                                                                                     & x"000000000000";
                    when "100111" => d1_rx_dataout <= rx_dataout(511 downto 256+56) & x"0000000000000000000000000000000000000000000000000000000000000000" 
                                                                                     & x"00000000000000";
                    when "101000" => d1_rx_dataout <= rx_dataout(511 downto 256+64) & x"0000000000000000000000000000000000000000000000000000000000000000" 
                                                                                     & x"0000000000000000";
                    when "101001" => d1_rx_dataout <= rx_dataout(511 downto 256+72) & x"0000000000000000000000000000000000000000000000000000000000000000" 
                                                                                     & x"000000000000000000";
                    when "101010" => d1_rx_dataout <= rx_dataout(511 downto 256+80) & x"0000000000000000000000000000000000000000000000000000000000000000" 
                                                                                     & x"00000000000000000000";
                    when "101011" => d1_rx_dataout <= rx_dataout(511 downto 256+88) & x"0000000000000000000000000000000000000000000000000000000000000000" 
                                                                                     & x"0000000000000000000000";
                    when "101100" => d1_rx_dataout <= rx_dataout(511 downto 256+96) & x"0000000000000000000000000000000000000000000000000000000000000000" 
                                                                                     & x"000000000000000000000000";
                    when "101101" => d1_rx_dataout <= rx_dataout(511 downto 256+104) & x"0000000000000000000000000000000000000000000000000000000000000000" 
                                                                                      & x"00000000000000000000000000";
                    when "101110" => d1_rx_dataout <= rx_dataout(511 downto 256+112) & x"0000000000000000000000000000000000000000000000000000000000000000" 
                                                                                      & x"0000000000000000000000000000";
                    when "101111" => d1_rx_dataout <= rx_dataout(511 downto 256+120) & x"0000000000000000000000000000000000000000000000000000000000000000" 
                                                                                      & x"000000000000000000000000000000";
                    when "110000" => d1_rx_dataout <= rx_dataout(511 downto 256+128) & x"0000000000000000000000000000000000000000000000000000000000000000" 
                                                                                      & x"00000000000000000000000000000000";
                    when "110001" => d1_rx_dataout <= rx_dataout(511 downto 256+136) & x"0000000000000000000000000000000000000000000000000000000000000000" 
                                                                                      & x"0000000000000000000000000000000000";
                    when "110010" => d1_rx_dataout <= rx_dataout(511 downto 256+144) & x"0000000000000000000000000000000000000000000000000000000000000000" 
                                                                                      & x"000000000000000000000000000000000000";
                    when "110011" => d1_rx_dataout <= rx_dataout(511 downto 256+152) & x"0000000000000000000000000000000000000000000000000000000000000000" 
                                                                                      & x"00000000000000000000000000000000000000";
                    when "110100" => d1_rx_dataout <= rx_dataout(511 downto 256+160) & x"0000000000000000000000000000000000000000000000000000000000000000" 
                                                                                      & x"0000000000000000000000000000000000000000";
                    when "110101" => d1_rx_dataout <= rx_dataout(511 downto 256+168) & x"0000000000000000000000000000000000000000000000000000000000000000" 
                                                                                      & x"000000000000000000000000000000000000000000";
                    when "110110" => d1_rx_dataout <= rx_dataout(511 downto 256+176) & x"0000000000000000000000000000000000000000000000000000000000000000" 
                                                                                      & x"00000000000000000000000000000000000000000000";
                    when "110111" => d1_rx_dataout <= rx_dataout(511 downto 256+184) & x"0000000000000000000000000000000000000000000000000000000000000000" 
                                                                                      & x"0000000000000000000000000000000000000000000000";
                    when "111000" => d1_rx_dataout <= rx_dataout(511 downto 256+192) & x"0000000000000000000000000000000000000000000000000000000000000000" 
                                                                                      & x"000000000000000000000000000000000000000000000000";
                    when "111001" => d1_rx_dataout <= rx_dataout(511 downto 256+200) & x"0000000000000000000000000000000000000000000000000000000000000000" 
                                                                                      & x"00000000000000000000000000000000000000000000000000";
                    when "111010" => d1_rx_dataout <= rx_dataout(511 downto 256+208) & x"0000000000000000000000000000000000000000000000000000000000000000" 
                                                                                      & x"0000000000000000000000000000000000000000000000000000";  
                    when "111011" => d1_rx_dataout <= rx_dataout(511 downto 256+216) & x"0000000000000000000000000000000000000000000000000000000000000000" 
                                                                                      & x"000000000000000000000000000000000000000000000000000000";
                    when "111100" => d1_rx_dataout <= rx_dataout(511 downto 256+224) & x"0000000000000000000000000000000000000000000000000000000000000000" 
                                                                                      & x"00000000000000000000000000000000000000000000000000000000"; 
                    when "111101" => d1_rx_dataout <= rx_dataout(511 downto 256+232) & x"0000000000000000000000000000000000000000000000000000000000000000" 
                                                                                      & x"0000000000000000000000000000000000000000000000000000000000";
                    when "111110" => d1_rx_dataout <= rx_dataout(511 downto 256+240) & x"0000000000000000000000000000000000000000000000000000000000000000"
                                                                                      & x"000000000000000000000000000000000000000000000000000000000000";
                    when "111111" => d1_rx_dataout <= rx_dataout(511 downto 256+248) & x"0000000000000000000000000000000000000000000000000000000000000000"
                                                                                      & x"00000000000000000000000000000000000000000000000000000000000000";
                    when others => d1_rx_dataout <= rx_dataout;
                end case;
            else
                d1_rx_dataout <= rx_dataout;
            end if;
        end if;
    end process;
	
	process(cmac_rx_clk)
    begin
        if rising_edge(cmac_rx_clk) then
            d1_rx_chanout <= rx_chanout;
            d1_rx_enaout  <= rx_enaout;
            d1_rx_sopout  <= rx_sopout;
            d1_rx_eopout  <= rx_eopout;
            d1_rx_errout  <= rx_errout;
            d1_rx_mtyout  <= rx_mtyout;

            D1_Tfg_Rx_Pkt_Rdy <= Tfg_Rx_Pkt_Rdy;
            D1_Ilkn_Rx_Buf_Wen <= Ilkn_Rx_Buf_Wen;

            D1_Pkt_Wr_Total_Len <= Pkt_Wr_Total_Len;
            D1_Ilkn_Rx_Buf_Wr_Cnt <= Ilkn_Rx_Buf_Wr_Cnt;			
		end if;
	end process;

    process(clk)
    begin
        if rising_edge(clk) then
            D1_Ilkn_Rx_Buf_Rd_Cnt    <= Ilkn_Rx_Buf_Rd_Cnt;
            D2_Ilkn_Rx_Buf_Rd_Cnt    <= D1_Ilkn_Rx_Buf_Rd_Cnt;
            D1_Ilkn_Rx_Buf_R_Period  <= Ilkn_Rx_Buf_R_Period;
            D2_Ilkn_Rx_Buf_R_Period  <= D1_Ilkn_Rx_Buf_R_Period;
            D1_Ilkn_Rx_Buf_R_End    <= Ilkn_Rx_Buf_R_End;
            D2_Ilkn_Rx_Buf_R_End    <= D1_Ilkn_Rx_Buf_R_End;
		end if;
	end process;

end Pre_resolver;  
