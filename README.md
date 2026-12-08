# 慢时钟域 → 快时钟域：单槽状态字邮箱 `mailbox_cdc`

把一个状态字从**慢时钟域**（`clk_s`）安全送到**快时钟域**（`clk_f`）的 Verilog
单槽邮箱。核心保证：

- 接收端**绝不会读到两次写入各占一半的拼接字**（整字在慢域一个时钟沿提交，
  经 toggle 握手 + 两级同步后才在快域采样，且数据在确认前保持不变）；
- **一次发送只产生一次有效事件**（toggle 每次发送只翻转一次，快域边沿检测
  只产生一次 `rx_valid` 断言，无重复脉冲）；
- **不得覆盖尚未确认的字**（槽位 `pending` 期间 `tx_ready=0`，发送方受
  valid/ready 反压，第二次写入不被接受）；
- **两域复位后不交付旧内容**（异步低有效复位清空全部 toggle、同步链、槽位
  与输出寄存器；测试台专门构造“毒字已到达但未确认 → 双域复位”场景）；
- 在**无背压固定周期比**试验中，每个已接收发送到 `rx_valid` 可见的延迟
  实测最大 **1.500 个慢时钟周期**，满足 **≤ 8** 的指标（18 个相位/周期比
  配置全部通过）；
- Yosys 0.23 综合 **无锁存器**：84 个单元中 73 个触发器位、`$_DLATCH_*`
  计数为 **0**，`check` 报告 0 problems。

工具链：Icarus Verilog 11.0（`iverilog`/`vvp`）、Yosys 0.23、Python 3
（仅用于结果汇总）。无需 `make`。

---

## 1. 需求 → 实现 → 验证 对照表

| 需求 | RTL 机制（`rtl/mailbox_cdc.v`） | 仿真验证（`sim/tb_mailbox.v`） |
|---|---|---|
| 不读“两次写入各一半”的字 | 整字与请求 toggle 在慢域**同一时钟沿**写入 `slot_data`/`req_tog`；快域把 toggle 经 2 级同步 + 边沿检测后，才在事件沿把 `slot_data` 整体打入 `rx_data`；慢域在收到 ack 前禁止新写入，数据全程稳定 | 撕裂读监测器在 `rx_valid` 期间**每个快时钟沿**比对 `rx_data` 与记分板下一个完整期望字；Phase B 检查对抗期间 `dut.slot_data` 始终等于首字 `0x12345678` |
| 一次发送 = 一次有效事件 | 每次被接受的发送使 `req_tog` 翻转**恰好一次**；快域 `req_evt` 是单周期脉冲，`rx_valid` 每次请求只断言一次，消费后清零 | 每配置核对 `accepted_sends == rx_events`（18/18 配置成立）；Phase A 断言事件数恰等于探针数 |
| 不覆盖未确认的字 | `pending` 置位后 `tx_ready = ~pending`；`tx_fire = tx_valid & tx_ready`，忙时第二次写不被采样；ack 沿握手返回、同步回慢域且 `ack_seen == req_tog` 后才清 `pending` | Phase B：首字未确认时驱动不同字 `0xDEADBEEF` 并保持 valid 16 个慢周期，断言 `tx_ready=0`、`slot_data` 不变、`req_tog` 不翻转；随后 `0x12345678`、`0xCAFEBABE` 各交付一次且顺序正确 |
| 两域重置后不交付旧内容 | 两域各有异步低有效复位，清零 `slot_data/req_tog/pending`、`req_sync/req_d`、`ack_tog/rx_data/rx_valid`、`ack_sync`；复位后所有 toggle=0，协议回到空闲 | Phase D：毒字 `0xDEAD_BEEF^seed` 到达快端但 `rx_ready=0` 不确认；同时拉低两域复位，检查所有状态/输出清零；释放后 24 个慢周期守护窗内事件计数不增、`rx_valid` 恒低；复位后 4 个标记字 `0x5E70_00xx` 全部正确 |
| 无背压固定周期比下 ≤ 8 慢周期可见 | 前向路径只有 toggle 同步链（2 级）+ 边沿检测 + 输出寄存器，延迟上界约 `3·T_fast` | Phase A：`rx_ready` 恒 1，固定 `TS_PS/TF_PS` 周期比与相位，逐笔记录 `t_acc`（发送接受慢沿）→ `t_vis`（`rx_valid` 上升沿），每笔断言 `≤ 8.0` 慢周期 |
| 多相位仿真 | 测试台用 plusarg 配置周期与相位 | 18 个配置扫描周期比 2/3.33/4/6/8 × 多种相位偏移 + 复位释放偏移 + 随机种子，全部 `RESULT: PASS` |
| 综合无锁存器 | 所有状态均为带时钟/复位的寄存器；组合逻辑为完整赋值的连续赋值 | `synth/synth.ys` + `synth/run_synth.sh`：Yosys `synth`→`check`→`stat`，grep `$_DLATCH`/latch 警告并检查写出网表，发现锁存器即退出非零 |

