library ieee;
use ieee.std_logic_1164.all;
use ieee.std_logic_arith.all;
use ieee.std_logic_unsigned.all;
use ieee.numeric_std.all;

Library xpm;
use xpm.vcomponents.all;

entity sdp_ram_iengi is
    generic (
        ADDR_WIDTH      : integer := 9;
        DATA_WIDTH      : integer := 32;
        DATA_DEEP       : integer := 512;               -- = 2**ADDR_WIDTH
        READ_LATENCY    : integer := 2;
        CLOCK_MODE      : string  := "common_clock";    --common_clock independent_clock
        MEMORY_TYPE     : string  := "block"            --block distributed auto ultra
    );
    port(
        clka     : in std_logic;
        wea      : in std_logic_vector(0 downto 0);
        addra    : in std_logic_vector(ADDR_WIDTH-1 downto 0);
        dina     : in std_logic_vector(DATA_WIDTH-1 downto 0);
        clkb     : in std_logic;
        addrb    : in std_logic_vector(ADDR_WIDTH-1 downto 0);
        doutb    : out std_logic_vector(DATA_WIDTH-1 downto 0)
    );
end sdp_ram_iengi;

architecture sdp_ram_iengi of sdp_ram_iengi is

begin

   xpm_memory_sdpram_inst : xpm_memory_sdpram
   generic map (
      ADDR_WIDTH_A              => ADDR_WIDTH,
      ADDR_WIDTH_B              => ADDR_WIDTH,
      AUTO_SLEEP_TIME           => 0,
      BYTE_WRITE_WIDTH_A        => DATA_WIDTH,
      CASCADE_HEIGHT            => 0,
      CLOCKING_MODE             => CLOCK_MODE,
      ECC_MODE                  => "no_ecc",
      MEMORY_INIT_FILE          => "none",
      MEMORY_INIT_PARAM         => "0",
      MEMORY_OPTIMIZATION       => "true",
      MEMORY_PRIMITIVE          => MEMORY_TYPE,
      MEMORY_SIZE               => DATA_DEEP*DATA_WIDTH,
      MESSAGE_CONTROL           => 0,
      READ_DATA_WIDTH_B         => DATA_WIDTH,
      READ_LATENCY_B            => READ_LATENCY,
      READ_RESET_VALUE_B        => "0",
      RST_MODE_A                => "SYNC",
      RST_MODE_B                => "SYNC",
      SIM_ASSERT_CHK            => 0,
      USE_EMBEDDED_CONSTRAINT   => 0,
      USE_MEM_INIT              => 1,
      WAKEUP_TIME               => "disable_sleep",
      WRITE_DATA_WIDTH_A        => DATA_WIDTH,
      WRITE_MODE_B              => "read_first"
   )
   port map (
        dbiterrb        => open,
        sbiterrb        => open,
        sleep           => '0',
        injectdbiterra  => '0',
        injectsbiterra  => '0',

        rstb            => '0',
        ena             => '1',
        enb             => '1',
        regceb          => '1',

        clka            => clka,
        addra           => addra,
        wea             => wea,
        dina            => dina,
        clkb            => clkb,
        addrb           => addrb,
        doutb           => doutb
    );

end architecture sdp_ram_iengi;