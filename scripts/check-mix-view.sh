#!/bin/bash
# The mix view: the engine data behind the scrubber's blend clock and the mix
# popup — the running blend's reading, a planned pair's layout and faders, and
# the three-band region waveform.
#
# The Rust half is unit tests: the blend reading at speed and stretch, pause
# and swap, the fader points against the renderer's real gains, the waveform
# on synthetic tones, and the geometry for cue+stretch and LoopMix plans. The
# Swift half compiles the fixed model the view is built from and drives it
# through the shapes the UI takes.
set -uo pipefail

here="$(cd "$(dirname "$0")" && pwd)"
repo="$(cd "$here/.." && pwd)"
cd "$repo/native-core" || exit 2

status=0

run_test() {
  local name="$1"
  local out
  if out="$(cargo test --lib "$name" 2>&1)"; then
    echo "ok   $name"
  else
    echo "$out" | tail -25
    echo "FAIL $name"
    status=1
  fi
}

run_test mixer::tests::mixview::mix_state_reads_progress_and_wall_beat_at_speed_and_stretch
run_test mixer::tests::mixview::mix_state_pause_keeps_the_blend_running_but_not_playing
run_test mixer::tests::mixview::mix_state_swap_and_arming_return_none
run_test mixer::tests::mixview::fader_points_equal_the_renderers_gains
run_test mixer::tests::mixview::waveform_separates_low_mid_and_high_tones
run_test mixer::tests::mixview::geometry_for_a_plan_with_cue_and_stretch
run_test mixer::tests::mixview::geometry_for_a_loopmix_plan
run_test mixer::tests::mixview::beat_lines_anchor_on_the_analysers_downbeats
run_test mixer::tests::mixview::loopmix_faders_sample_the_clock_envelopes
run_test mixer::tests::mixview::assemble_mix_state_reads_nothing_when_inactive
run_test analyzer::plan::cache::beat_grid_tests

# The fixed Swift model the view is assembled from. Temp files stay under
# AppleApp/build/tools/tmp so a restart cannot empty them mid-run.
tools="$repo/AppleApp/build/tools"
scratch="$tools/tmp/mix-view-verify"
rm -rf "$scratch"
mkdir -p "$scratch"
trap 'rm -rf "$scratch"' EXIT
if xcrun swiftc -module-cache-path "$tools/mc" \
  -o "$scratch/mix-view-verify" \
  "$repo/AppleApp/Sources/PlaybackSession/MixTransitionModel.swift" \
  "$here/mix-view-verify/main.swift" 2>"$scratch/build.log"; then
  "$scratch/mix-view-verify" || status=1
else
  cat "$scratch/build.log"
  echo "FAIL the mix view model does not compile standalone"
  status=1
fi

exit "$status"
