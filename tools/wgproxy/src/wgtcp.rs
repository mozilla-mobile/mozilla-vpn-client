/* This Source Code Form is subject to the terms of the Mozilla Public
 * License, v. 2.0. If a copy of the MPL was not distributed with this
 * file, You can obtain one at http://mozilla.org/MPL/2.0/. */

use std::io;
use std::ffi::c_int;
use std::net::{IpAddr, Ipv4Addr, Ipv6Addr, SocketAddr};
use std::sync::Arc;
use std::collections::VecDeque;

use byteorder::{ByteOrder, NetworkEndian};
use rand::prelude::*;
use tokio::sync::{mpsc, mpsc::error::TrySendError, watch, Notify, Mutex};
use tokio::time::{sleep_until, Duration, Instant};

use crate::wgdispatch::*;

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

const TCP_SEQ_ROLLOVER: u32 = 1u32 << (u32::BITS - 1);

// Synchronized TCP flags - owned by the worker task.
pub(self) struct WgTcpState {
    flags: watch::Sender<u8>,
}

impl WgTcpState {
    pub fn new(flags: u8) -> Self {
        Self{
            flags: watch::channel(flags).0,
        }
    }

    pub fn is_set(&self, bits: u8) -> bool {
        (*self.flags.borrow() & bits) != 0
    }

    pub fn get(&self) -> u8 {
        *self.flags.borrow()
    }

    pub fn set(&mut self, bits: u8) {
        self.flags.send_if_modified(|x| if (*x & bits) != bits { *x |= bits; true } else { false });
    }

    pub fn clear(&mut self, bits: u8) {
        self.flags.send_if_modified(|x| if (*x & bits) != 0 { *x &= !bits; true } else { false });
    }

    pub fn subscribe(&self) -> watch::Receiver<u8> {
        self.flags.subscribe()
    }
}

pub(self) struct WgTcpBuffer {
    seq: u32,
    buffer: VecDeque<u8>,
    notify: Notify,
}

impl WgTcpBuffer {
    pub fn new(seq: u32) -> Self {
        Self{
            seq: seq,
            buffer: VecDeque::with_capacity(TCP_MAX_BUFSIZE),
            notify: Notify::new(),
        }
    }

    pub fn sync(&mut self, seq: u32) {
        self.seq = seq;
    }

    pub fn seq(&self, offset: usize) -> u32 {
        self.seq.wrapping_add(offset as u32)
    }

    pub fn window(&self) -> usize {
        self.buffer.capacity() - self.buffer.len()
    }

    pub fn len(&self) -> usize {
        self.buffer.len()
    }

    pub fn diff(&self, rhs: u32) -> Option<usize> {
        let x = rhs.wrapping_sub(self.seq);
        if x < TCP_SEQ_ROLLOVER {
            Some(x as usize)
        } else {
            None
        }
    }

    pub fn push(&mut self, input: &[u8]) -> usize {
        let capacity = self.window();
        if capacity >= input.len() {
            self.buffer.extend(input);
            self.notify.notify_waiters();
            input.len()
        } else if capacity > 0 {
            self.buffer.extend(&input[0..capacity]);
            self.notify.notify_waiters();
            capacity
        } else {
            0
        }
    }

    pub fn drain(&mut self, len: usize) {
        self.buffer.drain(0..len);
        self.seq = self.seq.wrapping_add(len as u32);
    }

    // Fetch up to one segment from the buffer starting at the desired offset.
    // May return an empty vector if there is no data available.
    pub fn peek(&self, offset: usize) -> Vec<u8> {
        if offset >= self.buffer.len() {
            // Requested offset is out of range.
            return Vec::new();
        }

        let (first, second) = self.buffer.as_slices();
        if (offset + TCP_MAX_SEGSIZE) <= first.len() {
            // Data is entirely in the first segment
            let mut end = offset + TCP_MAX_SEGSIZE;
            if end > first.len() {
                end = first.len();
            }
            Vec::from(&first[offset..end])
        } else if offset >= first.len() {
            // Data is entirely in the second segment.
            let start = offset - first.len();
            let mut end = start + TCP_MAX_SEGSIZE;
            if end > second.len() {
                end = second.len();
            }
            Vec::from(&second[start..end])
        } else  {
            // Data spans multiple segments
            let mut end = offset - first.len() + TCP_MAX_SEGSIZE;
            if end > second.len() {
                end = second.len();
            }
            let mut vec = Vec::from(&first[offset..]);
            vec.extend_from_slice(&second[0..end]);
            vec
        }
    }
}

pub(self) struct WgTcpWorker {
    tuple: WgSocketTuple,

    // Outgoing data
    txbuf: Arc<Mutex<WgTcpBuffer>>,
    txstate: WgTcpState,
    txwindow: usize,

    // Incoming data
    rxbuf: Arc<Mutex<WgTcpBuffer>>,
    rxstate: WgTcpState,

