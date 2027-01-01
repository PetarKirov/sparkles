### Windows libraries under OpenSSL

| Field          | Value                                                                                |
| -------------- | ------------------------------------------------------------------------------------ |
| Version source | operating system `Windows`                                                           |
| Licence        | `LicenseRef-Windows-System-Library`                                                  |
| Home           | https://learn.microsoft.com/en-us/windows/win32/winsock/windows-sockets-start-page-2 |
| Ships as       | `-lws2_32`, `-ladvapi32`, `-luser32` on Windows                                      |

The static OpenSSL of `sparkles:tls` uses Windows sockets, the event log and the
window station. Windows supplies these libraries at runtime.
