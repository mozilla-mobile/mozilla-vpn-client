/* This Source Code Form is subject to the terms of the Mozilla Public
 * License, v. 2.0. If a copy of the MPL was not distributed with this
 * file, You can obtain one at http://mozilla.org/MPL/2.0/. */

use std::collections::VecDeque;

use tokio::sync::Notify;

use super::wgtcp::*;

pub(super) struct WgTcpBuffer {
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
