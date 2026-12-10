/* This Source Code Form is subject to the terms of the Mozilla Public
 * License, v. 2.0. If a copy of the MPL was not distributed with this
 * file, You can obtain one at http://mozilla.org/MPL/2.0/. */

use std::io;
use std::ffi::c_int;
use std::net::{IpAddr, Ipv4Addr, Ipv6Addr, SocketAddr};
use std::collections::VecDeque;

use byteorder::{ByteOrder, NetworkEndian};
use rand::prelude::*;
use tokio::sync::{mpsc, mpsc::error::TrySendError};
use tokio::time::{sleep_until, Duration, Instant};

use crate::wgdispatch::*;

use base64::Engine;

const TCP_F_CWR: u8 = 1u8 << 7;
const TCP_F_ECE: u8 = 1u8 << 6;
const TCP_F_URG: u8 = 1u8 << 5;
const TCP_F_ACK: u8 = 1u8 << 4;
const TCP_F_PSH: u8 = 1u8 << 3;
const TCP_F_RST: u8 = 1u8 << 2;
const TCP_F_SYN: u8 = 1u8 << 1;
const TCP_F_FIN: u8 = 1u8 << 0;

const TCP_MIN_HEADER: usize = 20;
const TCP_MAX_BUFSIZE: usize = 16384;
const TCP_MAX_SEGSIZE: usize = 1024;

struct WgTcpPacket {
    ip: Vec<u8>,
    tcp: [u8; TCP_MIN_HEADER],
    payload: Vec<u8>,
}

pub struct WgTcpStream {
    pub tuple: WgSocketTuple,
    urgent: u16,

    // Outgoing data
    txbuf: VecDeque<u8>,
    txstate: u8,
    txseq: u32,
    txwindow: usize,

    // Incoming data
    rxbuf: VecDeque<u8>,
    rxstate: u8,
    rxseq: u32,

    // Retransmission timers
    rto_timeout: Instant,
    rto_srtt: Option<Duration>,
    rto_rttvar: Option<Duration>,

    // packet send/receive channels.
    txchannel: mpsc::Sender<Vec<u8>>,
    rxchannel: mpsc::Receiver<Vec<u8>>,
}

pub struct WgTcpPacketIter<'a> {
    stream: &'a WgTcpStream,
    offset: usize,
}

impl WgTcpPacket {
    pub fn as_bytes(&self) -> Vec<u8> {
        let mut buffer = Vec::with_capacity(self.ip.len() + self.tcp.len() + self.payload.len());
        buffer.extend_from_slice(&self.ip);
        buffer.extend_from_slice(&self.tcp);
        buffer.extend_from_slice(self.payload.as_slice());
        buffer
    }
}

impl WgTcpStream {
    pub fn new(src: &Vec<IpAddr>, dst: &SocketAddr, channel: &mpsc::Sender<Vec<u8>>) -> io::Result<Self> {
        // Select an appropriate source address
        let src = match dst {
            SocketAddr::V4(_) => src.iter().find(|x| matches!(x, IpAddr::V4(_))),
            SocketAddr::V6(_) => src.iter().find(|x| matches!(x, IpAddr::V6(_))),
        };
        if src.is_none() {
            return Err(io::Error::new(io::ErrorKind::AddrNotAvailable, "no suitable source address"));
        }

        let (ext, rx) = mpsc::channel(32);
        Ok(Self {
            tuple: WgSocketTuple{
                local_addr: src.unwrap().clone(),
                local_port: (rand::rng().next_u32() as u16 % 16384u16) + 49152u16,
                remote_addr: dst.ip().clone(),
                remote_port: dst.port(),
                proto: libc::IPPROTO_TCP as u8,
                channel: Some(ext),
            },
            urgent: 0,
            txbuf: VecDeque::with_capacity(TCP_MAX_BUFSIZE),
            txstate: 0,
            txseq: rand::rng().next_u32(),
            txwindow: 0,
            rxbuf: VecDeque::with_capacity(TCP_MAX_BUFSIZE),
            rxstate: 0,
            rxseq: 0,
            rto_timeout: Instant::now(),
            rto_srtt: None,
            rto_rttvar: None,
            txchannel: channel.clone(),
            rxchannel: rx,
        })
    }

