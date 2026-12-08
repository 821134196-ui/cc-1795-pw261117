# 综合结果 — mailbox_cdc（Yosys 0.23 (git sha1 7ce5011c24b)）

命令：

```bash
bash synth/run_synth.sh
# 等价于： yosys -s synth/synth.ys
```

- 顶层模块：`mailbox_cdc`（WIDTH=32, SYNC_STAGES=2）
- 综合方式：Yosys 通用流程（`read_verilog -sv` → `synth -top mailbox_cdc`
  （内部含 hierarchy/proc/opt/fsm/techmap）→ `check` → `stat` →
  `write_verilog`），未指定厂商工艺库，映射到内部门级原语
  （`$_DFF_*` / `$_DFFE_*` / `$_MUX_*` / 门单元）。
- **锁存器检查：未发现任何 `$_DLATCH_*` 单元，日志中无 latch 推断警告；
  写出的网表 `results/synth/mailbox_cdc_synth.v` 中也无 DLATCH 原语。**
- 触发器单元总数（`$_DFF_*`）：**73**
- 锁存器单元总数（`$_DLATCH_*`）：**0**
- 设计单元总数（stat）：**84**

## stat 单元直方图（摘录）

```text
4. Printing statistics.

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

## 结论

所有状态都由带时钟和复位的寄存器实现（慢域 slot/req_tog/pending/ack_sync，
快域 req_sync/req_d/ack_tog/rx_data/rx_valid），组合逻辑仅为
`tx_fire`、`tx_ready`、`req_evt`、`ack_seen` 等完整赋值的连续赋值，
因此综合结果**无锁存器（latch-free）**。完整日志见
`results/synth/synth.log`，门级网表见 `results/synth/mailbox_cdc_synth.v`。

> 注：本流程验证 RTL 可综合且不推断锁存器；实际 ASIC/FPGA 交付时还应在
> 约束中声明两个异步时钟域并对 toggle 握手路径做 CDC 约束（握手协议本身
> 保证数据稳定，data bus 不做同步器），并按目标库重新跑综合与时序分析。