---

## 2. 接口

```verilog
module mailbox_cdc #(
    parameter integer WIDTH       = 32,  // 状态字位宽
    parameter integer SYNC_STAGES = 2   // toggle 同步级数 (>=2)
) (
    // 慢时钟域（生产者）
    input  wire             clk_s,
    input  wire             rst_s_n,     // 异步低有效复位
    input  wire [WIDTH-1:0] tx_data,     // 待发送状态字
    input  wire             tx_valid,     // 生产者 valid
    output wire             tx_ready,     // 槽位空闲（无未确认字）
    // 快时钟域（消费者）
    input  wire             clk_f,
    input  wire             rst_f_n,       // 异步低有效复位
    output reg  [WIDTH-1:0] rx_data,      // 交付的状态字（保持到消费）
    output reg              rx_valid,     // 每次发送一次断言，保持至握手
    input  wire             rx_ready      // 消费者 ready（确认）
);
```

两侧均为标准 **valid/ready** 握手：`tx_valid && tx_ready` 在慢沿完成一次
发送；`rx_valid && rx_ready` 在快沿完成一次接收确认。

---

## 3. 协议与时序

单槽 + 单比特 toggle 四相握手（请求/应答各一条 toggle 跨域，数据不跨同步器、
由握手保证稳定）：

```
慢域 clk_s                快域 clk_f
  │                          │
  │ tx_valid=1, tx_data=D    │
  │ tx_ready=1               │
  ├─ edge E0: 接受发送        │
  │   slot_data <= D  ───────────────►  (D 在慢域保持，直到 ack)
  │   req_tog   <= ~0 (=1)   │
  │   pending   <= 1         │
  │ tx_ready -> 0            │
  │                          ├─ 2 级同步 req_tog (req_sync)
  │                          ├─ 边沿检测 req_evt（单快周期脉冲）
  │                          ├─ rx_data <= D ; rx_valid <= 1
  │                          │
  │                          │  rx_ready=1（消费者取走）
  │                          ├─ edge: rx_valid <= 0
  │                          │        ack_tog <= ~0 (=1)
  │◄─────────────────────────── ack_tog 经 2 级同步 (ack_sync)
  ├─ ack_seen(=ack_sync[last]) == req_tog(=1)
  │   pending <= 0 ; tx_ready -> 1   // 槽位可接受下一次发送
```

关键点：

1. **数据安全**：`D` 在慢域发送沿才写入 `slot_data`，而快域采样它的时刻是
   请求 toggle 穿过 2 级同步并被边沿检测后的快沿（距发送沿至少 2~3 个快
   周期）；更重要的是，下一次慢域写必须等 ack 往返完成，因此 `slot_data`
   在整个跨域期间不变。多 bit 数据总线不需要、也不应该用多级 FF 直接同步
   （那样反而会产生位间偏斜）——握手即数据valid 保证。