    fn seqdiff(&self, seq: u32) -> Option<usize> {
        let diff = (seq - self.txseq) as i32;
        if diff < 0 {
            return None;
        } else {
            return Some(diff as usize);
        }
    }

    fn recv_ack(&mut self, seq: u32, window: u16) {
        eprintln!("tcp ack {seq} {window}");
        if let Some(diff) = self.seqdiff(seq) {
            eprintln!("tcp ack {seq} {diff} {window}");
            if diff > self.txbuf.len() {
                // We could not possibly have sent this data yet.
                // Is a TCP_F_RST appropriate here?
                return;
            }

            if self.txstate & TCP_F_SYN == 0 {
                self.txstate = self.txstate | TCP_F_SYN;
            }

            self.txbuf.drain(0..diff);
            self.txseq = seq;
            self.txwindow = window as usize;
        }
    }

    fn recv_tcp(&mut self, segment: &[u8]) {
        if segment.len() < TCP_MIN_HEADER {
            return;
        }
        let hdrlen = (segment[12] >> 4) as usize;

        // Validate the checksum.
        let chksum = self.tuple.phdr_chksum(segment.len());
        if !inet_chksum(segment, chksum) != 0u16 {
            // TCP checksum is invalid.
            eprintln!("tcp drop checksum");
            return;
        }

        if NetworkEndian::read_u16(&segment[0..2]) != self.tuple.remote_port {
            // Source port mismatch
            eprintln!("tcp drop sport");
            return;
        }
        if NetworkEndian::read_u16(&segment[2..4]) != self.tuple.local_port {
            // Destination port mismatch
            eprintln!("tcp drop dport");
            return;
        }

        let seq = NetworkEndian::read_u32(&segment[4..8]);
        let flags = segment[13];
        let payload = &segment[hdrlen..];
        eprintln!("tcp recv {seq} {flags}");

        // Handle state changes.
        if (flags & TCP_F_SYN != 0) && (self.rxstate & TCP_F_SYN == 0) {
            self.rxseq = seq;
            self.rxstate = self.rxstate | TCP_F_SYN;
        }
        if flags & TCP_F_FIN != 0 {
            self.rxstate = self.rxstate | TCP_F_FIN;
        }
        // Remove acknowledged data from the transmit buffer.
        if flags & TCP_F_ACK != 0 {
            self.recv_ack(NetworkEndian::read_u32(&segment[8..12]),
                          NetworkEndian::read_u16(&segment[14..16]));
        }

        // Input data, if able.
        if (payload.len() > 0) && (self.rxstate & TCP_F_SYN != 0) {
            if self.rxseq == seq {
                // In-order packet arrival.
                let capacity = self.rxbuf.capacity() - self.rxbuf.len();
                if capacity >= payload.len() {
                    self.rxbuf.extend(payload);
                    self.rxseq = self.rxseq + payload.len() as u32;
                } else if capacity > 0 {
                    self.rxbuf.extend(&payload[0..capacity]);
                    self.rxseq = self.rxseq + capacity as u32;
                }
                self.txstate = self.txstate | TCP_F_ACK;
            }
        }
    }

    fn recv_ipv4(&mut self, packet: &[u8]) {
        let encoded = base64::engine::general_purpose::STANDARD.encode(packet);

        let version = packet[0] >> 4;
        let ihl = ((packet[0] & 0xf) * 4) as usize;
        if (version != IPV4_VERSION) || (ihl < 20) || (packet.len() < ihl) {
            // Bad version or header is truncated.
            return;
        }
        if !inet_chksum(&packet[0..ihl], 0) != 0u16 {
            // Header checksum is invalid.
            return;
        }

        let src: [u8; 4] = packet[12..16].try_into().unwrap();
        if self.tuple.remote_addr != IpAddr::V4(Ipv4Addr::from_octets(src)) {
            // Source address mismatch
            return;
        }
        let dst: [u8; 4] = packet[16..20].try_into().unwrap();
        if self.tuple.local_addr != IpAddr::V4(Ipv4Addr::from_octets(dst)) {
            // Destination address mismatch
            return;
        }

        let proto = packet[9] as c_int;
        if proto == libc::IPPROTO_TCP {
            self.recv_tcp(&packet[ihl..]);
        }
    }

