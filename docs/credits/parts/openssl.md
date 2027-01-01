### OpenSSL

| Field          | Value                                                                                                             |
| -------------- | ----------------------------------------------------------------------------------------------------------------- |
| Version source | nixpkgs `openssl`                                                                                                 |
| Licence        | `Apache-2.0`                                                                                                      |
| Home           | https://github.com/openssl/openssl                                                                                |
| Ships as       | `-lopenssl` on Linux and macOS; `-llibssl` and `-llibcrypto` on Windows; `libssl.a` and `libcrypto.a` in the APKs |

The `openssl` pkg-config entry links libssl and libcrypto for the Rex client
through `sparkles:tls`. On Android `libterminal.so` contains both, built from
the same source.

::: details Licence text

```text
<!-- @include: ../licenses/openssl/LICENSE.txt -->
```

:::
