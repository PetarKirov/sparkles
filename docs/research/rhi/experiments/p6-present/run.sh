#!/usr/bin/env bash
# P6: presentation, device loss and join-on-cancel on P1's RHI, with Mesa
# 26.2.5 from the repository's pinned nixpkgs, never the user's session.
#
#   ./run.sh build                  dub build -b run (needs the dev shell's ldc2)
#   ./run.sh x11 [lvp]              Xvfb: the present suite on lavapipe, each
#                                   frame read back from the swapchain, and the
#                                   last one compared with Xvfb's own screen
#   ./run.sh x11-present-loss       Xvfb, lavapipe: a loss between an acquire and
#                                   its present, and the presenter's calls after it
#   ./run.sh wayland <lvp|radv>     Weston: lvp on Weston's X11 backend inside
#                                   Xvfb, radv on headless Weston (GL renderer
#                                   on a render node); screenshot by
#                                   weston-screenshooter
#   ./run.sh wayland-mailbox-repeat Weston-in-Xvfb, lavapipe, 5 runs (P6_MODE= another mode)
#   ./run.sh loss <lvp|radv>        headless: loss as a value, rebuild cost
#   ./run.sh cancel <lvp|radv>      headless: join latency after a cancel
#
# Results go to results/. No step loses a real device: losses are injected.
set -euo pipefail
here=$(cd "$(dirname "$0")" && pwd)
source "$here/../mesa.sh"
icd() { case "$1" in radv) rhi_icd radv ;; *) rhi_icd lvp ;; esac; }
p6=$here/build/p6
out=$here/results
mkdir -p "$out"
cd "$here"

# The swapchain's last frame (--shot) against the compositor's screen.
present_x11() { # name, p6 options...
    local name=$1; shift
    local fb; fb=$(mktemp -d)
    env -u WAYLAND_DISPLAY VK_DRIVER_FILES="$(icd lvp)" xvfb-run -a -s "-screen 0 1024x768x24 -fbdir $fb" \
        bash -c "timeout 120 '$p6' present --backend x11 --shot '$out/$name-readback.png' --hold-ms 1500 $* > '$out/$name.txt' 2>&1 &
            pid=\$!
            for i in \$(seq 300); do grep -q HOLDING '$out/$name.txt' 2>/dev/null && break; sleep 0.1; done
            sleep 0.3; cp '$fb/Xvfb_screen0' '$fb/screen.xwd'
            wait \$pid"
    "$p6" xwd2png "$fb/screen.xwd" "$out/$name-screen.png" >/dev/null
    "$p6" compare "$out/$name-readback.png" "$out/$name-screen.png" | tee -a "$out/$name.txt" || true
    rm -rf "$fb"
}

