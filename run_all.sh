#!/usr/bin/env bash
# Run the full delivery verification: multi-phase simulation matrix + synthesis.
set -u
cd "$(dirname "${BASH_SOURCE[0]}")"
chmod +x sim/run_matrix.sh sim/collect_results.py synth/run_synth.sh 2>/dev/null || true

echo "########## 1/2 multi-phase simulation matrix ##########"
bash sim/run_matrix.sh "$@"
SIM_RC=$?

echo "########## 2/2 latch-free synthesis ##########"
bash synth/run_synth.sh
SYN_RC=$?

echo
echo "==================== DELIVERY SUMMARY ===================="
echo "simulation matrix rc = $SIM_RC  (see results/SIM_REPORT.md)"
echo "synthesis rc         = $SYN_RC  (see results/SYNTH_REPORT.md)"
if [ "$SIM_RC" -eq 0 ] && [ "$SYN_RC" -eq 0 ]; then
    echo "ALL CHECKS PASSED"
else
    echo "SOME CHECKS FAILED"
fi
exit $(( SIM_RC != 0 || SYN_RC != 0 ))
