#!/usr/bin/env bash
# Sample the runner's CPU and memory once a second for the rest of the job
# (pipeline CIP20), so the report can say how busy each step kept the runner.
#
#   ci/sampler.sh start FILE    begin appending samples to FILE, in the background
#   ci/sampler.sh stop          end the sampler
#
# Shell, not D: it starts before Nix is installed, so before any `ci` exists.
# The loop uses shell builtins for everything but `sleep`, so it costs a few
# milliseconds a second.
#
# Linux lines:  <epoch> cpu <user> <nice> <system> <idle> <iowait> <irq> <softirq> <steal>
#               mem <total kB> <available kB> psi <cpu> <memory> <io>   (avg10, or -)
# macOS lines:  <epoch> mac <user %> <system %> <idle %> mem <used MB> <unused MB>
set -euo pipefail

pidfile=${RUNNER_TEMP:-/tmp}/sparkles-sampler.pid

case "${1:-}" in
  start)
    file=${2:?usage: sampler.sh start FILE}
    case "$(uname -s)" in
      Linux)
        printf '# sampler runner=%s os=linux cores=%s\n' "${RUNNER_NAME:-}" "$(nproc)" > "$file"
        (
          psi() {
            local line=-
            [ -r "$1" ] && read -r _ line _ < "$1" && line=${line#avg10=}
            printf '%s' "$line"
          }
          while :; do
            read -r _ u n s i w q sq st _ < /proc/stat
            mt=0 ma=0
            while read -r k v _; do
              case $k in
                MemTotal:) mt=$v ;;
                MemAvailable:) ma=$v; break ;;
              esac
            done < /proc/meminfo
            printf '%s cpu %s %s %s %s %s %s %s %s mem %s %s psi %s %s %s\n' \
              "$EPOCHSECONDS" "$u" "$n" "$s" "$i" "$w" "$q" "$sq" "$st" "$mt" "$ma" \
              "$(psi /proc/pressure/cpu)" "$(psi /proc/pressure/memory)" "$(psi /proc/pressure/io)"
            sleep 1
          done
        ) >> "$file" 2>/dev/null &
        ;;
      Darwin)
        printf '# sampler runner=%s os=macos cores=%s\n' "${RUNNER_NAME:-}" "$(sysctl -n hw.ncpu)" > "$file"
        # One `top` for the whole job; it prints a CPU and a PhysMem line a second.
        (
          top -l 0 -s 1 -n 0 | while read -r line; do
            case $line in
              "CPU usage:"*)
                set -- $line
                cpu="$3 $5 $7"
                ;;
              "PhysMem:"*)
                set -- $line
                printf '%s mac %s mem %s %s\n' "$(date +%s)" "${cpu//%/}" "${2%M}" "${8%M}"
                ;;
            esac
          done
        ) >> "$file" 2>/dev/null &
        ;;
      *)
        echo "sampler: no sampler for $(uname -s)"
        exit 0
        ;;
    esac
    echo $! > "$pidfile"
    ;;
  stop)
    [ -f "$pidfile" ] && kill "$(cat "$pidfile")" 2>/dev/null || true
    ;;
  *)
    echo "usage: sampler.sh start FILE | stop" >&2
    exit 2
    ;;
esac