present_weston() { # driver, name, p6 options...
    local driver=$1 name=$2; shift 2
    local rt; rt=$(mktemp -d); chmod 700 "$rt"
    local cmd="timeout 120 '$p6' present --backend wayland --shot '$out/$name-readback.png' --hold-ms 3000 --hold-redraw $* > '$out/$name.txt' 2>&1 &
        pid=\$!
        for i in \$(seq 300); do grep -q HOLDING '$out/$name.txt' 2>/dev/null && break; sleep 0.1; done
        # Weston-in-Xvfb shows a burst of frames up to ~1.5 s late; wait.
        sleep 2; (cd '$rt' && weston-screenshooter >/dev/null 2>&1)
        wait \$pid"
    if [ "$driver" = radv ]; then
        # Headless Weston renders with GL on a render node; RADV's dmabufs
        # reach it. The user's own session is never touched.
        XDG_RUNTIME_DIR=$rt weston --backend=headless --renderer=gl --width=1024 --height=768 \
            --socket=p6 --idle-time=0 --debug --log="$rt/weston.log" 2>/dev/null &
        local wp=$!
        for i in $(seq 100); do [ -S "$rt/p6" ] && break; sleep 0.05; done
        XDG_RUNTIME_DIR=$rt WAYLAND_DISPLAY=p6 VK_DRIVER_FILES="$(icd radv)" env -u DISPLAY bash -c "$cmd"
        kill $wp; wait $wp 2>/dev/null || true
    else
        # Software Weston (pixman) inside Xvfb, as libs/vulkan-wsi's
        # verify-native-wayland-triangle.sh runs it.
        env -u WAYLAND_DISPLAY VK_DRIVER_FILES="$(icd lvp)" xvfb-run -a -s "-screen 0 1280x800x24" bash -c "
            export XDG_RUNTIME_DIR='$rt'
            weston --backend=x11 --socket=p6 --width=1024 --height=768 --idle-time=0 --debug \
                --log='$rt/weston.log' 2>/dev/null &
            wp=\$!
            for i in \$(seq 100); do [ -S '$rt/p6' ] && break; sleep 0.05; done
            export WAYLAND_DISPLAY=p6
            $cmd
            kill \$wp; wait \$wp 2>/dev/null || true"
    fi
    local shot; shot=$(ls "$rt"/wayland-screenshot-*.png 2>/dev/null | head -1 || true)
    if [ -n "$shot" ]; then
        cp "$shot" "$out/$name-screen.png"
        "$p6" compare "$out/$name-readback.png" "$out/$name-screen.png" | tee -a "$out/$name.txt" || true
    fi
    rm -rf "$rt"
}

case "${1:-}" in
build)
    SPARKLES_DUB_PASSTHROUGH=1 dub build -b run --compiler=ldc2 --skip-registry=all -q ;;
x11)
    present_x11 x11-lvp-unorm --frames 240
    present_x11 x11-lvp-srgb --frames 240 --format srgb
    present_x11 x11-lvp-resize --frames 300 --resize-every 30
    present_x11 x11-lvp-resize-driver --frames 300 --resize-every 30 --driver-resize
    present_x11 x11-lvp-zero-loss --frames 300 --zero-at 100 --lose-at 200
    present_x11 x11-lvp-present-loss --frames 120 --lose-at 60 --lose-in present
    tail -n +1 "$out"/x11-lvp-*.txt ;;
x11-present-loss)
    present_x11 x11-lvp-present-loss --frames 120 --lose-at 60 --lose-in present
    cat "$out"/x11-lvp-present-loss.txt ;;
wayland)
    d=${2:?lvp or radv}
    present_weston "$d" "wayland-$d-mailbox" --frames 240 --mode mailbox --pace wait
    present_weston "$d" "wayland-$d-resize-loss" --frames 300 --mode mailbox --resize-every 60 --zero-at 100 \
        --lose-at 200 --pace wait
    # FIFO stalls on these Westons after about ten presents (see the README):
    # a bounded acquire shows it without hanging the run.
    present_weston "$d" "wayland-$d-fifo" --frames 60 --acquire-timeout-ms 50 || true
    tail -n +1 "$out"/wayland-"$d"-*.txt ;;
wayland-mailbox-repeat)
    # How often the screen freezes on Weston-in-Xvfb with lavapipe.
    for i in 1 2 3 4 5; do
        present_weston lvp "repeat-$i" --frames 240 --mode "${P6_MODE:-mailbox}"
        grep -h "frame callbacks\|^frames" "$out/repeat-$i.txt"
        rm -f "$out"/repeat-"$i"*
    done ;;
loss)
    VK_DRIVER_FILES="$(icd "${2:?lvp or radv}")" "$p6" loss | tee "$out/loss-$2.txt" ;;
cancel)
    VK_DRIVER_FILES="$(icd "${2:?lvp or radv}")" "$p6" cancel --trials 30 --ms 50 --out "$out/cancel-$2.tsv" \
        | tee "$out/cancel-$2.txt" ;;
*) sed -n '2,19p' "$0"; exit 2 ;;
esac
