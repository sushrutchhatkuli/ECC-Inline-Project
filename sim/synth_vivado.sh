#!/usr/bin/env bash
# ---------------------------------------------------------------------------
# synth_vivado.sh -- out-of-context Artix-7 synthesis / implementation
#
# Usage (from Git Bash, anywhere in the repo):
#   sim/synth_vivado.sh              # default: all targets
#   sim/synth_vivado.sh enc          # secded_encoder  (combinational)
#   sim/synth_vivado.sh dec          # secded_decoder  (combinational)
#   sim/synth_vivado.sh wrap         # ecc_axil_ctrl   (placed and routed)
#   sim/synth_vivado.sh all
#
#   PART=xc7a35tcsg324-1  sim/synth_vivado.sh   # override the target device
#   WRAP_PERIOD=3.0       sim/synth_vivado.sh   # override the clock constraint
#
# WHY THIS RUNS OUTSIDE THE REPO (same reason as run_xsim.sh)
# ----------------------------------------------------------
# vivado.bat is a cmd.exe batch wrapper, and this repo's path contains spaces
# and parentheses, which cmd batch parsing mangles. So the tool is run from a
# scratch directory with a clean path, every source and the Tcl script are
# handed over as 8.3 short paths, and the reports are copied back into
# docs/results/ afterwards.
#
# HONESTY OF THE NUMBERS
# ----------------------
#   enc / dec : out-of-context synthesis. The reported logic delay and logic-
#               level count describe the combinational cone; LUT counts are
#               the synthesis estimate. These are what Phase 1 estimated
#               analytically, so they are the cross-check.
#   wrap      : out-of-context synthesis followed by place AND route. The
#               reported Fmax is POST-ROUTE -- it includes real routing delay,
#               not the optimistic pre-route estimate. This is the Phase 2
#               Fmax figure.
# ---------------------------------------------------------------------------
set -euo pipefail

REPO="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
VIVADO_HOME="${VIVADO_HOME:-/c/Xilinx/2025.1/Vivado}"
PART="${PART:-xc7a35tcsg324-1}"
WRAP_PERIOD="${WRAP_PERIOD:-3.0}"
COMB_PERIOD="10.0"

TARGETS="enc dec wrap"

target_top() {
  case "$1" in
    enc)  echo "secded_encoder" ;;
    dec)  echo "secded_decoder" ;;
    wrap) echo "ecc_axil_ctrl" ;;
    *)    echo "" ;;
  esac
}

target_mode() {
  case "$1" in
    enc|dec) echo "comb" ;;
    wrap)    echo "impl" ;;
  esac
}

target_period() {
  case "$1" in
    enc|dec) echo "$COMB_PERIOD" ;;
    wrap)    echo "$WRAP_PERIOD" ;;
  esac
}

target_sources() {
  case "$1" in
    enc)  echo "rtl/ecc_hsiao_pkg.sv rtl/secded_encoder.sv" ;;
    dec)  echo "rtl/ecc_hsiao_pkg.sv rtl/secded_decoder.sv" ;;
    wrap) echo "rtl/ecc_hsiao_pkg.sv rtl/secded_encoder.sv rtl/secded_decoder.sv rtl/ecc_ram.sv rtl/axil_slave.sv rtl/ecc_axil_ctrl.sv" ;;
  esac
}

TARGET="all"
for arg in "$@"; do
  case "$arg" in
    -*) echo "ERROR: unknown option $arg" >&2; exit 1 ;;
    *)  TARGET="$arg" ;;
  esac
done

if [[ "$TARGET" != "all" && -z "$(target_top "$TARGET")" ]]; then
  echo "ERROR: unknown target '$TARGET' (valid: $TARGETS all)" >&2
  exit 1
fi

if [[ ! -f "$VIVADO_HOME/bin/vivado.bat" ]]; then
  echo "ERROR: Vivado not found at $VIVADO_HOME" >&2
  exit 1
fi
export PATH="$VIVADO_HOME/bin:$PATH"

echo "== regenerating generated sources from the golden model =="
python "$REPO/model/gen_rtl.py"

SHORT="$(cygpath -u "$(cygpath -w -s "$REPO")")"
if [[ "$SHORT" == *" "* || "$SHORT" == *"("* ]]; then
  echo "ERROR: could not get a short path free of spaces/parentheses for $REPO" >&2
  echo "       8.3 name creation is probably disabled on this volume." >&2
  exit 1
fi
TCL="$SHORT/sim/synth/synth.tcl"

run_one() {
  local tgt="$1"
  local top; top="$(target_top "$tgt")"
  local mode; mode="$(target_mode "$tgt")"
  local period; period="$(target_period "$tgt")"
  local simdir

  if [[ -n "${SYNTH_WORK:-}" ]]; then
    simdir="$SYNTH_WORK/$tgt"
  elif [[ -n "${LOCALAPPDATA:-}" ]]; then
    simdir="$(cygpath -u "$LOCALAPPDATA")/Temp/ecc_synth/$tgt"
  else
    simdir="/c/tmp/ecc_synth/$tgt"
  fi
  if [[ "$simdir" == *" "* || "$simdir" == *"("* ]]; then
    echo "ERROR: build directory contains a space or parenthesis: $simdir" >&2
    return 1
  fi

  rm -rf "$simdir"; mkdir -p "$simdir"

  local srcs=()
  local s
  for s in $(target_sources "$tgt"); do srcs+=("$SHORT/$s"); done

  echo
  echo "######################################################################"
  echo "# target : $tgt   (top: $top, mode: $mode, part: $PART, period: $period ns)"
  echo "# build  : $simdir"
  echo "######################################################################"

  cd "$simdir"
  vivado -mode batch -nojournal -nolog -notrace \
         -source "$TCL" -tclargs "$PART" "$top" "$period" "$mode" "${srcs[@]}" \
         2>&1 | tee vivado.log | grep -iE "ERROR|CRITICAL|synth_design|place_design|route_design|synth.tcl:" || true

  mkdir -p "$REPO/docs/results/synth"
  for r in util.rpt timing.rpt logiclevels.rpt; do
    [[ -f "$r" ]] && cp "$r" "$REPO/docs/results/synth/${tgt}_${r}"
  done

  echo
  echo "---- $tgt key numbers --------------------------------------------------"
  if [[ -f util.rpt ]]; then
    grep -iE "Slice LUTs|CLB LUTs|LUT as Logic|Slice Registers|CLB Registers|Register as Flip Flop|Block RAM Tile|RAMB36|RAMB18|F7 Muxes|F8 Muxes" util.rpt \
      | grep -vE "^\s*$" | head -20 || true
  fi
  if [[ -f timing.rpt ]]; then
    if [[ "$mode" == "comb" ]]; then
      grep -iE "Data Path Delay|Logic Levels" timing.rpt | head -4 || true
    else
      grep -iE "WNS|Design Timing Summary|^\s*-?[0-9]+\.[0-9]+\s" timing.rpt | head -6 || true
    fi
  fi
  echo "------------------------------------------------------------------------"
}

if [[ "$TARGET" == "all" ]]; then
  for t in $TARGETS; do run_one "$t"; done
  echo
  echo "==> synthesis sweep complete. Reports in docs/results/synth/"
else
  run_one "$TARGET"
fi
