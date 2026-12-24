/* This Source Code Form is subject to the terms of the Mozilla Public
 * License, v. 2.0. If a copy of the MPL was not distributed with this
 * file, You can obtain one at http://mozilla.org/MPL/2.0/. */

use std::io;
use std::net::SocketAddr;
use std::sync::atomic::{AtomicBool, Ordering};
use std::sync::{Arc, Mutex};
use std::time::Duration;

use shadowsocks::config::{ServerConfig, ServerType};
use shadowsocks::context::Context;
use shadowsocks::crypto::CipherKind;
use shadowsocks::net::{AddrFamily, ConnectOpts};
use shadowsocks::relay::udprelay::proxy_socket::UdpSocketType;
use shadowsocks::relay::Address;
use shadowsocks::ProxySocket;

use tokio::net::UdpSocket;
use tokio::runtime::Runtime;

use crate::obfuscator::{Config, Obfuscator};

const SHUTDOWN_POLL: Duration = Duration::from_millis(200);
const MAX_PACKET: usize = 65535;
// Password and port set following Mullvad specification
const PASSWORD: &str = "mullvad";
const WG_PORT: u16 = 51820;

type Proxy = ProxySocket<shadowsocks::net::UdpSocket>;
type WgAddr = Arc<Mutex<Option<SocketAddr>>>;

pub struct ShadowsocksObfuscator {
    runtime: Option<Runtime>,
    local: Option<Arc<UdpSocket>>,
    proxy: Option<Arc<Proxy>>,
    server: SocketAddr,
    forward: Address,
    local_port: u16,
    socket_v4: i32,
    socket_v6: i32,
}

impl ShadowsocksObfuscator {
    pub fn new(cfg: &Config) -> io::Result<Self> {
        let server = cfg.server_addr();
        let forward = forward_addr(server);

        let runtime = tokio::runtime::Builder::new_current_thread()
            .enable_all()
            .build()?;

        // Cipher set following Mullvad specification
        let svr_cfg = ServerConfig::new(server, PASSWORD, CipherKind::AES_256_GCM)
            .map_err(|e| io::Error::new(io::ErrorKind::InvalidInput, e.to_string()))?;

        let mut opts = ConnectOpts::default();
        #[cfg(target_os = "linux")]
        {
            opts.fwmark = cfg.fwmark;
        }

        let listen_port = cfg.listen_port;
        let (local, proxy) = runtime.block_on(async {
            let local = UdpSocket::bind(("127.0.0.1", listen_port)).await?;
            let context = Context::new_shared(ServerType::Local);
            let socket = shadowsocks::net::UdpSocket::connect_any_with_opts(
                AddrFamily::from(&server),
                &opts,
            )
            .await?;
            let proxy = ProxySocket::from_socket(UdpSocketType::Client, context, &svr_cfg, socket);
            io::Result::Ok((local, proxy))
        })?;

        let local_port = local.local_addr()?.port();
        let fd = socket_fd(&proxy);
        let (socket_v4, socket_v6) = match server {
            SocketAddr::V4(_) => (fd, -1),
            SocketAddr::V6(_) => (-1, fd),
        };

        Ok(Self {
            runtime: Some(runtime),
            local: Some(Arc::new(local)),
            proxy: Some(Arc::new(proxy)),
            server,
            forward,
            local_port,
            socket_v4,
            socket_v6,
        })
    }
}

impl Obfuscator for ShadowsocksObfuscator {
    fn local_port(&self) -> u16 {
        self.local_port
    }
    fn socket_v4(&self) -> i32 {
        self.socket_v4
    }
    fn socket_v6(&self) -> i32 {
        self.socket_v6
    }

    fn run(&mut self, shutdown: Arc<AtomicBool>) {
        let Some(runtime) = self.runtime.take() else {
            return;
        };
        let Some(local) = self.local.take() else {
            return;
        };
        let Some(proxy) = self.proxy.take() else {
            return;
        };
        let forward = self.forward.clone();
        let server = self.server;

        runtime.block_on(async move {
            let wg_addr: WgAddr = Arc::new(Mutex::new(None));

            let outbound = tokio::spawn(outbound(
                Arc::clone(&local),
                Arc::clone(&proxy),
                Arc::clone(&wg_addr),
                server,
                forward,
            ));
            let inbound = tokio::spawn(inbound(local, proxy, wg_addr, server));

            let mut ticker = tokio::time::interval(SHUTDOWN_POLL);
            loop {
                ticker.tick().await;
                if shutdown.load(Ordering::Acquire) {
                    break;
                }
            }
            outbound.abort();
            inbound.abort();
            let _ = outbound.await;
            let _ = inbound.await;
        });
    }
}

async fn outbound(
    local: Arc<UdpSocket>,
    proxy: Arc<Proxy>,
    wg_addr: WgAddr,
    server: SocketAddr,
    forward: Address,
) {
    let mut buf = [0u8; MAX_PACKET];
    loop {
        let Ok((n, from)) = local.recv_from(&mut buf).await else {
            continue;
        };
        *wg_addr.lock().unwrap() = Some(from);
        let _ = proxy.send_to(server, &forward, &buf[..n]).await;
    }
}

async fn inbound(local: Arc<UdpSocket>, proxy: Arc<Proxy>, wg_addr: WgAddr, server: SocketAddr) {
    let mut buf = [0u8; MAX_PACKET];
    loop {
        let Ok((n, src, _, _)) = proxy.recv_from(&mut buf).await else {
            continue;
        };
        if src != server {
            continue;
        }
        let dest = *wg_addr.lock().unwrap();
        if let Some(dest) = dest {
            let _ = local.send_to(&buf[..n], dest).await;
        }
    }
}

/// Fixed forward address the relay expects: 127.0.0.1:51820 over IPv4,
/// [::1]:51820 over IPv6.
fn forward_addr(server: SocketAddr) -> Address {
    let ip = match server {
        SocketAddr::V4(_) => std::net::Ipv4Addr::LOCALHOST.into(),
        SocketAddr::V6(_) => std::net::Ipv6Addr::LOCALHOST.into(),
    };
    Address::SocketAddress(SocketAddr::new(ip, WG_PORT))
}

#[cfg(unix)]
fn socket_fd(proxy: &Proxy) -> i32 {
    use std::os::unix::io::AsRawFd;
    proxy.as_raw_fd()
}

#[cfg(not(unix))]
fn socket_fd(_proxy: &Proxy) -> i32 {
    -1
}