    // Retransmission timers
    rto_timeout: Instant,
    rto_srtt: Option<Duration>,
    rto_rttvar: Option<Duration>,

    // packet send/receive channels.
    txchannel: mpsc::Sender<Vec<u8>>,
    rxchannel: mpsc::Receiver<Vec<u8>>,
    ackchannel: watch::Sender<u32>,
}

impl WgTcpWorker {
    async fn recv_ack(&mut self, seq: u32, window: u16) {
        // Clear the SYN state upon receipt of a valid ack.
        let diff = seq.wrapping_sub(*self.ackchannel.borrow());
        if diff >= TCP_SEQ_ROLLOVER {
            return;
        }

        if self.txstate.is_set(TCP_F_SYN) {
            self.txstate.clear(TCP_F_SYN);
        }

        // Deliver the highest received ack
        self.ackchannel.send_replace(seq);
        self.txwindow = window as usize;
    }

    async fn recv_tcp(&mut self, segment: &[u8]) {
        eprintln!("tcp recv seg");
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
        if (flags & TCP_F_SYN != 0) && self.rxstate.is_set(TCP_F_SYN) {
            let mut buffer = self.rxbuf.lock().await;
            buffer.sync(seq);
            self.rxstate.clear(TCP_F_SYN);
        }
        if flags & TCP_F_FIN != 0 {
            self.rxstate.set(TCP_F_FIN);
        }
        // Remove acknowledged data from the transmit buffer.
        if flags & TCP_F_ACK != 0 {
            self.recv_ack(NetworkEndian::read_u32(&segment[8..12]),
                          NetworkEndian::read_u16(&segment[14..16])).await;
        }

        // Input data, if able.
        if (payload.len() > 0) && !self.rxstate.is_set(TCP_F_SYN) {
            let mut buffer = self.rxbuf.lock().await;
            if buffer.diff(seq) == Some(buffer.len()) {
                // In-order packet arrival.
                buffer.push(payload);
                self.txstate.set(TCP_F_ACK);
            }
        }
    }

    async fn recv_ipv4(&mut self, packet: &[u8]) {
        eprintln!("tcp recv ipv4");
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
            self.recv_tcp(&packet[ihl..]).await;
        }
    }

    async fn recv_proto_v6(&mut self, proto: u8, payload: &[u8]) {
        let mut proto = proto;
        let mut offset = 0;
        loop {
            match proto as c_int {
                IPPROTO_TCP => return self.recv_tcp(&payload[offset..]).await,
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

            // skip an IPv6 extension header.
            if payload.len() < (offset + 8) {
                return;
            }
            proto = payload[offset];
            offset += (payload[offset+1] as usize) * 8 + 8;
        }
    }

    async fn recv_ipv6(&mut self, packet: &[u8]) {
        eprintln!("tcp recv ipv6");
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

        self.recv_proto_v6(proto, &packet[IPV6_MIN_HEADER..end]).await;
    }

    async fn recv_pkt(&mut self, packet: &[u8]) {
        if packet.is_empty() {
            return;
        }
        let version = packet[0] >> 4;
        if version == 4 {
            self.recv_ipv4(packet).await;
        } else if version == 6 {
            self.recv_ipv6(packet).await;
        }
    }

    async fn send_tcp(&self, flags: u8, seq: u32, ack: u32, window: u16, payload: Vec<u8>) -> io::Result<usize> {
        // Build the TCP segment header.
        eprintln!("tcp send {flags} {seq} {ack}");
        const URGENT: u16 = 0;
        let mut header = [0u8; 20];

        NetworkEndian::write_u16(&mut header[0..2], self.tuple.local_port);
        NetworkEndian::write_u16(&mut header[2..4], self.tuple.remote_port);
        NetworkEndian::write_u32(&mut header[4..8], seq);
        NetworkEndian::write_u32(&mut header[8..12], ack);
        header[12] = (header.len() as u8 / 4) << 4;
        header[13] = flags;
        NetworkEndian::write_u16(&mut header[14..16], window);
        header[16] = 0;
        header[17] = 0;
        NetworkEndian::write_u16(&mut header[18..20], URGENT);

        // Compute the checksum.
        let tcplen = header.len() + payload.len();
        let mut chksum = self.tuple.phdr_chksum(tcplen);
        chksum = inet_chksum(&header, chksum);
        chksum = inet_chksum(payload.as_slice(), chksum);
        NetworkEndian::write_u16(&mut header[16..18], !chksum);

        let mut pkt = self.tuple.build_pkt(tcplen);
        pkt.reserve(tcplen);
        pkt.extend_from_slice(&header);
        pkt.extend_from_slice(payload.as_slice());
        match self.txchannel.try_send(pkt) {
            Ok(_) => Ok(payload.len()),
            Err(TrySendError::Full(_)) => Ok(0),
            Err(TrySendError::Closed(_)) => {
                return Err(io::Error::from(io::ErrorKind::NetworkDown));
            },
        }
    }

    async fn retransmit(&mut self)-> io::Result<()> {
        // HACK: Fixed retransmission timer for now...
        self.rto_timeout = Instant::now() + Duration::from_millis(500);
        eprintln!("tcp retransmit");

        // Get the current ack number and window size.
        let (ack, window) = {
            let rxlock = self.rxbuf.lock().await;
            (rxlock.seq(rxlock.len()), rxlock.window() as u16)
        };

        // Lock the txbuffer while sending packets.
        let txlock = self.txbuf.lock().await;
        let mut mask = TCP_F_ACK;

        // Send the first packet.
        let mut offset = if self.txstate.is_set(TCP_F_RST) {
            self.send_tcp(TCP_F_RST, txlock.seq(0), ack, window, Vec::new()).await?
        } else if self.txstate.is_set(TCP_F_SYN) {
            self.send_tcp(TCP_F_SYN, txlock.seq(0), ack, window, Vec::new()).await?
        } else {
            if txlock.len() <= TCP_MAX_SEGSIZE {
                mask |= TCP_F_FIN;
            }
            self.send_tcp(self.txstate.get() & mask, txlock.seq(0), ack, window, txlock.peek(0)).await?
        };

        // Send as many additional packets as the window allows.
        while (offset > 0) && (offset < self.txwindow) && (offset < txlock.len()) {
            if txlock.len() < (offset + TCP_MAX_SEGSIZE) {
                mask |= TCP_F_FIN;
            }

            let tx = self.send_tcp(self.txstate.get() & mask, txlock.seq(offset), ack, window, txlock.peek(offset)).await?;
            if tx == 0 {
                break;
            }
            offset += tx;
        }

        Ok(())
    }

    async fn run(&mut self) -> io::Result<()> {
        eprintln!("tcp worker started");
        loop {
            tokio::select! {
                Some(buf) = self.rxchannel.recv() => {
                    self.recv_pkt(buf.as_slice()).await;
                }
                _ = sleep_until(self.rto_timeout) => {
                    self.retransmit().await?;
                }
            }
        }
    }
}

