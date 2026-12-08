#!/usr/bin/env python3
"""Collect mailbox simulation logs into results/SIM_REPORT.md.

Usage: python3 -I sim/collect_results.py <repo-root>
Reads results/sim/results.tsv (written by run_matrix.sh) and the per-config
logs for any extra detail.  Exits non-zero if any row is FAIL.
"""
import os
import re
import sys


def main(root: str) -> int:
    sim_dir = os.path.join(root, "results", "sim")
    tsv = os.path.join(sim_dir, "results.tsv")
    out_md = os.path.join(root, "results", "SIM_REPORT.md")

    rows = []
    if os.path.exists(tsv):
        with open(tsv, encoding="utf-8", errors="replace") as f:
            for line in f:
                line = line.rstrip("\n")
                if not line.strip():
                    continue
                p = line.split("\t")
                # name ts tf phase skew seed n status max avg rc counts
                if len(p) >= 11:
                    rows.append(p)

    n_pass = sum(1 for r in rows if r[7] == "PASS")
    n_fail = len(rows) - n_pass
    max_lat_all = 0.0
    for r in rows:
        try:
            max_lat_all = max(max_lat_all, float(r[8]))
        except (ValueError, IndexError):
            pass

    lines = []
    lines.append("# 多相位仿真结果 — mailbox_cdc\n")
    lines.append("由 `sim/run_matrix.sh` + `sim/collect_results.py` 自动生成。\n")
    lines.append(f"- 配置数：**{len(rows)}**；通过：**{n_pass}**；失败：**{n_fail}**")
    lines.append(f"- 所有配置中实测最大可见延迟：**{max_lat_all:.3f} 个慢时钟周期** "
                 "（预算 8.000）\n")
    lines.append("慢时钟周期固定 `TS_PS=10000`（10 ns）；快时钟周期 `TF_PS` 与相位 "
                 "`PHASE_PS` 按下表扫描。延迟定义：慢域发送被接收的时钟沿 → 快域 "
                 "`rx_valid` 首次断言的时刻，换算为慢周期数（测试台逐笔测量并断言 ≤ 8）。\n")
    lines.append("| 配置 | TS(ps) | TF(ps) | 周期比 TS/TF | 相位偏移(ps) | 复位释放偏移(ps) | seed | 压力发送数 | 结果 | 最大延迟(慢周期) | 平均延迟 |")
    lines.append("|---|---:|---:|---:|---:|---:|---:|---:|:--:|---:|---:|")
    for r in rows:
        name, ts, tf, ph, skew, seed, nst, status, mx, av = r[:10]
        try:
            ratio = f"{int(ts)/int(tf):.3f}"
        except (ValueError, ZeroDivisionError):
            ratio = "?"
        badge = "✅ PASS" if status == "PASS" else "❌ FAIL"
        lines.append(f"| `{name}` | {ts} | {tf} | {ratio} | {ph} | {skew} | {seed} | {nst} | {badge} | {mx} | {av} |")

    lines.append("\n## 检查项（每个配置均执行）\n")
    lines.append("1. **初始双域复位**：复位释放后 `tx_ready=1`、`rx_valid=0`、事件计数为 0。")
    lines.append("2. **Phase A 无背压固定周期比延迟**：每个探针逐笔测量可见延迟 ≤ 8 慢周期；"
                 "事件数恰等于发送数（一次发送一次事件，无重复/丢失）。")
    lines.append("3. **撕裂读监测**：`rx_valid` 期间每个快时钟采样沿，`rx_data` 必须等于记分板中"
                 "下一个完整期望字（任何新旧拼接都会失配）。")
    lines.append("4. **Phase B 覆盖对抗**：槽位未确认时驱动不同字并保持 valid 16 个慢周期，"
                 "DUT 必须持续 `tx_ready=0`、`slot_data` 保持首字、`req_tog` 不翻转；"
                 "随后首字 `0x12345678` 与次字 `0xCAFEBABE` 各交付一次且顺序正确。")
    lines.append("5. **Phase C 随机背压**：LFSR 随机 `rx_ready` 下发送 N 个随机字，"
                 "有序记分板全部匹配、队列排空。")
    lines.append("6. **Phase D 双域复位恢复**：先让毒字 `0xDEAD_BEEF^seed` 到达快端但不确认，"
                 "同时拉低两个复位；复位期间 `rx_valid/rx_data` 与慢域 `pending/req_tog/ack_tog` "
                 "全部清零；释放后 24 个慢周期守护窗内无旧事件；复位后 4 个标记字正确交付。")
    lines.append("\n## 复现\n")
    lines.append("```bash")
    lines.append("# 完整多相位矩阵（约十几个配置，秒级完成）")
    lines.append("bash sim/run_matrix.sh")
    lines.append("# 快速冒烟")
    lines.append("bash sim/run_matrix.sh quick")
    lines.append("# 单配置手工运行示例")
    lines.append("iverilog -g2012 -Wall -o results/sim/tb.vvp rtl/mailbox_cdc.v sim/tb_mailbox.v")
    lines.append("vvp results/sim/tb.vvp +TS_PS=10000 +TF_PS=2500 +PHASE_PS=1250 +SEED=203")
    lines.append("```\n")
    lines.append("完整逐笔日志在 `results/sim/logs/<配置名>.log`；"
                 "VCD 波形在 `results/sim/vcd_demo_r4.vcd`（可在 gtkwave 中查看）。\n")

    with open(out_md, "w", encoding="utf-8") as f:
        f.write("\n".join(lines))

    print("\n".join(lines[:14]))
    print(f"\n[collect] wrote {out_md}")
    return 1 if n_fail else 0


if __name__ == "__main__":
    root = sys.argv[1] if len(sys.argv) > 1 else os.path.dirname(
        os.path.dirname(os.path.abspath(__file__)))
    sys.exit(main(root))
