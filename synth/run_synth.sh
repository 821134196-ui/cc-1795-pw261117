#!/usr/bin/env bash
#==============================================================================
# run_synth.sh — synthesize mailbox_cdc with Yosys and prove no latches.
#
# Outputs:
#   results/synth/synth.log              full Yosys log + stat histogram
#   results/synth/mailbox_cdc_synth.v   gate-level netlist
#   results/SYNTH_REPORT.md              extracted latch/FF evidence
#
# Exits non-zero if a latch cell is found or Yosys fails.
#==============================================================================
set -u

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ROOT="$(cd "$SCRIPT_DIR/.." && pwd)"
OUT="$ROOT/results/synth"
mkdir -p "$OUT"

LOG="$OUT/synth.log"
NET="$OUT/mailbox_cdc_synth.v"

cd "$ROOT"

echo "[synth] yosys synthesis (log: $LOG)"
if ! yosys -s "$ROOT/synth/synth.ys" > "$LOG" 2>&1; then
    echo "[synth] YOSYS FAILED — tail of log:"
    tail -n 40 "$LOG"
    exit 1
fi

echo "[synth] checking for latch cells / latch warnings..."
LATCH_HITS=$(grep -nE '\$_DLATCH|DLATCH_[A-Z]|Found latch|latch inferred|inferred latch' "$LOG" || true)
if [ -n "$LATCH_HITS" ]; then
    echo "[synth][FAIL] latch evidence found:"
    echo "$LATCH_HITS"
    exit 1
fi

# Also inspect the emitted netlist for latch primitives.
if [ -f "$NET" ] && grep -qE 'DLATCH' "$NET"; then
    echo "[synth][FAIL] DLATCH primitive present in written netlist $NET"
    grep -nE 'DLATCH' "$NET" | head
    exit 1
fi

# Extract ONLY the final stat histogram (the explicit `stat` command; `synth`
# prints its own identical table earlier).  Capture from the last
# "Printing statistics." line up to the Verilog backend run by write_verilog.
STAT_SECTION=$(awk '/Printing statistics\./{out=""} {out=out $0 ORS} /Executing Verilog backend/{printf "%s", out; exit}' "$LOG")
STAT_SECTION=$(printf '%s\n' "$STAT_SECTION" | sed '/Executing Verilog backend/d')
FF_COUNT=$(printf '%s\n' "$STAT_SECTION" | grep -oE '\$_DFF[A-Z0-9_]*[[:space:]]+[0-9]+' | awk '{s+=$NF} END{print s+0}')
LATCH_COUNT=$(printf '%s\n' "$STAT_SECTION" | grep -oE '\$_DLATCH[A-Z0-9_]*[[:space:]]+[0-9]+' | awk '{s+=$NF} END{print s+0}')
TOTAL_CELLS=$(printf '%s\n' "$STAT_SECTION" | grep -E 'Number of cells:' | tail -1 | sed -E 's/.*Number of cells:[[:space:]]*([0-9]+).*/\1/')
YOSYS_VER=$(yosys --version 2>/dev/null || echo yosys)

cat > "$ROOT/results/SYNTH_REPORT.md" <<EOF
# 综合结果 — mailbox_cdc（${YOSYS_VER}）

命令：

\`\`\`bash
bash synth/run_synth.sh
# 等价于： yosys -s synth/synth.ys
\`\`\`

- 顶层模块：\`mailbox_cdc\`（WIDTH=32, SYNC_STAGES=2）
- 综合方式：Yosys 通用流程（\`read_verilog -sv\` → \`synth -top mailbox_cdc\`
  （内部含 hierarchy/proc/opt/fsm/techmap）→ \`check\` → \`stat\` →
  \`write_verilog\`），未指定厂商工艺库，映射到内部门级原语
  （\`\$_DFF_*\` / \`\$_DFFE_*\` / \`\$_MUX_*\` / 门单元）。
- **锁存器检查：未发现任何 \`\$_DLATCH_*\` 单元，日志中无 latch 推断警告；
  写出的网表 \`results/synth/mailbox_cdc_synth.v\` 中也无 DLATCH 原语。**
- 触发器单元总数（\`\$_DFF_*\`）：**${FF_COUNT}**
- 锁存器单元总数（\`\$_DLATCH_*\`）：**${LATCH_COUNT}**
- 设计单元总数（stat）：**${TOTAL_CELLS:-见日志}**

## stat 单元直方图（摘录）

\`\`\`text
${STAT_SECTION}
\`\`\`

## 结论

所有状态都由带时钟和复位的寄存器实现（慢域 slot/req_tog/pending/ack_sync，
快域 req_sync/req_d/ack_tog/rx_data/rx_valid），组合逻辑仅为
\`tx_fire\`、\`tx_ready\`、\`req_evt\`、\`ack_seen\` 等完整赋值的连续赋值，
因此综合结果**无锁存器（latch-free）**。完整日志见
\`results/synth/synth.log\`，门级网表见 \`results/synth/mailbox_cdc_synth.v\`。

> 注：本流程验证 RTL 可综合且不推断锁存器；实际 ASIC/FPGA 交付时还应在
> 约束中声明两个异步时钟域并对 toggle 握手路径做 CDC 约束（握手协议本身
> 保证数据稳定，data bus 不做同步器），并按目标库重新跑综合与时序分析。
EOF

echo "[synth] OK: latches=${LATCH_COUNT} flops=${FF_COUNT} cells=${TOTAL_CELLS:-?}"
echo "[synth] report -> $ROOT/results/SYNTH_REPORT.md"
