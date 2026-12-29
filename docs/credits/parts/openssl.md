### OpenSSL

| Field          | Value                         |
| -------------- | ----------------------------- |
| Version source | nixpkgs `openssl`             |
| Licence        | `Apache-2.0`                  |
| Home           | https://www.openssl.org       |
| Ships as       | `-lssl` `-lcrypto` on desktop |

Linked by `sparkles:rex`'s desktop TLS transport for certificate and hostname
verification. Android uses the framework's TLS stack and ships no OpenSSL.

::: details Licence text

```text
<!-- @include: ../licenses/openssl/LICENSE.txt -->
```

:::