2. **事件不重复**：toggle 是电平翻转而非脉冲，同步链 + 边沿检测把每次翻转
   还原成一个单周期事件；同步器亚稳态即使发生，也只会被同步链吸收，不会
   产生多次边沿。
3. **背压闭环**：`pending` 是慢域唯一的“槽占用”状态；ack 匹配前 `tx_ready`
   恒低，生产者按 valid/ready 协议保持数据，DUT 不丢字、不覆盖。

### 延迟上界（前向可见性）

设快周期 `Tf`、慢周期 `Ts`，`SYNC_STAGES=2`。从发送接受的慢沿（toggle 在
该沿之后更新）到 `rx_valid` 断言：

- 第一次同步采样最多等待 `≤ Tf`（若快慢沿重合，同一沿采到旧值，等价多等
  一个 `Tf`）；
- 两级链 + 边沿检测 + 输出寄存器再需约 `2·Tf`。

故 `t_vis − t_acc ≤ 3·Tf`（保守）。矩阵中最小周期比为 `Ts/Tf = 2`，于是
上界 `≤ 1.5·Ts`，与实测最大值 **1.500 个慢周期** 完全吻合，远小于 8。

---

## 4. 多相位仿真结果

测试台 `sim/tb_mailbox.v` 是自检查的，内置四个阶段：

- **Phase 0**：两域初始复位，检查空闲态；
- **Phase A**：无背压（`rx_ready=1`）固定周期比，`LAT_N` 个带图样探针，
  逐笔测量延迟并断言 ≤ 8 慢周期，核对事件数；
- **Phase B**：覆盖对抗（见对照表）；
- **Phase C**：LFSR 随机 `rx_ready` 背压下 `N_STRESS` 个随机字，有序记分板
  全匹配并排空；
- **Phase D**：双域复位丢弃未确认毒字 + 守护窗 + 复位后标记字。

运行 `bash sim/run_matrix.sh` 会编译一次并扫描下表 18 个配置
（`results/sim/logs/<名>.log` 为完整日志，`results/SIM_REPORT.md` 为自动
渲染报告，`results/sim/results.tsv` 为机读结果）。

| 配置 | Ts/Tf | 相位偏移 (ps) | 复位释放偏移 (ps) | seed | 压力发送数 | 最大延迟 (慢周期) | 结果 |
|---|---:|---:|---:|---:|---:|---:|:--:|
| `r2_ph0000` | 2.000 | 0 | 0 | 101 | 100 | **1.500** | ✅ PASS |
| `r2_ph1250` | 2.000 | 1250 | 0 | 102 | 100 | 1.125 | ✅ PASS |
| `r2_ph2500` | 2.000 | 2500 | 0 | 103 | 100 | 1.250 | ✅ PASS |
| `r2_ph3750` | 2.000 | 3750 | 0 | 104 | 100 | 1.375 | ✅ PASS |
| `r4_ph0000` | 4.000 | 0 | 0 | 201 | 120 | 0.750 | ✅ PASS |
| `r4_ph0625` | 4.000 | 625 | 0 | 202 | 120 | 0.562 | ✅ PASS |
| `r4_ph1250` | 4.000 | 1250 | 0 | 203 | 120 | 0.625 | ✅ PASS |
| `r4_ph1875` | 4.000 | 1875 | 0 | 204 | 120 | 0.688 | ✅ PASS |
| `r8_ph0000` | 8.000 | 0 | 0 | 301 | 120 | 0.375 | ✅ PASS |
| `r8_ph0312` | 8.000 | 312 | 0 | 302 | 120 | 0.281 | ✅ PASS |
| `r8_ph0625` | 8.000 | 625 | 0 | 303 | 120 | 0.312 | ✅ PASS |
| `r8_ph0937` | 8.000 | 937 | 0 | 304 | 120 | 0.344 | ✅ PASS |
| `r10_3_ph0000` | 3.333 | 0 | 0 | 401 | 100 | 0.900 | ✅ PASS |
| `r10_3_ph1500` | 3.333 | 1500 | 0 | 402 | 100 | 0.850 | ✅ PASS |
| `r6_ph0000` | 6.000 | 0 | 0 | 501 | 100 | 0.496 | ✅ PASS |
| `r6_ph0417` | 6.000 | 417 | 0 | 502 | 100 | 0.371 | ✅ PASS |
| `rst_skew_r4` | 4.000 | 733 | 3000 | 601 | 80 | 0.573 | ✅ PASS |
| `vcd_demo_r4` | 4.000 | 1250 | 0 | 701 | 40 | 0.625 | ✅ PASS |

