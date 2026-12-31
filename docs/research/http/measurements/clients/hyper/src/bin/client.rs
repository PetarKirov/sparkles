//! hyper-util's pooled "legacy" client on a current-thread tokio runtime:
//! `<concurrency>` tasks in a closed loop.
//!
//! usage: client <url> <requests> <concurrency> <warmup> <h1|h2>
use std::{cell::RefCell, rc::Rc, sync::Arc, time::Instant};

use bytes::Bytes;
use http_body_util::{BodyExt, Empty};
use hyper::Uri;
use hyper_util::{
    client::legacy::{Client, connect::HttpConnector},
    rt::{TokioExecutor, TokioTimer},
};
use rustls::{
    DigitallySignedStruct, SignatureScheme,
    client::danger::{HandshakeSignatureValid, ServerCertVerified, ServerCertVerifier},
    pki_types::{CertificateDer, ServerName, UnixTime},
};

/// Accepts every certificate: the handshake is outside the measured window.
#[derive(Debug)]
struct NoVerify;

impl ServerCertVerifier for NoVerify {
    fn verify_server_cert(
        &self,
        _: &CertificateDer<'_>,
        _: &[CertificateDer<'_>],
        _: &ServerName<'_>,
        _: &[u8],
        _: UnixTime,
    ) -> Result<ServerCertVerified, rustls::Error> {
        Ok(ServerCertVerified::assertion())
    }
    fn verify_tls12_signature(
        &self,
        _: &[u8],
        _: &CertificateDer<'_>,
        _: &DigitallySignedStruct,
    ) -> Result<HandshakeSignatureValid, rustls::Error> {
        Ok(HandshakeSignatureValid::assertion())
    }
    fn verify_tls13_signature(
        &self,
        _: &[u8],
        _: &CertificateDer<'_>,
        _: &DigitallySignedStruct,
    ) -> Result<HandshakeSignatureValid, rustls::Error> {
        Ok(HandshakeSignatureValid::assertion())
    }
    fn supported_verify_schemes(&self) -> Vec<SignatureScheme> {
        rustls::crypto::ring::default_provider()
            .signature_verification_algorithms
            .supported_schemes()
    }
}

#[derive(Default)]
struct Totals {
    next: usize,
    bytes: usize,
    errors: usize,
    latency: Vec<f64>,
}

fn usage() -> libc::rusage {
    let mut usage = unsafe { std::mem::zeroed() };
    unsafe { libc::getrusage(libc::RUSAGE_SELF, &mut usage) };
    usage
}

fn micros(t: libc::timeval) -> i64 {
    t.tv_sec * 1_000_000 + t.tv_usec
}

#[tokio::main(flavor = "current_thread")]
async fn main() {
    let args: Vec<String> = std::env::args().collect();
    let uri: Uri = args[1].parse().unwrap();
    let number = |i: usize| args[i].parse::<usize>().unwrap();
    let (requests, concurrency, warmup) = (number(2), number(3), number(4));
    let h2 = args[5] == "h2";

    let mut tls = rustls::ClientConfig::builder_with_provider(Arc::new(
        rustls::crypto::ring::default_provider(),
    ))
    .with_safe_default_protocol_versions()
    .unwrap()
    .dangerous()
    .with_custom_certificate_verifier(Arc::new(NoVerify))
    .with_no_client_auth();
    tls.alpn_protocols = Vec::new();
    let mut tcp = HttpConnector::new();
    tcp.set_nodelay(true);
    tcp.enforce_http(false);
    let builder = hyper_rustls::HttpsConnectorBuilder::new()
        .with_tls_config(tls)
        .https_or_http();
    let connector = if h2 {
        builder.enable_http2().wrap_connector(tcp)
    } else {
        builder.enable_http1().wrap_connector(tcp)
    };
    let client: Client<_, Empty<Bytes>> = Client::builder(TokioExecutor::new())
        .pool_timer(TokioTimer::new())
        .http2_only(h2)
        .build(connector);

    let local = tokio::task::LocalSet::new();
    let run = async |count: usize, measured: bool| {
        let totals = Rc::new(RefCell::new(Totals {
            latency: vec![0.0; if measured { count } else { 0 }],
            ..Totals::default()
        }));
        let tasks: Vec<_> = (0..concurrency)
            .map(|_| {
                let (client, uri, totals) = (client.clone(), uri.clone(), totals.clone());
                tokio::task::spawn_local(async move {
                    loop {
                        let i = totals.borrow().next;
                        if i >= count {
                            return;
                        }
                        totals.borrow_mut().next += 1;
                        let start = Instant::now();
                        let mut bytes = 0;
                        let ok = match client.get(uri.clone()).await {
                            Ok(mut response) => {
                                let mut ok = response.status() == 200;
                                while let Some(frame) = response.frame().await {
                                    match frame {
                                        Ok(f) => bytes += f.data_ref().map_or(0, |d| d.len()),
                                        Err(_) => ok = false,
                                    }
                                }
                                ok
                            }
                            Err(_) => false,
                        };
                        let mut t = totals.borrow_mut();
                        t.bytes += bytes;
                        t.errors += usize::from(!ok);
                        if measured {
                            t.latency[i] = start.elapsed().as_nanos() as f64 / 1e3;
                        }
                    }
                })
            })
            .collect();
        for task in tasks {
            task.await.unwrap();
        }
        totals.take()
    };

    local
        .run_until(async move {
            run(warmup, false).await;
            let before = usage();
            let start = Instant::now();
            let mut totals = run(requests, true).await;
            let wall = start.elapsed().as_micros();
            let after = usage();
            totals.latency.sort_by(f64::total_cmp);
            println!(
                "{{\"requests\":{requests},\"errors\":{},\"bytes\":{},\"wall_us\":{wall},\
                \"p50_us\":{:.1},\"p99_us\":{:.1},\"user_us\":{},\"sys_us\":{},\"rss_kb\":{}}}",
                totals.errors,
                totals.bytes,
                totals.latency[requests / 2],
                totals.latency[requests * 99 / 100],
                micros(after.ru_utime) - micros(before.ru_utime),
                micros(after.ru_stime) - micros(before.ru_stime),
                after.ru_maxrss,
            );
        })
        .await;
}
