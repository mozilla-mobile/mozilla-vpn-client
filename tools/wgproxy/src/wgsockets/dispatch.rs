/* This Source Code Form is subject to the terms of the Mozilla Public
 * License, v. 2.0. If a copy of the MPL was not distributed with this
 * file, You can obtain one at http://mozilla.org/MPL/2.0/. */

use std::io;
use std::ffi::c_int;
use std::hash::{Hash, Hasher};
use std::net::{IpAddr, Ipv4Addr, Ipv6Addr};

use byteorder::{ByteOrder, NetworkEndian};
use libc;

use tokio::sync::mpsc;

#[derive(Clone)]
pub struct WgSocketTuple {
    pub local_addr: IpAddr,
    pub local_port: u16,
    pub remote_addr: IpAddr,
    pub remote_port: u16,
    pub proto: u8,

    // The channel delivers raw IPv4/IPv6 packets to the socket.
    pub channel: Option<mpsc::Sender<Vec<u8>>>,
}

impl PartialEq for WgSocketTuple {
    fn eq(&self, other: &WgSocketTuple) -> bool {
        self.local_addr == other.local_addr &&
        self.local_port == other.local_port &&
        self.remote_addr == other.remote_addr &&
        self.remote_port == other.remote_port &&
        self.proto == other.proto
    }
}

impl Eq for WgSocketTuple {}

impl Hash for WgSocketTuple {
    fn hash<H: Hasher>(&self, state: &mut H) {
        match self.local_addr {
            IpAddr::V4(x) => state.write(&x.octets()),
            IpAddr::V6(x) => state.write(&x.octets()),
        };
        state.write_u16(self.local_port);
        match self.remote_addr {
            IpAddr::V4(x) => state.write(&x.octets()),
            IpAddr::V6(x) => state.write(&x.octets()),
        }
        state.write_u16(self.remote_port);
        state.write_u8(self.proto);
    }
}

pub const IP_DEFAULT_TTL: u8 = 64;

pub const IPV4_MIN_HEADER: usize = 20;
pub const IPV4_VERSION: u8 = 4;

pub const IPV6_MIN_HEADER: usize = 40;
pub const IPV6_VERSION: u8 = 6;

pub use libc::IPPROTO_TCP;
pub use libc::IPPROTO_HOPOPTS;
pub use libc::IPPROTO_ROUTING;
pub use libc::IPPROTO_FRAGMENT;
pub use libc::IPPROTO_AH;
pub use libc::IPPROTO_ESP;
pub use libc::IPPROTO_DSTOPTS;

pub const IPPROTO_MH: c_int = 135;
pub const IPPROTO_HIP: c_int = 139;
pub const IPPROTO_SHIM6: c_int = 140;

pub fn inet_chksum(buf: &[u8], seed: u16) -> u16 {
    let mut sum = seed as u32;
    for i in buf.chunks_exact(2) {
        sum += NetworkEndian::read_u16(i) as u32;
    }
    if (buf.len() % 1) != 0 {
        sum = sum + buf[buf.len() - 1] as u32;
    }
    sum = (sum & 0xffff) + (sum >> 16);
    sum = (sum & 0xffff) + (sum >> 16);
    sum as u16
}

impl WgSocketTuple {
    fn peekports(proto: u8, payload: &[u8]) -> (u16, u16) {
        match proto as c_int {
            IPPROTO_TCP => {
                if payload.len() < 4 {
                    return (0, 0);
                }
                let src = NetworkEndian::read_u16(&payload[0..2]);
                let dst = NetworkEndian::read_u16(&payload[2..4]);
                return (src, dst);
            },
            IPPROTO_HOPOPTS => {},
            IPPROTO_ROUTING => {},
            IPPROTO_FRAGMENT => { return (0, 0); },
            IPPROTO_AH => {},
            IPPROTO_ESP => {},
            IPPROTO_DSTOPTS => {},
            IPPROTO_MH => {},
            IPPROTO_HIP => {},
            IPPROTO_SHIM6 => {},
            _ => { return (0, 0); },
        }

        // Parse and skip an IPv6 extension header.
        let extlen = if payload.len() >= 8 { payload[1] as usize } else { 0 } * 8 + 8;
        if payload.len() < extlen {
            return (0, 0);
        }

        Self::peekports(payload[0], &payload[extlen..])
    }

    pub fn from_ipv4(packet: &[u8]) -> Option<Self> {
        let ihl = ((packet[0] & 0xf) * 4) as usize;
        if (packet.len() < ihl) || (packet.len() < 20) {
            return None;
        }

        let proto = packet[9];
        let src: [u8; 4] = packet[12..16].try_into().unwrap();
        let dst: [u8; 4] = packet[16..20].try_into().unwrap();
        let (sport, dport) = Self::peekports(proto, &packet[ihl..]);
        Some(WgSocketTuple{
            local_addr: IpAddr::V4(Ipv4Addr::from_octets(dst)),
            local_port: dport,
            remote_addr: IpAddr::V4(Ipv4Addr::from_octets(src)),
            remote_port: sport,
            proto: proto,
            channel: None,
        })
    }

