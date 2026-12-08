/* This Source Code Form is subject to the terms of the Mozilla Public
 * License, v. 2.0. If a copy of the MPL was not distributed with this
 * file, You can obtain one at http://mozilla.org/MPL/2.0/. */

use std::io;
use std::net::UdpSocket;
use std::time::{Duration, Instant};

use boringtun::noise::{Tunn, TunnResult};
use rand::prelude::*;

pub const WG_TRANSACTION_TIMEOUT: Duration = Duration::from_secs(5);
pub const WG_HANDSHAKE_MAX_SIZE: usize = 148;
pub const WG_TUNNEL_OVERHEAD: usize = 32;
pub const WG_TUNNEL_MTU: usize = 1280;

pub struct WgTunnelConfig {
    pub private_key: [u8; 32],
    pub public_key: [u8; 32],
}

pub struct WgTunnel {
    sock: UdpSocket,
    tunn: Tunn,
}

impl WgTunnel {
    pub fn new(sock: UdpSocket, config: &WgTunnelConfig) -> Self {
        Self {
            sock: sock,
            tunn: Tunn::new(
                config.private_key.into(),
                config.public_key.into(),
                None,
                None,
                rand::rng().next_u32() % (1u32 << 24),
                None,
            ),
        }
    }

    fn do_handshake_result(&self, result: TunnResult) -> io::Result<()> {
        match result {
            TunnResult::WriteToNetwork(x) => self.sock.send(x).map(|_| ()),
            TunnResult::Err(e) => Err(io::Error::other(format!("{:#?}", e))),
            _ => Ok(()),
        }
    }

    fn do_tunnel_dequeue(&mut self) -> io::Result<()> {
        loop {
            let mut dequeued = [0u8; WG_TUNNEL_MTU];
            match self.tunn.decapsulate(None, &[], &mut dequeued) {
                TunnResult::Done => return Ok(()),
                result => self.do_handshake_result(result)?,
            };
        };
    }

    pub fn handshake(&mut self) -> io::Result<()> {
        let timeout = Instant::now() + WG_TRANSACTION_TIMEOUT;

        eprintln!("Starting wireguard handshake");
        let mut buffer = [0u8; WG_HANDSHAKE_MAX_SIZE];
        let result = self.tunn.format_handshake_initiation(&mut buffer, true);
        self.do_handshake_result(result)?;

        self.sock.set_read_timeout(Some(Duration::from_millis(100)))?;
        while self.tunn.time_since_last_handshake().is_none() {
            if timeout < Instant::now() {
                return Err(io::Error::new(io::ErrorKind::TimedOut, "timed out waiting for wireguard handshake"));
            }

            // Drain queued packets.
            self.do_tunnel_dequeue()?;

            // Wait for more packets.
            let mut input = [0u8; WG_TUNNEL_MTU + WG_TUNNEL_OVERHEAD];
            let mut output = [0u8; WG_TUNNEL_MTU];
            let result = match self.sock.recv(&mut input) {
                Ok(len) => self.tunn.decapsulate(None, &input[0..len], &mut output),
                Err(e) => match e.kind() {
                    io::ErrorKind::WouldBlock => self.tunn.update_timers(&mut output),
                    _ => return Err(e),
                },
            };
            self.do_handshake_result(result)?;
        }

        Ok(())
    }

    pub fn send(&mut self, packet: &[u8]) -> io::Result<()> {
        let mut ciphertext = Vec::new();
        ciphertext.resize(packet.len() + WG_TUNNEL_OVERHEAD, 0u8);
        let result = self.tunn.encapsulate(&packet, ciphertext.as_mut_slice());
        self.do_handshake_result(result)
    }
}
