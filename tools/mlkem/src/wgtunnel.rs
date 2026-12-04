/* This Source Code Form is subject to the terms of the Mozilla Public
 * License, v. 2.0. If a copy of the MPL was not distributed with this
 * file, You can obtain one at http://mozilla.org/MPL/2.0/. */

use std::io;
use std::net::UdpSocket;
use std::time::Duration;

use boringtun::noise::{Tunn, TunnResult};

pub struct WgTunnel {
    sock: UdpSocket,
    tunn: Tunn,
}

impl WgTunnel {
    pub fn new(sock: UdpSocket, private_key: [u8; 32], public_key: [u8; 32]) -> Self {
        Self {
            sock: sock,
            tunn: Tunn::new(
                private_key.into(),
                public_key.into(),
                None,
                None,
                1234,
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
            let mut dequeued = [0u8; 1280];
            match self.tunn.decapsulate(None, &[], &mut dequeued) {
                TunnResult::Done => return Ok(()),
                result => self.do_handshake_result(result)?,
            };
        };
    }

    pub fn handshake(&mut self) -> io::Result<()> {
        let mut buffer = [0u8; 1280];
        let result = self.tunn.format_handshake_initiation(&mut buffer, true);
        self.do_handshake_result(result)?;

        self.sock.set_read_timeout(Some(Duration::from_millis(100)))?;
        while self.tunn.time_since_last_handshake().is_none() {
            // Drain queued packets.
            self.do_tunnel_dequeue()?;

            // Wait for more packets.
            let mut input = [0u8; 1280];
            let mut output = [0u8; 1280];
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
}