所有配置的收尾计数完全一致地满足协议不变量（以 `r2_ph0000` 为例）：

```
COUNTS accepted_sends=119 rx_events=119 rx_handshakes=118
       scoreboard_head=4 tail=4 errors=0
RESULT: PASS TS=10000 TF=5000 PHASE=0 SKEW=0 SEED=101
```

- `accepted_sends == rx_events`：一次发送恰好一个事件；
- `rx_handshakes == accepted_sends - 1`：唯一未握手的是 Phase D 被复位
  丢弃的毒字（符合设计）；
- `scoreboard_head == tail == 4`：复位后 4 个标记字全部按序消费，无残留；
- 全日志无任何 `[FAIL]` 行。

延迟逐笔记录示例（最差配置 `r2_ph0000`，全部探针均为 1.500 TS）：

```
[LAT] probe=0 data=0xc0a55a00 t_acc=100000 t_vis=115000 latency=1.500 slow_cycles
[LAT] probe=1 data=0xc0a45a06 t_acc=160000 t_vis=175000 latency=1.500 slow_cycles
...
PHASE A done: probes=12 max_latency=1.500 TS avg_latency=1.500 TS
```

波形：`results/sim/vcd_demo_r4.vcd`（另有 `results/sim/r4_ph1250.vcd`），
包含 `clk_s/clk_f/rst_*`、`tx_*`、`rx_*` 及层次内部信号
`dut.req_tog`、`dut.ack_tog`、`dut.pending`、`dut.slot_data`、
`dut.req_sync`、`dut.ack_sync`，可用 GTKWave 打开。

---

## 5. 综合：无锁存器结果

运行 `bash synth/run_synth.sh`（等价于 `yosys -s synth/synth.ys`），产物：

- `results/synth/synth.log` — 完整 Yosys 日志；
- `results/synth/mailbox_cdc_synth.v` — 门级网表；
- `results/SYNTH_REPORT.md` — 自动提取的证据报告。

关键输出（Yosys 0.23，通用映射，无厂商库）：

```
Checking module mailbox_cdc...
Found and reported 0 problems.

=== mailbox_cdc ===
   Number of wires:                 28
   Number of wire bits:            123
   Number of public wires:          20
   Number of public wire bits:     115
   Number of memories:               0
   Number of memory bits:            0
   Number of processes:              0
   Number of cells:                 84
     $_ANDNOT_                       2
     $_DFFE_PN0P_                   68
     $_DFF_PN0_                      5
     $_MUX_                          1
     $_NAND_                         2
     $_NOT_                          3
     $_XNOR_                         2
     $_XOR_                          1
```

- 触发器位合计 `68 + 5 = 73`，与 RTL 全部寄存器位宽一一对应
  （`slot_data` 32 + `rx_data` 32 + `req_sync` 2 + `ack_sync` 2 +
  `req_tog/pending/req_d/ack_tog/rx_valid` 各 1 = 73）；
- **直方图中没有任何 `$_DLATCH_*` 单元**；脚本对日志和写出的网表分别做
  `DLATCH` 模式检查，命中即失败；本次结果 `latches=0 flops=73 cells=84`；
- 日志中 `PROC_DLATCH` 只是 Yosys `proc` pass 的标准步骤名
  （“把进程同步转换为锁存器/触发器”），本设计所有时序进程都被转换为
  `$_DFF*`，没有产生锁存器。