    pub fn from_ipv6(packet: &[u8]) -> Option<Self> {
        if packet.len() < 40 {
            return None;
        }

        let proto = packet[6];
        let src: [u8; 16] = packet[8..24].try_into().unwrap();
        let dst: [u8; 16] = packet[24..40].try_into().unwrap();
        let (sport, dport) = Self::peekports(proto, &packet[40..]);
        Some(WgSocketTuple{
            local_addr: IpAddr::V6(Ipv6Addr::from_octets(dst)),
            local_port: dport,
            remote_addr: IpAddr::V6(Ipv6Addr::from_octets(src)),
            remote_port: sport,
            proto: proto,
            channel: None,
        })
    }

    pub fn from_packet(packet: &[u8]) -> Option<Self> {
        if packet.is_empty() {
            return None;
        }
        match packet[0] >> 4 {
            4 => Self::from_ipv4(packet),
            6 => Self::from_ipv6(packet),
            _ => None,
        }
    }

    // Sends a single IPv4 packet through the tunnel.
    fn build_ipv4(&self, length: usize) -> [u8; IPV4_MIN_HEADER] {
        const IDENT: u16 = 0;
        const FRAG: u16 = 0;
        let total_length = (IPV4_MIN_HEADER + length) as u16;

        // Build the IPv4 header.
        let mut ipv4hdr = [0u8; IPV4_MIN_HEADER];
        ipv4hdr[0] = (IPV4_VERSION << 4) + (IPV4_MIN_HEADER as u8 / 4);
        ipv4hdr[1] = 0;
        NetworkEndian::write_u16(&mut ipv4hdr[2..4], total_length);
        NetworkEndian::write_u16(&mut ipv4hdr[4..6], IDENT);
        NetworkEndian::write_u16(&mut ipv4hdr[6..8], FRAG);
        ipv4hdr[8] = IP_DEFAULT_TTL;
        ipv4hdr[9] = self.proto as u8;
        ipv4hdr[10] = 0;
        ipv4hdr[11] = 0;
        match self.local_addr {
            IpAddr::V4(src) => ipv4hdr[12..16].copy_from_slice(&src.octets()),
            IpAddr::V6(_) => panic!("Attempt to send IPv4 packet from IPv6 socket"),
        };
        match self.remote_addr {
            IpAddr::V4(dst) => ipv4hdr[16..20].copy_from_slice(&dst.octets()),
            IpAddr::V6(_) => panic!("Attempt to send IPv4 packet from IPv6 socket"),
        };

        let chksum = inet_chksum(&ipv4hdr, 0);
        NetworkEndian::write_u16(&mut ipv4hdr[10..12], !chksum);

        ipv4hdr
    }

    fn build_ipv6(&self, length: usize) -> [u8; IPV6_MIN_HEADER] {
        // Build the IPv6 header.
        let mut ipv6hdr = [0u8; IPV6_MIN_HEADER];
        ipv6hdr[0] = IPV6_VERSION << 4;
        NetworkEndian::write_u16(&mut ipv6hdr[4..6], length as u16);
        ipv6hdr[6] = self.proto as u8;
        ipv6hdr[7] = IP_DEFAULT_TTL;
        match self.local_addr {
            IpAddr::V6(src) => ipv6hdr[8..24].copy_from_slice(&src.octets()),
            IpAddr::V4(_) => panic!("Attempt to send IPv6 packet from IPv4 socket"),
        };
        match self.remote_addr {
            IpAddr::V6(dst) => ipv6hdr[24..40].copy_from_slice(&dst.octets()),
            IpAddr::V4(_) => panic!("Attempt to send IPv6 packet from IPv4 socket"),
        };

        ipv6hdr
    }

    pub fn build_pkt(&self, length: usize) -> Vec<u8> {
        match self.remote_addr {
            IpAddr::V4(dst) => self.build_ipv4(length).to_vec(),
            IpAddr::V6(dst) => self.build_ipv6(length).to_vec(),
        }
    }

    pub fn phdr_chksum(&self, length: usize) -> u16 {
        let mut chksum = 0u16;
        chksum = match self.local_addr {
            IpAddr::V4(x) => inet_chksum(&x.octets(), chksum),
            IpAddr::V6(x) => inet_chksum(&x.octets(), chksum),
        };
        chksum = match self.remote_addr {
            IpAddr::V4(x) => inet_chksum(&x.octets(), chksum),
            IpAddr::V6(x) => inet_chksum(&x.octets(), chksum),
        };

        match self.local_addr {
            IpAddr::V4(_) => {
                let phdr = [0u8, self.proto, (length >> 8) as u8, length as u8];
                inet_chksum(&phdr, chksum)
            },
            IpAddr::V6(_) => {
                let mut phdr = [0u8; 8];
                NetworkEndian::write_u32(&mut phdr[0..4], length as u32);
                phdr[7] = self.proto;
                inet_chksum(&phdr, chksum)
            },
        }
    }

    pub fn recv(&self, packet: &[u8]) -> io::Result<()> {
        if let Some(ref channel) = self.channel {
            return match channel.try_send(packet.to_vec()) {
                Ok(_) => Ok(()),
                Err(mpsc::error::TrySendError::Full(_)) => Err(io::Error::from(io::ErrorKind::WouldBlock)),
                Err(mpsc::error::TrySendError::Closed(_)) => Err(io::Error::from(io::ErrorKind::NotConnected)),
            }
        }

        Ok(())
    }
}
