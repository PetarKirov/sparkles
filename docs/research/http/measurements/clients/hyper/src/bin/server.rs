//! hyper's HTTP/1.1 + HTTP/2 server on a current-thread tokio runtime.
//!
//! usage: server <http-port> <https-port> <cert.pem> <key.pem>
use std::{convert::Infallible, sync::Arc};

use bytes::Bytes;
use http_body_util::Full;
use hyper::{Request, Response, body::Incoming, service::service_fn};
use hyper_util::{
    rt::{TokioExecutor, TokioIo, TokioTimer},
    server::conn::auto::Builder,
};
use rustls::pki_types::{CertificateDer, PrivateKeyDer, pem::PemObject};
use tokio::{
    io::{AsyncRead, AsyncWrite},
    net::TcpListener,
};
use tokio_rustls::TlsAcceptor;

fn bodies() -> &'static [Bytes; 3] {
    static BODIES: std::sync::OnceLock<[Bytes; 3]> = std::sync::OnceLock::new();
    BODIES.get_or_init(|| {
        [
            Bytes::from_static(b"Hello, World!"),
            Bytes::from(vec![b'x'; 1024]),
            Bytes::from(vec![b'x'; 1 << 20]),
        ]
    })
}

async fn respond(request: Request<Incoming>) -> Result<Response<Full<Bytes>>, Infallible> {
    let body = match request.uri().path() {
        "/13" => &bodies()[0],
        "/1k" => &bodies()[1],
        "/1m" => &bodies()[2],
        _ => return Ok(Response::builder().status(404).body(Full::default()).unwrap()),
    };
    Ok(Response::builder()
        .header("content-type", "text/plain")
        .body(Full::new(body.clone()))
        .unwrap())
}

async fn serve(io: impl AsyncRead + AsyncWrite + Unpin + 'static + Send) {
    let mut builder = Builder::new(TokioExecutor::new());
    builder.http1().timer(TokioTimer::new());
    let _ = builder
        .serve_connection(TokioIo::new(io), service_fn(respond))
        .await;
}

#[tokio::main(flavor = "current_thread")]
async fn main() {
    let args: Vec<String> = std::env::args().collect();
    let cert = CertificateDer::from_pem_file(&args[3]).unwrap();
    let key = PrivateKeyDer::from_pem_file(&args[4]).unwrap();
    let mut config = rustls::ServerConfig::builder_with_provider(Arc::new(
        rustls::crypto::ring::default_provider(),
    ))
    .with_safe_default_protocol_versions()
    .unwrap()
    .with_no_client_auth()
    .with_single_cert(vec![cert], key)
    .unwrap();
    config.alpn_protocols = vec![b"h2".to_vec(), b"http/1.1".to_vec()];
    let acceptor = TlsAcceptor::from(Arc::new(config));

    let plain = TcpListener::bind(format!("127.0.0.1:{}", args[1])).await.unwrap();
    let secure = TcpListener::bind(format!("127.0.0.1:{}", args[2])).await.unwrap();
    loop {
        tokio::select! {
            Ok((stream, _)) = plain.accept() => {
                stream.set_nodelay(true).unwrap();
                tokio::spawn(serve(stream));
            }
            Ok((stream, _)) = secure.accept() => {
                stream.set_nodelay(true).unwrap();
                let acceptor = acceptor.clone();
                tokio::spawn(async move {
                    if let Ok(stream) = acceptor.accept(stream).await {
                        serve(stream).await;
                    }
                });
            }
        }
    }
}
