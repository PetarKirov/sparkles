# Coded content

Written by the reference tools (gzip 1.15, brotli 1.2.0, zstd 1.5.7), so that
the decoders are not checked against themselves. `text` is 1000 lines
`line N of the content`, `zeros` are 20 MiB of zero bytes.

| File             | Command                         |
| ---------------- | ------------------------------- |
| `text.gzip`      | `gzip -9n`                      |
| `text.br`        | `brotli -q 11 -w 16`            |
| `text.zstd`      | `zstd -19 --check`              |
| `zeros.gzip`     | `gzip -9n`                      |
| `zeros.br`       | `brotli -q 9 -w 24`             |
| `zeros.zstd`     | `zstd -19 --long=23`            |
| `zeros-w25.br`   | `brotli -q 9 --large_window=25` |
| `zeros-w24.zstd` | `zstd -19 --long=24`            |
