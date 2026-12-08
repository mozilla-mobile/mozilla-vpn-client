/* This Source Code Form is subject to the terms of the Mozilla Public
 * License, v. 2.0. If a copy of the MPL was not distributed with this
 * file, You can obtain one at http://mozilla.org/MPL/2.0/. */

use std::io;
use std::net;
use std::time::Duration;

use base64::Engine;

use boringtun::noise::{Tunn, TunnResult};
use rand::prelude::*;

use tokio::io::Interest;
use tokio::sync::{mpsc, watch};
use tokio::time::{interval, sleep, Instant};
use tokio::net::UdpSocket;

pub const WG_TRANSACTION_TIMEOUT: Duration = Duration::from_secs(5);
pub const WG_HANDSHAKE_MAX_SIZE: usize = 148;
pub const WG_TUNNEL_OVERHEAD: usize = 32;
pub const WG_TUNNEL_MTU: usize = 1280;

pub struct WgTunnelConfig {
    pub private_key: [u8; 32],
    pub public_key: [u8; 32],
}

pub struct WgSocketTuple {
    pub local_addr: net::IpAddr,
    pub local_port: u16,
    pub remote_addr: net::IpAddr,
    pub remote_port: u16,
    pub proto: u8,
}

pub(self) struct WgTunnelWorker {
    sock: UdpSocket,
    tunn: Tunn,
    handshake: watch::Sender<Option<Instant>>,
    txqueue: mpsc::Receiver<Vec<u8>>,
}

pub struct WgTunnel {
    thread: tokio::task::JoinHandle<io::Result<()>>,
    handshake: watch::Receiver<Option<Instant>>,
    tx: mpsc::Sender<Vec<u8>>,
}

impl WgTunnel {
    pub fn new(sock: net::UdpSocket, config: &WgTunnelConfig) -> io::Result<Self> {
        let (txpkt, rxpkt) = mpsc::channel(32);
        let (txhs, rxhs) = watch::channel(None);
        sock.set_nonblocking(true)?;

        let mut worker = WgTunnelWorker{
            sock: tokio::net::UdpSocket::from_std(sock)?,
            tunn: Tunn::new(
                config.private_key.into(),
                config.public_key.into(),
                None,
                None,
                rand::rng().next_u32() % (1u32 << 24),
                None,
            ),
            handshake: txhs,
            txqueue: rxpkt,
        };

        Ok(Self {
            thread: tokio::spawn( async move { worker.run().await }),
            handshake: rxhs,
            tx: txpkt,
        })
    }

    pub async fn handshake(&mut self) -> io::Result<()> {
        self.send(&[])?;

        tokio::select! {
            result = self.handshake.changed() => {
                match result {
                    Ok(_) => Ok(()),
                    Err(e) => Err(io::Error::other(e)),
                }
            }
            _ = sleep(WG_TRANSACTION_TIMEOUT) => {
                Err(io::Error::new(io::ErrorKind::TimedOut, "timed out waiting for wireguard handshake"))
            }
        }
    }

    pub fn send(&self, packet: &[u8])-> io::Result<()> {
        self.tx.try_send(packet.to_vec()).map_err(|e| io::Error::other(e))
    }

    pub fn channel(&self) -> &mpsc::Sender<Vec<u8>> {
        &self.tx
    }
}

impl WgTunnelWorker{
    async fn wgprocess(&self, result: TunnResult<'_>) -> io::Result<()> {
        match result {
            TunnResult::WriteToNetwork(x) => {
                let encoded = base64::engine::general_purpose::STANDARD.encode(&x);
                eprintln!("sending wireguard: {encoded}");
                match self.sock.send(x).await {
                    Ok(len) => {
                        eprintln!("sent {len}");
                        Ok(())
                    },
                    Err(e) => {
                        eprintln!("err {e}");
                        Err(e)
                    }
                }
            }
            TunnResult::Err(e) => Err(io::Error::other(format!("{:#?}", e))),
            _ => Ok(()),
        }
    }

    async fn wgtimers(&mut self) -> io::Result<()> {
        let mut buffer = [0u8; WG_HANDSHAKE_MAX_SIZE];
        let result = self.tunn.update_timers(&mut buffer);
        self.wgprocess(result).await
    }

    async fn txprocess(&mut self, plaintext: Vec<u8>) -> io::Result<()> {
        // If we got an empty buffer - send a renegotiation.
        if plaintext.is_empty() {
            eprintln!("Starting wireguard handshake");
            let mut buffer = [0u8; WG_HANDSHAKE_MAX_SIZE];
            let result = self.tunn.format_handshake_initiation(&mut buffer, true);
            return self.wgprocess(result).await
        }

        let mut ciphertext = Vec::new();
        ciphertext.resize(plaintext.len() + WG_TUNNEL_OVERHEAD, 0u8);
        let result = self.tunn.encapsulate(plaintext.as_slice(), ciphertext.as_mut_slice());
        self.wgprocess(result).await
    }

    async fn rxprocess(&mut self) -> io::Result<()> {
        let mut input = [0u8; WG_TUNNEL_MTU + WG_TUNNEL_OVERHEAD];
        let mut output = [0u8; WG_TUNNEL_MTU];
        loop {
            match self.sock.try_recv(&mut input) {
                Ok(len) => {
                    let result = self.tunn.decapsulate(None, &input[0..len], &mut output);

                    // Let processes know when the handshake time changes.
                    if !input.is_empty() && input[0] == 2u8 {
                        if let Some(t) = self.tunn.time_since_last_handshake() {
                            if t < Duration::from_secs(5) {
                                self.handshake.send_replace(Some(Instant::now()));
                            }
                        }
                    }

                    self.wgprocess(result).await?
                },
                Err(e) => match e.kind() {
                    io::ErrorKind::WouldBlock => return Ok(()),
                    _ => return Err(e),
                },
            };
        };
    }

    async fn run(&mut self) -> io::Result<()> {
        let mut interval = interval(Duration::from_millis(100));

        loop {
            tokio::select! {
                Some(buf) = self.txqueue.recv() => {
                    self.txprocess(buf).await?
                }
                Ok(_) = self.sock.ready(Interest::READABLE) => {
                    self.rxprocess().await?
                }
                _ = interval.tick() => {
                    self.wgtimers().await?
                }
            }
        }
    }
}
