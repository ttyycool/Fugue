use anyhow::{anyhow, Result};
use parking_lot::Mutex;
use std::collections::HashMap;
use std::time::{Duration, Instant};

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct FeishuFrameHeader {
    pub key: String,
    pub value: String,
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct FeishuFrame {
    pub sequence_id: u64,
    pub log_id: u64,
    pub service: i32,
    pub method: i32,
    pub headers: Vec<FeishuFrameHeader>,
    pub payload_encoding: Option<String>,
    pub payload_type: Option<String>,
    pub payload: Option<Vec<u8>>,
    pub log_id_new: Option<String>,
}

impl FeishuFrame {
    pub fn header(&self, key: &str) -> Option<&str> {
        self.headers
            .iter()
            .find(|h| h.key == key)
            .map(|h| h.value.as_str())
    }

    pub fn set_header(&mut self, key: impl Into<String>, value: impl Into<String>) {
        let key = key.into();
        let value = value.into();
        if let Some(h) = self.headers.iter_mut().find(|h| h.key == key) {
            h.value = value;
        } else {
            self.headers.push(FeishuFrameHeader { key, value });
        }
    }

    pub fn encode(&self) -> Vec<u8> {
        let mut out = Vec::with_capacity(128);
        append_varint_field(1, self.sequence_id, &mut out);
        append_varint_field(2, self.log_id, &mut out);
        append_varint_field(3, self.service as i64 as u64, &mut out);
        append_varint_field(4, self.method as i64 as u64, &mut out);
        for h in &self.headers {
            let mut hb = Vec::with_capacity(h.key.len() + h.value.len() + 8);
            append_bytes_field(1, h.key.as_bytes(), &mut hb);
            append_bytes_field(2, h.value.as_bytes(), &mut hb);
            append_bytes_field(5, &hb, &mut out);
        }
        if let Some(ref pe) = self.payload_encoding {
            if !pe.is_empty() {
                append_bytes_field(6, pe.as_bytes(), &mut out);
            }
        }
        if let Some(ref pt) = self.payload_type {
            if !pt.is_empty() {
                append_bytes_field(7, pt.as_bytes(), &mut out);
            }
        }
        if let Some(ref p) = self.payload {
            if !p.is_empty() {
                append_bytes_field(8, p, &mut out);
            }
        }
        if let Some(ref lin) = self.log_id_new {
            if !lin.is_empty() {
                append_bytes_field(9, lin.as_bytes(), &mut out);
            }
        }
        out
    }

    pub fn decode(data: &[u8]) -> Result<Self> {
        let mut idx = 0usize;
        let mut seq_id: Option<u64> = None;
        let mut log_id: Option<u64> = None;
        let mut service: Option<i32> = None;
        let mut method: Option<i32> = None;
        let mut headers = Vec::new();
        let mut payload_encoding = None;
        let mut payload_type = None;
        let mut payload = None;
        let mut log_id_new = None;

        while idx < data.len() {
            let tag = read_varint(data, &mut idx)?;
            let field = tag >> 3;
            let wire = tag & 0x07;
            match (field, wire) {
                (1, 0) => seq_id = Some(read_varint(data, &mut idx)?),
                (2, 0) => log_id = Some(read_varint(data, &mut idx)?),
                (3, 0) => service = Some(read_varint(data, &mut idx)? as i64 as i32),
                (4, 0) => method = Some(read_varint(data, &mut idx)? as i64 as i32),
                (5, 2) => {
                    let slice = read_len_delimited(data, &mut idx)?;
                    headers.push(decode_header(slice)?);
                }
                (6, 2) => {
                    let slice = read_len_delimited(data, &mut idx)?;
                    payload_encoding = Some(String::from_utf8_lossy(slice).into_owned());
                }
                (7, 2) => {
                    let slice = read_len_delimited(data, &mut idx)?;
                    payload_type = Some(String::from_utf8_lossy(slice).into_owned());
                }
                (8, 2) => {
                    let slice = read_len_delimited(data, &mut idx)?;
                    payload = Some(slice.to_vec());
                }
                (9, 2) => {
                    let slice = read_len_delimited(data, &mut idx)?;
                    log_id_new = Some(String::from_utf8_lossy(slice).into_owned());
                }
                (_, w) => skip_field(w, data, &mut idx)?,
            }
        }

        Ok(Self {
            sequence_id: seq_id.ok_or_else(|| anyhow!("missing sequence_id"))?,
            log_id: log_id.ok_or_else(|| anyhow!("missing log_id"))?,
            service: service.ok_or_else(|| anyhow!("missing service"))?,
            method: method.ok_or_else(|| anyhow!("missing method"))?,
            headers,
            payload_encoding,
            payload_type,
            payload,
            log_id_new,
        })
    }
}

fn append_varint(mut v: u64, out: &mut Vec<u8>) {
    while v >= 0x80 {
        out.push(((v as u8) & 0x7F) | 0x80);
        v >>= 7;
    }
    out.push(v as u8);
}

fn append_varint_field(field: u64, v: u64, out: &mut Vec<u8>) {
    append_varint((field << 3) | 0, out);
    append_varint(v, out);
}

fn append_bytes_field(field: u64, bytes: &[u8], out: &mut Vec<u8>) {
    append_varint((field << 3) | 2, out);
    append_varint(bytes.len() as u64, out);
    out.extend_from_slice(bytes);
}

fn read_varint(data: &[u8], idx: &mut usize) -> Result<u64> {
    let mut result = 0u64;
    let mut shift = 0u32;
    while *idx < data.len() {
        let byte = data[*idx];
        *idx += 1;
        result |= ((byte & 0x7F) as u64) << shift;
        if byte & 0x80 == 0 {
            return Ok(result);
        }
        shift += 7;
        if shift >= 64 {
            return Err(anyhow!("varint overflow"));
        }
    }
    Err(anyhow!("unexpected EOF in varint"))
}

fn read_len_delimited<'a>(data: &'a [u8], idx: &mut usize) -> Result<&'a [u8]> {
    let len = read_varint(data, idx)? as usize;
    if *idx + len > data.len() {
        return Err(anyhow!("length-delimited field exceeds frame"));
    }
    let slice = &data[*idx..*idx + len];
    *idx += len;
    Ok(slice)
}

