// Kestrel with a terminal middleware (no routing).
//
// usage: dotnet server.dll <http-port> <https-port> <cert.pem> <key.pem>
using System.Net;
using System.Security.Cryptography.X509Certificates;
using Microsoft.AspNetCore.Server.Kestrel.Core;

var bodies = new Dictionary<string, byte[]>
{
    ["/13"] = "Hello, World!"u8.ToArray(),
    ["/1k"] = Enumerable.Repeat((byte)'x', 1024).ToArray(),
    ["/1m"] = Enumerable.Repeat((byte)'x', 1 << 20).ToArray(),
};

var builder = WebApplication.CreateSlimBuilder();
builder.Logging.ClearProviders();
builder.WebHost.UseKestrelHttpsConfiguration().ConfigureKestrel(kestrel =>
{
    using var pem = X509Certificate2.CreateFromPemFile(args[2], args[3]);
    var certificate = X509CertificateLoader.LoadPkcs12(pem.Export(X509ContentType.Pkcs12), null);
    kestrel.Listen(IPAddress.Loopback, int.Parse(args[0]));
    kestrel.Listen(IPAddress.Loopback, int.Parse(args[1]), listen =>
    {
        listen.Protocols = HttpProtocols.Http1AndHttp2;
        listen.UseHttps(certificate);
    });
});
var app = builder.Build();
app.Run(context =>
{
    var body = bodies[context.Request.Path.Value!];
    context.Response.ContentType = "text/plain";
    context.Response.ContentLength = body.Length;
    return context.Response.Body.WriteAsync(body, 0, body.Length);
});
app.Run();
