/* This Source Code Form is subject to the terms of the Mozilla Public
 * License, v. 2.0. If a copy of the MPL was not distributed with this
 * file, You can obtain one at http://mozilla.org/MPL/2.0/. */

pub use crate::wgtunnel::*;
pub use crate::wgtcp::*;
pub use crate::wgpcap::*;

use std::io;
use std::net::{IpAddr, Ipv4Addr, Ipv6Addr, SocketAddr, SocketAddrV4, SocketAddrV6, ToSocketAddrs, UdpSocket};
use std::str::FromStr;
use std::process::ExitCode;

use base64::Engine;
use clap::{Parser};
use regex::Regex;
use tokio::net;

mod wgdispatch;
mod wgtunnel;
mod wgtcp;
mod wgtcptimers;
mod wgpcap;

#[derive(Clone)]
enum WgEndpoint {
    V4(SocketAddrV4),
    V6(SocketAddrV6),
    Hostname(String, u16),
}

#[derive(Clone)]
struct WgAddress {
    pub addr: IpAddr,
    pub prefix: u8,
}

#[derive(Parser)]
#[command(
    name = "wg-proxy",
    about = "Wireguard TCP proxy",
    version
)]
struct Cli {
    /// Output format
    #[arg(short, long, default_value = "json")]
    format: String,
    /// Wireguard private key
    #[arg(long, value_parser = parse_wg_key)]
    key: Option<[u8; 32]>,
    /// Server public key
    #[arg(long, value_parser = parse_wg_key)]
    pubkey: Option<[u8; 32]>,
    /// Wireguard server address
    #[arg(short, long, value_parser = parse_wg_endpoint)]
    endpoint: Option<WgEndpoint>,
    /// Internal gateway address
    #[arg(short, long, default_value_t = IpAddr::V4(Ipv4Addr::new(10, 64, 0, 1)))]
    gateway: IpAddr,
    /// Device addresses
    #[arg(short, long, value_parser = parse_wg_address)]
    address: Vec<WgAddress>,
    /// Target TCP port.
    #[arg(short, long, value_parser = parse_nonzero_port, default_value_t = 1337u16)]
    port: u16,
    /// Listen port for TCP proxy.
    #[arg(short, long, default_value_t = 0u16)]
    listen: u16,
    /// Pcap logging file.
    #[arg(long)]
    pcap: Option<String>,
}

fn parse_nonzero_port(s: &str) -> Result<u16, String> {
    let port: u16 = s.parse().map_err(|_| format!("invalid port '{s}'"))?;
    if port == 0 {
        return Err("port cannot be 0".into());
    }
    Ok(port)
}

fn parse_wg_key(s: &str) -> Result<[u8; 32], String> {
    let decoded = base64::engine::general_purpose::STANDARD
        .decode(s)
        .map_err(|e| format!("invalid base64 key: {e}"))?;
    decoded
        .try_into()
        .map_err(|v: Vec<u8>| format!("WireGuard key must be 32 bytes, got {}", v.len()))
}

fn parse_wg_address(s: &str) -> Result<WgAddress, String> {
    let mut plen = 255u8;
    let s = match s.find("/") {
        None => s,
        Some(idx) => {
            plen = u8::from_str(&s[idx+1..]).map_err(|e| e.to_string())?;
            &s[0..idx]
        },
    };

    let addr = IpAddr::from_str(s).map_err(|e| e.to_string())?;
    Ok(WgAddress{
        addr: addr,
        prefix: match addr {
            IpAddr::V4(_) => if plen < 32 { plen } else { 32 }
            IpAddr::V6(_) => if plen < 128 { plen } else { 128 }
        }
    })
}

fn parse_wg_endpoint(s: &str)-> Result<WgEndpoint, String> {
    if let Ok(addr) = SocketAddr::from_str(s) {
        return match addr {
            SocketAddr::V4(x) => Ok(WgEndpoint::V4(x)),
            SocketAddr::V6(x) => Ok(WgEndpoint::V6(x)),
        };
    }

    match s.rfind(":") {
        None => Err(format!("hostname must specify a port")),
        Some(idx) => {
            let port = parse_nonzero_port(&s[idx+1..])?;
            Ok(WgEndpoint::Hostname(s[0..idx].to_string(), port))
        },
    }
}

enum WgConfSection {
    Interface,
    Peer,
}

impl Cli {
    pub fn validate(&self) -> Result<(), String> {
        if self.key.is_none() {
            Err("Wireguard private key has not been set".to_string())
        } else if self.pubkey.is_none() {
            Err("Server public key has not been set".to_string())
        } else if self.endpoint.is_none() {
            Err("Server endpoint has not been set".to_string())
        } else if self.address.is_empty() {
            Err("Wireguard devce address has not been set".to_string())
        } else {
            Ok(())
        }
    }

