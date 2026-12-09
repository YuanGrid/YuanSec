# ynictrl 使用指南

`ynictrl` 是苏州垣易科技有限公司（YuanGrid）**YuanNIC-NM100-A**（型号 `YN2X100GVU3PA`）网卡的固件升级和生产工具：
升级 / 降级 FPGA 固件、写入和读取 MAC 地址、写入序列号（SN）、查询网卡信息。

## 前提
- 已加载驱动 `yuannic.ko`（`modprobe yuannic`），存在字符设备 `/dev/yuannic`。
- 需要 root 权限。
- 例外：`ynictrl -h` 和 `ynictrl -V` 不访问设备，没装驱动也能看用法和版本。

## 返回码
成功返回 `0`，失败返回非 `0`（`XST_FAILURE`）。擦除、写入、校验任一环节失败都会返回非 `0`，
脚本里可以直接 `if ynictrl ...; then` 判断。

## 命令
| 参数 | 说明 |
|---|---|
| `-c, --card <型号>` | 网卡型号，只支持 `YN2X100GVU3PA`；可省略 |
| `-a, --adapter <n>` | 指定操作的网卡，通常与 `-p/-s/-r/-n` 一起使用 |
| `-i, --interface <n>` | 指定网卡的端口，通常与 `-s/-r/-f/-u` 一起使用 |
| `-p, --program [1-4] <文件>` | 升级或降级 release 固件（默认 release 1） |
| `-b, --backup <文件>` | 升级 base 固件 —— **谨慎使用，见“特权命令”** |
| `-s, --set <MAC>` | 设置端口 MAC 地址 |
| `-r, --read` | 读取 MAC 地址 |
| `-e, --erase <文件>` | 擦除 release 固件 —— **谨慎使用** |
| `-n, --serial <SN>` | 设置网卡序列号（前缀 `YN`） |
| `-f, --fec enable/disable` | 打开 / 关闭端口 FEC |
| `-u, --auto enable/disable` | 打开 / 关闭端口自协商 |
| `-y, --sync` | 同步所有网卡时钟 |
| `-q, --query` | 显示系统中所有网卡信息 |
| `-v, --verbose` | 显示执行过程；要放在 `-p/-r/-s` 之前 |
| `-h, --help` | 帮助 |
| `-V, --version` | 软件版本 |

## 查看网卡信息
```bash
ynictrl -q
```
- `Adapter x`：第几张网卡，从 0 开始。
- `Interface x`：网卡的第几个端口，每张网卡都从 0 开始。
- `TYPE`：网卡型号（`YN2X100GVU3PA`）。
- `VERSION`：固件版本。base 固件的芯片版本以 `ba` 开头（如 `ba261205`），release 固件为日期数字（如 `20261205`）。

## 固件升级
```bash
ynictrl -a 0 -p YN2X100GVU3PA-R25.12.01-B0012-20261205-2X100G-1a2b3c4d.bin
```
镜像文件名必须是 `build/yuansec_build.sh` 生成的格式：`YN2X100GVU3PA-R<版本>-B<构建号>-<日期>-<速率>-<git 8 位>.bin`。
升级过程依次显示 `erase`、`program`、`verify` 的进度，成功后显示 `update success.`。
**关机再开机**（不是热重启）后，网卡使用新固件启动。

写到其他 release 槽位（2~4）：
```bash
ynictrl -a 0 -p 2 YN2X100GVU3PA-R26.12.02-B0014-20261206-2X100G-4a51968d.bin
```

## 写入 MAC 地址
```bash
ynictrl -a 0 -i 0 -s b0:47:5e:d0:00:00
```
`-a`、`-i` 的编号用 `ynictrl -q` 查看。成功后显示 `set one mac address success`，关机再开机后生效。

## 读取 MAC 地址
```bash
ynictrl -a 0 -r          # 网卡所有端口
ynictrl -a 0 -i 0 -r     # 单个端口
```

## 写入序列号
```bash
ynictrl -a 0 -n YN100G261205001
```
成功后显示 `set success,Serial number : <SN>`，可以据此确认写入是否正确。

## 特权命令（研发测试用）
> **警告**：擦除镜像和升级 base 固件可能导致网卡变砖（`lspci` 看不到网卡），之后只能通过 JTAG 重新烧写，ynictrl 无法再使用。
> 非研发人员不要使用。

```bash
ynictrl -a 0 -e <文件>   # 擦除 release 固件；成功显示 erase success，关机再开机后网卡用 base 固件启动
ynictrl -a 0 -b <文件>   # 升级 base 固件；成功显示 update success.，关机再开机后生效
```
base 固件位于 flash 0x0–0xC7FFFF，release 1 从 0x00C80000 开始（见 `flash_access.h`）。
