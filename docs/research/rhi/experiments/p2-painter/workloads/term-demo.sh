#!/usr/bin/env bash
# The terminal workload's "shell": a fixed screen of colour, attributes,
# box drawing, CJK and emoji, then it waits to be captured.
printf '\e[2J\e[H'
printf '\e[1;38;5;81msparkles terminal workload\e[0m  \e[3mitalic\e[0m \e[4munderline\e[0m \e[9mstrike\e[0m\n'
for i in $(seq 0 15); do printf '\e[48;5;%dm  ' "$i"; done; printf '\e[0m\n'
for i in $(seq 16 6 231); do printf '\e[48;5;%dm ' "$i"; done; printf '\e[0m\n'
printf '┌──────────────┬──────────┐\n│ box drawing  │ ░▒▓█ ▁▂▃ │\n└──────────────┴──────────┘\n'
printf '日本語のテキスト  한국어  中文  emoji: 🎨🚀✨  ⚡ arrows ← → ↑ ↓\n'
printf '\e[38;2;255;128;0mtruecolor orange\e[0m \e[38;2;0;200;255mcyan\e[0m \e[7m reverse \e[0m\n'
for i in $(seq 1 12); do printf '\e[38;5;%dmline %02d: the quick brown fox jumps over the lazy dog 0123456789\e[0m\n' $((i + 160)) "$i"; done
printf '$ '
sleep 600