    pub fn parse_wg_config<T: io::BufRead>(&mut self, input: T) -> io::Result<()> {
        let re_section = Regex::new(r"\A\x5B([[:alpha:]]+)\x5D").unwrap();
        let re_value = Regex::new(r"\A([[:alpha:]]+)\s*=\s*(.*)").unwrap();

        let mut section: Option<WgConfSection> = None;
        for line in input.lines() {
            let line = line?;

            // Look for a change of section.
            if let Some(c) = re_section.captures(line.as_str()) {
                section = match c.get(1).map(|x| x.as_str()) {
                    Some("Interface") => Some(WgConfSection::Interface),
                    Some("Peer") => Some(WgConfSection::Peer),
                    Some(_) => None,
                    None => None,
                };
            }

            // Parse Key = Value pairs.
            let (key, value) = match re_value.captures(line.as_str()) {
                Some(c) => (c.get(1).unwrap().as_str(), c.get(2).unwrap().as_str()),
                None => continue,
            };

            let result = match section {
                Some(WgConfSection::Interface) => self.parse_wg_interface(key, value),
                Some(WgConfSection::Peer) => self.parse_wg_peer(key, value),
                None => Ok(())
            };
            if let Err(msg) = result {
                eprintln!("{msg}");
            }
        }

        Ok(())
    }

    fn parse_wg_interface(&mut self, key: &str, value: &str) -> Result<(), String> {
        if key == "PrivateKey" {
            self.key = Some(parse_wg_key(value)?);
        }
        if key == "Address" {
            for item in value.split(",") {
                self.address.push(parse_wg_address(item.trim())?);
            }
        }
        Ok(())
    }

    fn parse_wg_peer(&mut self, key: &str, value: &str) -> Result<(), String> {
        if key == "PublicKey" {
            self.pubkey = Some(parse_wg_key(value)?);
        } else if key == "Endpoint" {
            self.endpoint = Some(parse_wg_endpoint(value)?);
        }
        Ok(())
    }

    // TODO: There's actually a reasonable argument to use UDP-over-TCP for this
    // since we're going to need to implement a rudimentary TCP layer inside the
    // tunnel anyways.
    //
    // If we used UDP-over-TCP, then we can rely on the host TCP stack to handle
    // the flow control and retries and the inner TCP layer can be really simple.
    fn open_wg_socket(&self) -> io::Result<UdpSocket> {
        match self.endpoint.as_ref().unwrap() {
            WgEndpoint::V4(addr) => {
                eprintln!("Opening IPv4 socket to: {}", addr);
                let sock = UdpSocket::bind((Ipv6Addr::UNSPECIFIED, 0))?;
                sock.connect(addr)?;
                Ok(sock)
            },
            WgEndpoint::V6(addr) => {
                eprintln!("Opening IPv6 socket to: {}", addr);
                let sock = UdpSocket::bind((Ipv6Addr::UNSPECIFIED, 0))?;
                sock.connect(addr)?;
                Ok(sock)
            },
            WgEndpoint::Hostname(host, port) => {
                let dest = format!("{host}:{port}");
                for addr in dest.as_str().to_socket_addrs()? {
                    let sock = match addr {
                        SocketAddr::V4(_) => UdpSocket::bind((Ipv4Addr::UNSPECIFIED, 0))?,
                        SocketAddr::V6(_) => UdpSocket::bind((Ipv6Addr::UNSPECIFIED, 0))?,
                    };
                    if sock.connect(addr).is_ok() {
                        eprintln!("Opening IPv4 socket to: {}", addr);
                        return Ok(sock);
                    }
                }
                Err(io::Error::other("Unable to resolve hostname"))
            },
        }
    }

    #[tokio::main(flavor = "current_thread")]
    pub async fn run(&self) -> io::Result<()> {
        // Ensure that we have enough configuration to continue
        if let Err(e) = self.validate() {
            eprintln!("invalid configuration: {e}");
            return Err(io::Error::new(io::ErrorKind::Other, e));
        }

        let listener = net::TcpListener::bind((Ipv4Addr::LOCALHOST, self.listen)).await?;
        eprintln!("Listening on {}", listener.local_addr()?);

        // Open a wireguard connection to the server.
        let config = WgTunnelConfig{
            private_key: self.key.unwrap(),
            public_key: self.pubkey.unwrap(),
            logger: self.pcap.clone(),
        };
        let sock = self.open_wg_socket()?;
        let mut tunnel = WgTunnel::new(sock, &config)?;
        tunnel.handshake().await?;

        let src = self.address.iter().map(|x| x.addr).collect();
        let dst = SocketAddr::new(self.gateway, self.port);
        let mut tcp = WgTcpStream::new(&src, &dst, tunnel.channel())?;
        tunnel.add_socket(&tcp.tuple)?;

        tcp.connect().await?;

        Ok(())
    }
}

fn main() -> ExitCode {
    let mut cli = Cli::parse();

    // Parse an optional wireguard config from stdin.
    if let Err(e) = cli.parse_wg_config(io::BufReader::new(io::stdin())) {
        eprintln!("error: failed to start obfuscator: {e}");
        return ExitCode::FAILURE;
    }

    if let Err(e) = cli.run() {
        eprintln!("{e}");
        return ExitCode::FAILURE;
    }

    ExitCode::SUCCESS
}
