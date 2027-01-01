### Windows Crypt32

| Field          | Value                                                                                            |
| -------------- | ------------------------------------------------------------------------------------------------ |
| Version source | operating system `Windows`                                                                       |
| Licence        | `LicenseRef-Windows-System-Library`                                                              |
| Home           | https://learn.microsoft.com/en-us/windows/win32/api/wincrypt/nf-wincrypt-certgetcertificatechain |
| Ships as       | `-lcrypt32` on Windows                                                                           |

On Windows, `sparkles:tls` asks Crypt32 to build and check the server's
certificate chain. Windows supplies this library at runtime.