    fn recv_proto_v6(&mut self, proto: u8, payload: &[u8]) {
        match proto as c_int {
            IPPROTO_TCP => return self.recv_tcp(payload),
            IPPROTO_HOPOPTS => {},
            IPPROTO_ROUTING => {},
            IPPROTO_FRAGMENT => return, // defrag not supported.
            IPPROTO_AH => {},
            IPPROTO_ESP => {},
            IPPROTO_DSTOPTS => {},
            IPPROTO_MH => {},
            IPPROTO_HIP => {},
            IPPROTO_SHIM6 => {},
            _ => return,
        }

        // Parse and skip an IPv6 extension header.
        let extlen = if payload.len() >= 8 { payload[1] as usize } else { 0 } * 8 + 8;
        if payload.len() < extlen {
            return;
        }
        return self.recv_proto_v6(payload[0], &payload[extlen..]);
    }

    fn recv_ipv6(&mut self, packet: &[u8]) {
        let version = packet[0] >> 4;
        if (version != IPV6_VERSION) || (packet.len() < IPV6_MIN_HEADER) {
            // Bad version or header is truncated.
            return;
        }

        let plen = NetworkEndian::read_u16(&packet[4..6]) as usize;
        let end = IPV6_MIN_HEADER + plen;
        let proto = packet[6];
        if packet.len() < end {
            // Packet payload is truncated
            return;
        }

        let src: [u8; 16] = packet[8..24].try_into().unwrap();
        if self.tuple.remote_addr != IpAddr::V6(Ipv6Addr::from_octets(src)) {
            // Source address mismatch
            return;
        }
        let dst: [u8; 16] = packet[24..40].try_into().unwrap();
        if self.tuple.local_addr != IpAddr::V6(Ipv6Addr::from_octets(dst)) {
            // Destination address mismatch
            return;
        }

        self.recv_proto_v6(proto, &packet[IPV6_MIN_HEADER..end]);
    }

    pub fn recv_pkt(&mut self, packet: &[u8]) {
        if packet.is_empty() {
            return;
        }
        let version = packet[0] >> 4;
        if version == 4 {
            self.recv_ipv4(packet);
        } else if version == 6 {
            self.recv_ipv6(packet);
        }
    }

    fn send_tcp(&self, flags: u8, seq: u32, payload: Vec<u8>) -> WgTcpPacket {
        // Build the TCP segment header.
        let mut header = [0u8; 20];
        NetworkEndian::write_u16(&mut header[0..2], self.tuple.local_port);
        NetworkEndian::write_u16(&mut header[2..4], self.tuple.remote_port);
        NetworkEndian::write_u32(&mut header[4..8], seq);
        NetworkEndian::write_u32(&mut header[8..12], self.rxseq);
        header[12] = (header.len() as u8 / 4) << 4;
        header[13] = flags;
        NetworkEndian::write_u16(&mut header[14..16], (self.rxbuf.capacity() - self.rxbuf.len()) as u16);
        header[16] = 0;
        header[17] = 0;
        NetworkEndian::write_u16(&mut header[18..20], self.urgent);

        // Compute the checksum.
        let tcplen = header.len() + payload.len();
        let mut chksum = self.tuple.phdr_chksum(tcplen);
        chksum = inet_chksum(&header, chksum);
        chksum = inet_chksum(payload.as_slice(), chksum);
        NetworkEndian::write_u16(&mut header[16..18], !chksum);

        WgTcpPacket{
            ip: self.tuple.build_pkt(tcplen),
            tcp: header,
            payload: payload,
        }
    }

    // Resend the first TCP packet or a keepalive if there's nothing to send.
    fn first_pkt(&self) -> WgTcpPacket {
        if self.txstate & TCP_F_SYN == 0 {
            // Send the SYN if we haven't opened the connection yet.
            self.send_tcp(TCP_F_SYN, self.txseq.wrapping_sub(1), Vec::new())
        } else if self.txstate & TCP_F_RST != 0 {
            // Send a RST if the connection is an error state.
            self.send_tcp(TCP_F_RST, self.txseq, Vec::new())
        } else if self.txbuf.is_empty() {
            // Send a TCP keepalive if the transmit buffer is empty.
            let mask = TCP_F_ACK | TCP_F_FIN;
            self.send_tcp(self.txstate & mask, self.txseq, Vec::new())
        } else {
            // Otherwise, there is data to send, do so.
            self.next_pkt(0).unwrap()
        }
    }

