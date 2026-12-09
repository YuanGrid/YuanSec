library ieee;
use ieee.std_logic_1164.all;
use ieee.std_logic_arith.all;
use ieee.std_logic_unsigned.all;
use ieee.numeric_std.all;

Library UNISIM;
use UNISIM.vcomponents.all;

entity uram288 is
    generic (
        DATA_WIDTH      : integer := 64
    );
    port(
        clk      : in std_logic;
        wea      : in std_logic_vector(0 downto 0);
        addra    : in std_logic_vector(11 downto 0);
        dina     : in std_logic_vector(DATA_WIDTH -1 downto 0);
        douta    : out std_logic_vector(DATA_WIDTH -1 downto 0);

        web      : in std_logic_vector(0 downto 0);
        addrb    : in std_logic_vector(11 downto 0);
        dinb     : in std_logic_vector(DATA_WIDTH -1 downto 0);
        doutb    : out std_logic_vector(DATA_WIDTH -1 downto 0)
    );
end uram288;

architecture uram288 of uram288 is

    signal addr_a    : std_logic_vector(22 downto 0);
    signal addr_b    : std_logic_vector(22 downto 0);
    signal din_a     : std_logic_vector(71 downto 0);
    signal din_b     : std_logic_vector(71 downto 0);
    signal dout_a    : std_logic_vector(71 downto 0);
    signal dout_b    : std_logic_vector(71 downto 0);

begin

    addr_a  <= "00000000000" & addra;
    addr_b  <= "00000000000" & addrb;

    din_a(DATA_WIDTH -1 downto 0)   <= dina;
    din_b(DATA_WIDTH -1 downto 0)   <= dinb;

    douta   <= dout_a(DATA_WIDTH -1 downto 0);
    doutb   <= dout_b(DATA_WIDTH -1 downto 0);

    URAM288_BASE_inst : URAM288_BASE
    generic map (
        AUTO_SLEEP_LATENCY => 8,
        AVG_CONS_INACTIVE_CYCLES => 10,

        BWE_MODE_A => "PARITY_INDEPENDENT",
        BWE_MODE_B => "PARITY_INDEPENDENT",
        EN_AUTO_SLEEP_MODE => "FALSE",
        EN_ECC_RD_A => "FALSE",
        EN_ECC_RD_B => "FALSE",
        EN_ECC_WR_A => "FALSE",
        EN_ECC_WR_B => "FALSE",
        IREG_PRE_A => "FALSE",
        IREG_PRE_B => "FALSE",
        IS_CLK_INVERTED => '0',
        IS_EN_A_INVERTED => '0',
        IS_EN_B_INVERTED => '0',
        IS_RDB_WR_A_INVERTED => '0',
        IS_RDB_WR_B_INVERTED => '0',
        IS_RST_A_INVERTED => '0',
        IS_RST_B_INVERTED => '0',
        OREG_A => "FALSE",
        OREG_B => "FALSE",
        OREG_ECC_A => "FALSE",
        OREG_ECC_B => "FALSE",
        RST_MODE_A => "SYNC",
        RST_MODE_B => "SYNC",
        USE_EXT_CE_A => "FALSE",
        USE_EXT_CE_B => "FALSE"
    )
    port map (
        DBITERR_A => open,
        DBITERR_B => open,
        DOUT_A  => dout_a,
        DOUT_B  => dout_b,
        SBITERR_A => open,
        SBITERR_B => open,
        ADDR_A => addr_a,
        ADDR_B => addr_b,
        BWE_A => "111111111",
        BWE_B => "111111111",
        CLK => clk,
        DIN_A => din_a,
        DIN_B => din_b,
        EN_A => '1',
        EN_B => '1',
        INJECT_DBITERR_A => '0',
        INJECT_DBITERR_B => '0',
        INJECT_SBITERR_A => '0',
        INJECT_SBITERR_B => '0',
        OREG_CE_A => '0',
        OREG_CE_B => '0',
        OREG_ECC_CE_A => '0',
        OREG_ECC_CE_B => '0',
        RDB_WR_A => wea(0),
        RDB_WR_B => web(0),
        RST_A => '0',
        RST_B => '0',
        SLEEP => '0'
    );

end architecture uram288;