pub struct WgTcpStream {
    pub tuple: WgSocketTuple,

    // Outgoing data
    txstate: watch::Receiver<u8>,
    txbuf: Arc<Mutex<WgTcpBuffer>>,

    // Incoming data
    rxstate: watch::Receiver<u8>,
    rxbuf: Arc<Mutex<WgTcpBuffer>>,
    rxack: watch::Receiver<u32>,

    thread: tokio::task::JoinHandle<io::Result<()>>,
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

        let seqno = rand::rng().next_u32();
        let (ext, rx) = mpsc::channel(32);
        let (txack, rxack) = watch::channel(seqno.wrapping_sub(1));

        let mut worker = WgTcpWorker{
            tuple: WgSocketTuple{
                local_addr: src.unwrap().clone(),
                local_port: (rand::rng().next_u32() as u16 % 16384u16) + 49152u16,
                remote_addr: dst.ip().clone(),
                remote_port: dst.port(),
                proto: libc::IPPROTO_TCP as u8,
                channel: None,
            },

            // Outgoing data
            txbuf: Arc::new(Mutex::new(WgTcpBuffer::new(seqno))),
            txstate: WgTcpState::new(TCP_F_SYN),
            txwindow: 0,

            // Incoming data
            rxbuf: Arc::new(Mutex::new(WgTcpBuffer::new(0))),
            rxstate: WgTcpState::new(TCP_F_SYN),

            // Retransmission timers
            rto_timeout: Instant::now(),
            rto_srtt: None,
            rto_rttvar: None,

            // packet send/receive channels.
            txchannel: channel.clone(),
            rxchannel: rx,
            ackchannel: txack,
        };

        Ok(Self {
            tuple: WgSocketTuple{
                local_addr: src.unwrap().clone(),
                local_port: worker.tuple.local_port,
                remote_addr: dst.ip().clone(),
                remote_port: dst.port(),
                proto: libc::IPPROTO_TCP as u8,
                channel: Some(ext),
            },
            txstate: worker.txstate.subscribe(),
            txbuf: worker.txbuf.clone(),
            rxstate: worker.rxstate.subscribe(),
            rxbuf: worker.rxbuf.clone(),
            rxack: rxack,
            thread: tokio::spawn( async move { worker.run().await }),
        })
    }

    pub async fn connect(&mut self) -> io::Result<()> {
        match self.txstate.wait_for(|val| (*val & TCP_F_SYN) == 0).await {
            Ok(flags) => Ok(()),
            Err(_) => Err(io::Error::from(io::ErrorKind::ConnectionReset)),
        }
    }
}
