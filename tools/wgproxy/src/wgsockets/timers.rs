/* This Source Code Form is subject to the terms of the Mozilla Public
 * License, v. 2.0. If a copy of the MPL was not distributed with this
 * file, You can obtain one at http://mozilla.org/MPL/2.0/. */

use std::num::Wrapping;
use tokio::time::{sleep_until, Duration, Instant, Sleep};

use super::wgtcp::*;

// Algorithm constants from RFC 6298
const TCP_RTO_ALPHA: u32 = 8;
const TCP_RTO_BETA: u32 = 4;
const TCP_RTO_K: u32 = 4;
const TCP_RTO_G: Duration = Duration::from_millis(10);

const TCP_RTO_KEEPALIVE: Duration = Duration::from_secs(60);

const TCP_SEQ_ROLLOVER: Wrapping<u32> = Wrapping(1u32 << (u32::BITS - 1));
pub type WgTcpSeqno = Wrapping<u32>;

pub(self) struct WgTcpTimestamp {
    start: WgTcpSeqno,
    end: WgTcpSeqno,
    when: Instant,
}

impl WgTcpTimestamp {
    pub fn overlaps(&self, seq: WgTcpSeqno, len: usize) -> bool {
        let len = Wrapping(len as u32);
        if (seq - self.end) < TCP_SEQ_ROLLOVER {
            // starts after this segment ends.
            return false;
        }

        let end = seq + len;
        if (end - self.start) >= TCP_SEQ_ROLLOVER {
            // ends before this segment starts.
            return false;
        }
        true
    }

    pub fn contains(&self, seq: WgTcpSeqno) -> bool {
        if (self.start - seq) < TCP_SEQ_ROLLOVER {
            false
        } else {
            (self.end - seq) < TCP_SEQ_ROLLOVER
        }
    }
}

pub(super) struct WgTcpTimers {
    latest: WgTcpSeqno,
    timestamps: Vec<WgTcpTimestamp>,

    srtt: Duration,
    rttvar: Duration,

    keepalive: Instant,
}

impl WgTcpTimers {
    pub fn new(seq: u32) -> Self {
        Self{
            latest: Wrapping(seq.wrapping_sub(1)),
            timestamps: Vec::new(),
            srtt: Duration::ZERO,
            rttvar: Duration::ZERO,
            keepalive: Instant::now(),
        }
    }

    pub fn latest(&self) -> u32 {
        self.latest.0
    }

    pub fn send(&mut self, seq: u32, len: usize) {
        // Drop any timestamps this segment overlaps with.
        let seq = Wrapping(seq);
        let mut index: usize = 0;
        while index < self.timestamps.len() {
            let entry = self.timestamps.get(index).unwrap();
            if entry.overlaps(seq, len) {
                self.timestamps.remove(index);
            } else {
                index += 1;
            }
        }

        let end = seq + Wrapping(len as u32);
        let now = Instant::now();
        if (end - self.latest) < TCP_SEQ_ROLLOVER {
            // If this segment resends some data, only track acks that cover the
            // new data being sent.
            let start = if (seq - self.latest) < TCP_SEQ_ROLLOVER { seq } else { self.latest };
            self.timestamps.push(WgTcpTimestamp{
                start: start,
                end: end,
                when: Instant::now()
            });
            self.latest = end;
        }

        self.keepalive = now + TCP_RTO_KEEPALIVE;
    }

    pub fn update(&mut self, sample: Duration) {
        let sample = if sample < TCP_RTO_G { TCP_RTO_G } else { sample };

        if self.srtt < TCP_RTO_G {
            // Treat this as the initial sample.
            self.srtt = sample;
            self.rttvar = sample / 2;
        } else {
            // An additional sample
            let new_srtt = self.srtt * (TCP_RTO_ALPHA - 1) + sample;
            let new_rttvar = self.rttvar * (TCP_RTO_BETA - 1) + self.srtt.abs_diff(sample);
            self.srtt = new_srtt / TCP_RTO_ALPHA;
            self.rttvar = new_rttvar / TCP_RTO_BETA;
        }
    }

    fn rto(&self) -> Duration {
        if self.srtt < TCP_RTO_G {
            return Duration::from_secs(1);
        }
        let x = self.rttvar * TCP_RTO_K;
        self.srtt + if x > TCP_RTO_G { x } else { TCP_RTO_G }
    }

    pub fn ack(&mut self, seq: u32) {
        let mut index: usize = 0;
        let seq = Wrapping(seq);
        while index < self.timestamps.len() {
            let entry = self.timestamps.get(index).unwrap();
            eprintln!("tcp ack record {} -> {}", entry.start, entry.end, );
            if entry.contains(seq) {
                // Update the timeouts on receipt of a valid ack.
                let elapsed = Instant::now().duration_since(entry.when);
                eprintln!("tcp rtt {seq} -> {} msec", elapsed.as_millis());
                self.update(elapsed);
                self.timestamps.remove(index);
            } else if (entry.end - seq) < TCP_SEQ_ROLLOVER {
                // Drop timestamps that would be made invalid by this ack.
                self.timestamps.remove(index);
            } else {
                index += 1;
            }
        }
    }

    pub fn timeout(&self) -> Sleep {
        if let Some(entry) = self.timestamps.first() {
            sleep_until(entry.when + self.rto())
        } else {
            sleep_until(self.keepalive)
        }
    }
}