fn skip_field(wire: u64, data: &[u8], idx: &mut usize) -> Result<()> {
    match wire {
        0 => {
            let _ = read_varint(data, idx)?;
            Ok(())
        }
        1 => {
            if *idx + 8 > data.len() {
                return Err(anyhow!("truncated 64-bit field"));
            }
            *idx += 8;
            Ok(())
        }
        2 => {
            let _ = read_len_delimited(data, idx)?;
            Ok(())
        }
        5 => {
            if *idx + 4 > data.len() {
                return Err(anyhow!("truncated 32-bit field"));
            }
            *idx += 4;
            Ok(())
        }
        other => Err(anyhow!("unsupported protobuf wire type {other}")),
    }
}

fn decode_header(slice: &[u8]) -> Result<FeishuFrameHeader> {
    let mut idx = 0;
    let mut key = String::new();
    let mut value = String::new();
    while idx < slice.len() {
        let tag = read_varint(slice, &mut idx)?;
        match (tag >> 3, tag & 0x07) {
            (1, 2) => key = String::from_utf8_lossy(read_len_delimited(slice, &mut idx)?).into_owned(),
            (2, 2) => value = String::from_utf8_lossy(read_len_delimited(slice, &mut idx)?).into_owned(),
            (_, w) => skip_field(w, slice, &mut idx)?,
        }
    }
    Ok(FeishuFrameHeader { key, value })
}

struct FragmentEntry {
    parts: Vec<Option<Vec<u8>>>,
    received: usize,
    created: Instant,
}

pub struct FeishuFragmentAssembler {
    entries: Mutex<HashMap<String, FragmentEntry>>,
}

impl Default for FeishuFragmentAssembler {
    fn default() -> Self {
        Self {
            entries: Mutex::new(HashMap::new()),
        }
    }
}

impl FeishuFragmentAssembler {
    pub fn ingest(
        &self,
        message_id: Option<&str>,
        sum: usize,
        seq: usize,
        payload: Vec<u8>,
    ) -> Option<Vec<u8>> {
        if sum <= 1 {
            return Some(payload);
        }
        let msg_id = message_id?;
        if seq >= sum || sum > 64 {
            return None;
        }
        let mut map = self.entries.lock();
        let now = Instant::now();
        map.retain(|_, v| now.duration_since(v.created) < Duration::from_secs(30));

        let entry = map.entry(msg_id.to_string()).or_insert_with(|| FragmentEntry {
            parts: vec![None; sum],
            received: 0,
            created: now,
        });
        if entry.parts.len() != sum {
            return None;
        }
        if entry.parts[seq].is_none() {
            entry.parts[seq] = Some(payload);
            entry.received += 1;
        }
        if entry.received < sum {
            return None;
        }
        let completed = map.remove(msg_id)?;
        let mut combined = Vec::new();
        for part in completed.parts {
            combined.extend_from_slice(&part?);
        }
        Some(combined)
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn protobuf_frame_roundtrip() {
        let mut frame = FeishuFrame {
            sequence_id: 42,
            log_id: 1001,
            service: 3355,
            method: 1,
            headers: vec![
                FeishuFrameHeader {
                    key: "type".into(),
                    value: "event".into(),
                },
                FeishuFrameHeader {
                    key: "message_id".into(),
                    value: "msg-99".into(),
                },
            ],
            payload_encoding: Some("json".into()),
            payload_type: Some("im.message.receive_v1".into()),
            payload: Some(b"{\"hello\":\"feishu\"}".to_vec()),
            log_id_new: Some("log-abc".into()),
        };
        frame.set_header("biz_rt", "1");
        let encoded = frame.encode();
        let decoded = FeishuFrame::decode(&encoded).unwrap();
        assert_eq!(decoded, frame);
    }

    #[test]
    fn reassembles_multi_fragment_payload() {
        let asm = FeishuFragmentAssembler::default();
        assert!(asm.ingest(Some("m1"), 2, 1, b"world".to_vec()).is_none());
        let full = asm.ingest(Some("m1"), 2, 0, b"hello ".to_vec()).unwrap();
        assert_eq!(full, b"hello world");
    }
}