RTL 中所有 `always` 块都以时钟沿 + 异步复位为敏感表，所有 `reg` 都在复位
或时钟分支中赋值；`tx_ready`、`tx_fire`、`req_evt`、`ack_seen` 均为完整
赋值的连续赋值，因此结构上不可能推断锁存器。

---

## 6. 复现实验

```bash
# 一键：完整多相位矩阵 + 综合（约 1~2 分钟）
bash run_all.sh

# 只跑仿真矩阵（18 配置）
bash sim/run_matrix.sh
# 快速冒烟（4 配置）
bash sim/run_matrix.sh quick

# 只跑综合与锁存器检查
bash synth/run_synth.sh

# 单配置手工运行（plusarg 调周期/相位/种子）
iverilog -g2012 -Wall -o /tmp/tb.vvp rtl/mailbox_cdc.v sim/tb_mailbox.v
vvp /tmp/tb.vvp +TS_PS=10000 +TF_PS=2500 +PHASE_PS=1250 +SEED=203 \
     +N_STRESS=120 +LAT_N=12
# 导出波形：追加 +DUMP=1 +VCD_FILE=/tmp/mb.vcd
```

预期：每个配置最后一行打印 `RESULT: PASS ...`；`run_all.sh` 结尾打印
`ALL CHECKS PASSED` 且退出码 0。

---

## 7. 交付文件

```
/workspace
├── README.md                     本说明（需求映射 + 结果 + 复现）
├── run_all.sh                   一键：仿真矩阵 + 综合
├── rtl/
│   └── mailbox_cdc.v            单槽 toggle 握手邮箱 RTL（可综合 Verilog-2001）
├── sim/
│   ├── tb_mailbox.v             自检查多相位测试台（Phase 0~D）
│   ├── run_matrix.sh           18 配置矩阵编译/运行/判定脚本
│   └── collect_results.py        日志/TSV → results/SIM_REPORT.md
├── synth/
│   ├── synth.ys                 Yosys 综合脚本
│   └── run_synth.sh             综合 + 无锁存器检查 + SYNTH_REPORT.md
└── results/
    ├── SIM_REPORT.md            多相位仿真报告（自动生成）
    ├── SYNTH_REPORT.md          综合/无锁存器报告（自动生成）
    ├── sim/
    │   ├── tb_mailbox.vvp       编译产物
    │   ├── compile.log          编译日志（-Wall 无警告）
    │   ├── results.tsv          18 配置机读结果
    │   ├── logs/<name>.log      每配置完整日志（含逐笔延迟）
    │   ├── vcd_demo_r4.vcd      示例波形
    │   └── r4_ph1250.vcd        相位扫描代表配置波形
    └── synth/
        ├── synth.log            Yosys 完整日志 + stat 直方图
        └── mailbox_cdc_synth.v  门级网表
```

---

## 8. 真实工程落地备注

本交付验证 RTL 功能、CDC 握手行为与“不推断锁存器”的结构性质。接入真实
FPGA/ASIC 流程时还应：

1. 在 SDC 中声明 `clk_s`、`clk_f` 为两个异步时钟域（`set_clock_groups
   -asynchronous` 或对 toggle/握手路径 `set_false_path`）；握手协议已保证
   数据准静态，`slot_data → rx_data` 不需要同步器，但需在约束/CDC 工具
   （如 SpyGlass CDC）中按 handshake 模式审查；
2. 对异步复位做复位释放同步（或确认工具/库的复位恢复时序满足要求）；
3. 用目标工艺库重新综合并做静态时序分析；必要时把 `SYNC_STAGES` 提高到
   3 以满足更高 MTBF 要求（延迟预算仍远小于 8 个慢周期）；
4. 若消费者需要更严格的读语义，可直接使用 `rx_valid/rx_data/rx_ready`
   valid/ready 接口；本设计的 `rx_valid` 在消费者 ready 前保持，数据不
   会被下一字覆盖（下一字必须等 ack 往返后才会进入槽位）。
