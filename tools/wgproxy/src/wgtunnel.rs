/* This Source Code Form is subject to the terms of the Mozilla Public
 * License, v. 2.0. If a copy of the MPL was not distributed with this
 * file, You can obtain one at http://mozilla.org/MPL/2.0/. */

pub use crate::wgsockets::WgSocketTuple;
pub use crate::wgpcap::WgPcapLogger;

use std::collections::HashSet;
use std::io;
use std::io::Write;
use std::net;
use std::time::Duration;

use boringtun::noise::{Tunn, TunnResult};
use rand::prelude::*;

use tokio::io::Interest;
use tokio::sync::{mpsc, watch};
use tokio::time::{interval, sleep, Instant};
use tokio::net::UdpSocket;

use base64::Engine;

pub const WG_TRANSACTION_TIMEOUT: Duration = Duration::from_secs(5);
pub const WG_HANDSHAKE_MAX_SIZE: usize = 148;
pub const WG_TUNNEL_OVERHEAD: usize = 32;
pub const WG_TUNNEL_MTU: usize = 1280;

pub struct WgTunnelConfig {
    pub private_key: [u8; 32],
    pub public_key: [u8; 32],
    pub logger: Option<String>,
}

pub(self) struct WgTunnelWorker {
    sock: UdpSocket,
    tunn: Tunn,
    logger: Option<WgPcapLogger>,
    handshake: watch::Sender<Option<Instant>>,
    setup: mpsc::Receiver<WgSocketTuple>,
    txqueue: mpsc::Receiver<Vec<u8>>,
    sockets: HashSet<WgSocketTuple>,
}

pub struct WgTunnel {
    thread: tokio::task::JoinHandle<io::Result<()>>,
    handshake: watch::Receiver<Option<Instant>>,
    setup: mpsc::Sender<WgSocketTuple>,
    txqueue: mpsc::Sender<Vec<u8>>,
}

impl WgTunnel {
    pub fn new(sock: net::UdpSocket, config: &WgTunnelConfig) -> io::Result<Self> {
        let (txpkt, rxpkt) = mpsc::channel(32);
        let (txsetup, rxsetup) = mpsc::channel(32);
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
            logger: if let Some(ref p) = config.logger { Some(WgPcapLogger::create(p)?) } else { None },
            handshake: txhs,
            setup: rxsetup,
            txqueue: rxpkt,
            sockets: HashSet::new(),
        };

        Ok(Self {
            thread: tokio::spawn( async move { worker.run().await }),
            handshake: rxhs,
            setup: txsetup,
            txqueue: txpkt,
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
        self.txqueue.try_send(packet.to_vec()).map_err(|e| io::Error::other(e))
    }

    pub fn channel(&self) -> &mpsc::Sender<Vec<u8>> {
        &self.txqueue
    }

    pub fn add_socket(&self, tuple: &WgSocketTuple) -> io::Result<()> {
        self.setup.try_send(tuple.clone()).map_err(|e| io::Error::other(e))
    }
}

impl WgTunnelWorker {
    fn pktprocess(&mut self, packet: &[u8]) -> io::Result<()> {
        if let Some(pcap) = self.logger.as_mut() {
            let _ = pcap.write(packet);
        };

        let encoded = base64::engine::general_purpose::STANDARD.encode(packet);
        if let Some(tuple) = WgSocketTuple::from_packet(packet) {
            let result = self.sockets.get(&tuple)
                .ok_or(io::Error::from(io::ErrorKind::NotFound))
                .map(|x| x.recv(packet));

            // Remove the socket if it is no longer connected.
            match result {
                Err(e) => if e.kind() == io::ErrorKind::NotConnected {
                    self.sockets.remove(&tuple);
                },
                _ => (),
            };
        }

        Ok(())
    }

    async fn wgprocess(&mut self, result: TunnResult<'_>) -> io::Result<()> {
        match result {
            TunnResult::WriteToNetwork(pkt) => { self.sock.send(pkt).await.map(|_| ()) },
            TunnResult::WriteToTunnelV4(pkt, _) => { self.pktprocess(pkt) },
            TunnResult::WriteToTunnelV6(pkt, _) => { self.pktprocess(pkt) },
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

        // Log traffic to the pcap file, if present.
        if let Some(pcap) = self.logger.as_mut() {
            let _ = pcap.write(plaintext.as_slice());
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
                Some(tuple) = self.setup.recv() => {
                    if tuple.channel.is_some() {
                        self.sockets.insert(tuple);
                    }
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