    fn next_pkt(&self, offset: usize) -> Option<WgTcpPacket> {
        // We should not be called in these states.
        if (self.txstate & TCP_F_SYN == 0) || (self.txstate & TCP_F_RST != 0) {
            return None;
        }

        // Otherwise, send data from the txbuf if we have anything to send.
        if (self.txbuf.len() <= offset) || (offset >= self.txwindow) {
            return None;
        }

        let mut txlen = self.txwindow - offset;
        if txlen > TCP_MAX_SEGSIZE {
            txlen = TCP_MAX_SEGSIZE;
        }

        let (first, second) = self.txbuf.as_slices();        
        let chunk = if first.len() < offset {
            let begin = first.len() - offset;
            second[begin..(begin+txlen)].to_vec()
        } else if first.len() > offset + txlen {
            first[offset..(offset+txlen)].to_vec()
        } else {
            let end = offset + txlen - first.len();
            [&first[offset..], &second[0..end]].concat()
        };

        // Set TCP_F_FIN if this would be the last segment.
        let mut flags = self.txstate & TCP_F_ACK;
        if (self.txstate & TCP_F_FIN != 0) && (offset + txlen >= self.txbuf.len()) {
            flags = flags | TCP_F_FIN;
        }
        Some(self.send_tcp(flags, self.txseq + offset as u32, chunk))
    }

    pub fn packets(&self) -> WgTcpPacketIter<'_> {
        WgTcpPacketIter{
            stream: self,
            offset: 0,
        }
    }

    fn retransmit(&mut self)-> io::Result<()> {
        // HACK: Fixed retransmission timer for now...
        self.rto_timeout = Instant::now() + Duration::from_millis(500);

        for pkt in self.packets() {
            let encoded = base64::engine::general_purpose::STANDARD.encode(pkt.as_slice());
            eprintln!("Sending packet {}", encoded);
        
            match self.txchannel.try_send(pkt) {
                Ok(_) => {},
                Err(TrySendError::Full(_)) => return Ok(()),
                Err(TrySendError::Closed(_)) => {
                    return Err(io::Error::from(io::ErrorKind::NetworkDown));
                },
            };
        }

        Ok(())
    }

    // Receive and process packets until we receive an ack for the desired
    // sequence number and return the length of data available for reading.
    async fn process(&mut self, seq: u32) -> io::Result<usize> {
        while (self.txstate & TCP_F_SYN == 0) && self.seqdiff(seq).is_some() {
            tokio::select! {
                Some(buf) = self.rxchannel.recv() => {
                    self.recv_pkt(buf.as_slice());
                }
                _ = sleep_until(self.rto_timeout) => {
                    self.retransmit()?;
                }
            }
        }

        Ok(self.rxbuf.len())
    }

    pub async fn connect(&mut self) -> io::Result<()> {
        self.process(self.txseq).await.map(|_| ())
    }

    pub async fn write(&mut self, buf: &[u8]) -> io::Result<usize> {
        let mut offset: usize = 0;
        while offset < buf.len() {
            // Copy data into the transmit buffer.
            let remainder = &buf[offset..];
            let available = self.txbuf.capacity() - self.txbuf.len();
            if remainder.len() < available {
                self.txbuf.extend(remainder);
                offset += remainder.len();
            } else if available > 0 {
                let end = offset + available;
                self.txbuf.extend(&remainder[offset..end]);
                offset += available;
            }

            // Process packets until the transmit data is acknowledged.
            let seq = self.txseq.wrapping_add(self.txbuf.len() as u32);
            self.process(seq).await?;
        }

        Ok(offset)
    }
}

impl<'a> Iterator for WgTcpPacketIter<'a> {
    type Item = Vec<u8>;

    fn next(&mut self) -> Option<Self::Item> {
        if self.offset == 0 {
            let pkt = self.stream.first_pkt();
            self.offset = if pkt.payload.is_empty() { usize::MAX } else { pkt.payload.len() };
            return Some(pkt.as_bytes());
        }

        if let Some(pkt) = self.stream.next_pkt(self.offset) {
            self.offset += pkt.payload.len();
            return Some(pkt.as_bytes());
        }
        
        self.offset = usize::MAX;
        None
    }
}
