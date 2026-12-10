/* This Source Code Form is subject to the terms of the Mozilla Public
 * License, v. 2.0. If a copy of the MPL was not distributed with this
 * file, You can obtain one at http://mozilla.org/MPL/2.0/. */

use std::io;
use std::io::Write;
use std::fs::File;
use std::path::Path;
use std::time;

const PCAP_MAGIC: u32 = 0xA1B23C4D;
const PCAP_VERSION: u32 = (2u32 << 16) + 4u32;
const PCAP_SNAPLEN: u32 = 1u32 << 16;
const PCAP_LINKTYPE_RAW: u32 = 101;

const PCAP_FILE_HEADER_LEN: usize = 24;
const PCAP_PACKET_HEAER_LEN: usize = 16;

const PCAP_HEADER: [u32; PCAP_FILE_HEADER_LEN / 4] = [
    PCAP_MAGIC,
    PCAP_VERSION,
    0u32,
    0u32,
    PCAP_SNAPLEN,
    PCAP_LINKTYPE_RAW,
];

pub struct WgPcapLogger {
    file: File,
    epoch: time::Instant,
}

impl WgPcapLogger {
    pub fn create(path: &String) -> io::Result<Self> {
        let mut file = File::create(Path::new(path))?;
        for x in PCAP_HEADER {
            file.write(&x.to_be_bytes())?;
        }

        let diff = time::SystemTime::now()
            .duration_since(time::UNIX_EPOCH)
            .unwrap_or(time::Duration::ZERO);

        Ok(Self{
            file: file,
            epoch: time::Instant::now() - diff,
        })
    }
}

impl Write for WgPcapLogger {
    fn write(&mut self, packet: &[u8]) -> io::Result<usize> {
        let now = time::Instant::now().duration_since(self.epoch);
        let size = packet.len() as u32;
        let secs = now.as_secs() as u32;
        let mut header = [0u8; PCAP_PACKET_HEAER_LEN];
        header[0..4].copy_from_slice(&secs.to_be_bytes());
        header[4..8].copy_from_slice(&now.subsec_nanos().to_be_bytes());
        header[8..12].copy_from_slice(&size.to_be_bytes());
        header[12..16].copy_from_slice(&size.to_be_bytes());

        let ioslice = io::IoSlice::new(&header);
        self.file.write_vectored(&[ioslice, io::IoSlice::new(packet)])
    }

    fn flush(&mut self) -> io::Result<()> {
        self.file.flush()
    }
}
