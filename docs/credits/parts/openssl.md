### OpenSSL

| Field          | Value                                                                   |
| -------------- | ----------------------------------------------------------------------- |
| Version source | nixpkgs `openssl`                                                       |
| Licence        | `Apache-2.0`                                                            |
| Home           | https://github.com/openssl/openssl                                      |
| Ships as       | `-lopenssl` on Linux and macOS; `-llibssl` and `-llibcrypto` on Windows |

The `openssl` pkg-config entry links libssl and libcrypto for the desktop Rex
client through `sparkles:tls`. Android uses the framework TLS stack and ships
no OpenSSL.

::: details Licence text

```text
<!-- @include: ../licenses/openssl/LICENSE.txt -->
```

:::
