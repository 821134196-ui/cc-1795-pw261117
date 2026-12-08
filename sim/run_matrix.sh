#!/usr/bin/env bash
#==============================================================================
# run_matrix.sh — compile mailbox_cdc + tb_mailbox once, then sweep clock
# ratio / phase offset / reset skew / seed configurations.
#
# Usage: sim/run_matrix.sh [quick]
#   quick : small fast smoke matrix (used by CI / first bring-up)
#
# Produces:
#   results/sim/tb_mailbox.vvp        compiled simulation
#   results/sim/compile.log           iverilog build log (warnings visible)
#   results/sim/logs/<name>.log       per-configuration full log
#   results/sim/results.tsv           machine-readable per-config results
#   results/SIM_REPORT.md             rendered markdown table (collector)
#
# Exits non-zero if any configuration fails.
#==============================================================================
set -u

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ROOT="$(cd "$SCRIPT_DIR/.." && pwd)"
SIM_DIR="$ROOT/results/sim"
LOG_DIR="$SIM_DIR/logs"
mkdir -p "$LOG_DIR"

VVP="$SIM_DIR/tb_mailbox.vvp"
TS=10000   # slow period in ps (100 MHz)

echo "[build] iverilog compile -> $VVP"
if ! iverilog -g2012 -Wall -o "$VVP" \
        "$ROOT/rtl/mailbox_cdc.v" "$ROOT/sim/tb_mailbox.v" \
        > "$SIM_DIR/compile.log" 2>&1; then
    echo "[build] COMPILE FAILED — see $SIM_DIR/compile.log"
    cat "$SIM_DIR/compile.log"
    exit 1
fi
if grep -E 'warning|Warning' "$SIM_DIR/compile.log" >/dev/null; then
    echo "[build] warnings in compile.log:"
    grep -E 'warning|Warning' "$SIM_DIR/compile.log" | sed 's/^/    /'
else
    echo "[build] clean compile, no warnings"
fi

# Configuration spec: name|TF_PS|PHASE_PS|RST_SKEW_PS|SEED|N_STRESS|DUMP
# TS_PS is fixed at $TS for every case; ratios are TS/TF.
if [ "${1:-full}" = "quick" ]; then
    CONFIGS=(
        "smoke_r4_p0|2500|0|0|1|24|0"
        "smoke_r4_ph1250|2500|1250|0|2|24|0"
        "smoke_r2_ph3750|5000|3750|0|3|24|0"
        "smoke_r8_ph0937|1250|937|0|4|24|0"
    )
else
    CONFIGS=(
        # ratio 2:1, four phase offsets across the fast period
        "r2_ph0000|5000|0|0|101|100|0"
        "r2_ph1250|5000|1250|0|102|100|0"
        "r2_ph2500|5000|2500|0|103|100|0"
        "r2_ph3750|5000|3750|0|104|100|0"
        # ratio 4:1, four phase offsets
        "r4_ph0000|2500|0|0|201|120|0"
        "r4_ph0625|2500|625|0|202|120|0"
        "r4_ph1250|2500|1250|0|203|120|1"
        "r4_ph1875|2500|1875|0|204|120|0"
        # ratio 8:1, four phase offsets
        "r8_ph0000|1250|0|0|301|120|0"
        "r8_ph0312|1250|312|0|302|120|0"
        "r8_ph0625|1250|625|0|303|120|0"
        "r8_ph0937|1250|937|0|304|120|0"
        # non-integer fixed ratios
        "r10_3_ph0000|3000|0|0|401|100|0"
        "r10_3_ph1500|3000|1500|0|402|100|0"
        "r6_ph0000|1667|0|0|501|100|0"
        "r6_ph0417|1667|417|0|502|100|0"
        # staggered reset release between the two domains
        "rst_skew_r4|2500|733|3000|601|80|0"
        # VCD demo (moderate stress so the waveform stays small)
        "vcd_demo_r4|2500|1250|0|701|40|1"
    )
fi

TSV="$SIM_DIR/results.tsv"
: > "$TSV"
FAIL_COUNT=0
PASS_COUNT=0

for spec in "${CONFIGS[@]}"; do
    IFS='|' read -r NAME TF PH SKEW SEED NST DUMP <<< "$spec"
    LOG="$LOG_DIR/${NAME}.log"
    VCD="$SIM_DIR/${NAME}.vcd"
    echo "[run ] $NAME  TS=$TS TF=$TF phase=$PH skew=$SKEW seed=$SEED n=$NST dump=$DUMP"

    EXTRA=()
    if [ "$DUMP" = "1" ]; then
        EXTRA=(+DUMP=1 "+VCD_FILE=$VCD" +LAT_N=16)
    fi

    set +e
    vvp "$VVP" \
        "+TS_PS=$TS" "+TF_PS=$TF" "+PHASE_PS=$PH" "+RST_SKEW_PS=$SKEW" \
        "+SEED=$SEED" "+N_STRESS=$NST" \
        "${EXTRA[@]}" > "$LOG" 2>&1
    RC=$?
    set -e

    if grep -q 'RESULT: PASS' "$LOG"; then
        STATUS=PASS
        PASS_COUNT=$((PASS_COUNT + 1))
    else
        STATUS=FAIL
        FAIL_COUNT=$((FAIL_COUNT + 1))
        echo "    !!! $NAME FAILED (vvp rc=$RC) — tail of log:"
        tail -n 25 "$LOG" | sed 's/^/        /'
    fi

    MAXLAT=$(grep -oE 'max_latency=[0-9.]+ TS' "$LOG" | head -1 | cut -d= -f2 | cut -d' ' -f1)
    AVGLAT=$(grep -oE 'avg_latency=[0-9.]+ TS' "$LOG" | head -1 | cut -d= -f2 | cut -d' ' -f1)
    COUNTS=$(grep -E '^COUNTS' "$LOG" | tail -1)
    echo -e "${NAME}\t${TS}\t${TF}\t${PH}\t${SKEW}\t${SEED}\t${NST}\t${STATUS}\t${MAXLAT:-NA}\t${AVGLAT:-NA}\t${RC}\t${COUNTS}" >> "$TSV"
done

echo "----------------------------------------------------------------"
echo "[matrix] PASS=$PASS_COUNT FAIL=$FAIL_COUNT  (logs: $LOG_DIR)"

echo "[report] rendering $ROOT/results/SIM_REPORT.md"
python3 -I "$SCRIPT_DIR/collect_results.py" "$ROOT"

if [ "$FAIL_COUNT" -ne 0 ]; then
    echo "[matrix] SOME CONFIGURATIONS FAILED"
    exit 1
fi
echo "[matrix] ALL CONFIGURATIONS PASSED"
