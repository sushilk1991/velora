//! `engine.sock` framing and commands (docs/ARCHITECTURE.md, "Wire protocol").
//!
//! Frame = `u32 length (LE) | u8 type | payload`; `length` counts the type
//! byte plus the payload.

use serde_json::{Map, Value};
use std::io::{self, Read, Write};

pub const SAMPLE_RATE: u32 = 16_000;
const FRAME_JSON: u8 = 0x01;
const FRAME_AUDIO: u8 = 0x02;
const MAX_FRAME_LEN: u32 = 32 * 1024 * 1024;

#[derive(Debug, Clone, PartialEq)]
pub enum Frame {
    Json(Vec<u8>),
    Audio(Vec<u8>),
    /// Well framed but of a type this engine does not know.
    Unknown(u8),
}

#[derive(Debug)]
pub enum ReadError {
    /// The peer closed the connection or it broke.
    Closed,
    /// Framing is out of step; nothing after this can be trusted.
    Desync(String),
}

pub fn read_frame(reader: &mut impl Read) -> Result<Frame, ReadError> {
    let mut header = [0u8; 4];
    reader.read_exact(&mut header).map_err(|_| ReadError::Closed)?;
    let length = u32::from_le_bytes(header);
    if !(1..=MAX_FRAME_LEN).contains(&length) {
        return Err(ReadError::Desync(format!("invalid frame length {length}")));
    }

    let mut kind = [0u8; 1];
    reader.read_exact(&mut kind).map_err(|_| ReadError::Closed)?;
    let mut payload = vec![0u8; length as usize - 1];
    reader.read_exact(&mut payload).map_err(|_| ReadError::Closed)?;

    Ok(match kind[0] {
        FRAME_JSON => Frame::Json(payload),
        FRAME_AUDIO => Frame::Audio(payload),
        other => Frame::Unknown(other),
    })
}

fn write_frame(writer: &mut impl Write, kind: u8, payload: &[u8]) -> io::Result<()> {
    let mut frame = Vec::with_capacity(payload.len() + 5);
    frame.extend_from_slice(&(payload.len() as u32 + 1).to_le_bytes());
    frame.push(kind);
    frame.extend_from_slice(payload);
    writer.write_all(&frame)
}

pub fn write_json(writer: &mut impl Write, value: &Value) -> io::Result<()> {
    write_frame(writer, FRAME_JSON, value.to_string().as_bytes())
}

pub fn write_audio(writer: &mut impl Write, samples: &[f32]) -> io::Result<()> {
    write_frame(writer, FRAME_AUDIO, &pcm_bytes(samples))
}

pub fn pcm_bytes(samples: &[f32]) -> Vec<u8> {
    samples.iter().flat_map(|sample| sample.to_le_bytes()).collect()
}

/// Decodes 16 kHz mono Float32 LE. Non-finite samples become silence.
pub fn pcm_samples(payload: &[u8]) -> Result<Vec<f32>, String> {
    if !payload.len().is_multiple_of(4) {
        return Err(format!("audio payload length {} not a multiple of 4", payload.len()));
    }
    Ok(payload
        .as_chunks::<4>()
        .0
        .iter()
        .map(|bytes| f32::from_le_bytes(*bytes))
        .map(|sample| if sample.is_finite() { sample } else { 0.0 })
        .collect())
}

#[derive(Debug, Clone, PartialEq)]
pub enum Command {
    Start { session: String, context: Map<String, Value> },
    Split { session: String, next: String },
    Stop { session: String, mode: Option<String> },
    Cancel { session: String },
    Interrupt { session: String },
    AckFinal { session: String },
    Ping,
    Warm,
    Status,
    ReloadConfig,
    DownloadStatus,
    /// A command the Python engine serves and Phase 1 does not.
    Unsupported { name: String, message: Map<String, Value> },
}

impl Command {
    pub fn parse(payload: &[u8]) -> Result<Command, String> {
        let value: Value = serde_json::from_slice(payload)
            .map_err(|error| format!("malformed control frame: {error}"))?;
        let Value::Object(message) = value else {
            return Err("malformed control frame: control frame is not a JSON object".into());
        };
        let text = |key: &str| message.get(key).and_then(Value::as_str).unwrap_or_default().to_owned();
        let name = text("cmd");
        let session = text("session");

        Ok(match name.as_str() {
            "start" => Command::Start {
                session,
                context: message.get("context").and_then(Value::as_object).cloned().unwrap_or_default(),
            },
            "split" => Command::Split { session, next: text("next_session") },
            "stop" => Command::Stop {
                session,
                mode: Some(text("mode").trim().to_owned()).filter(|mode| !mode.is_empty()),
            },
            "cancel" => Command::Cancel { session },
            "interrupt" => Command::Interrupt { session },
            "ack_final" => Command::AckFinal { session },
            "ping" => Command::Ping,
            "warm" => Command::Warm,
            "status" => Command::Status,
            "reload_config" => Command::ReloadConfig,
            "download_status" => Command::DownloadStatus,
            _ => Command::Unsupported { name, message },
        })
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use serde_json::json;

    #[test]
    fn frames_match_the_python_engine_byte_for_byte() {
        let mut bytes = Vec::new();
        write_json(&mut bytes, &json!({"cmd": "ping"})).unwrap();
        // struct.pack("<I", 1 + 14) + b"\x01" + b'{"cmd":"ping"}'
        assert_eq!(bytes, b"\x0f\x00\x00\x00\x01{\"cmd\":\"ping\"}");

        let mut audio = Vec::new();
        write_audio(&mut audio, &[1.0]).unwrap();
        assert_eq!(audio, b"\x05\x00\x00\x00\x02\x00\x00\x80\x3f");
    }

    #[test]
    fn frames_round_trip_and_report_truncation_and_desync() {
        let mut bytes = Vec::new();
        write_json(&mut bytes, &json!({"text": "héllo 👩‍👩‍👧"})).unwrap();
        write_audio(&mut bytes, &[0.5, -0.25]).unwrap();
        write_frame(&mut bytes, 9, b"later").unwrap();
        let mut reader = bytes.as_slice();
        let Ok(Frame::Json(payload)) = read_frame(&mut reader) else { panic!("json frame") };
        assert_eq!(serde_json::from_slice::<Value>(&payload).unwrap()["text"], "héllo 👩‍👩‍👧");
        let Ok(Frame::Audio(payload)) = read_frame(&mut reader) else { panic!("audio frame") };
        assert_eq!(pcm_samples(&payload).unwrap(), [0.5, -0.25]);
        assert!(matches!(read_frame(&mut reader), Ok(Frame::Unknown(9))));
        assert!(matches!(read_frame(&mut reader), Err(ReadError::Closed)));

        assert!(matches!(read_frame(&mut &bytes[..7]), Err(ReadError::Closed)));
        for length in [0u32, MAX_FRAME_LEN + 1] {
            let bad = length.to_le_bytes();
            assert!(matches!(read_frame(&mut bad.as_slice()), Err(ReadError::Desync(_))));
        }
    }

    #[test]
    fn audio_rejects_partial_samples_and_silences_non_finite_ones() {
        assert!(pcm_samples(&[0, 0, 0]).is_err());
        assert_eq!(pcm_samples(&pcm_bytes(&[f32::NAN, f32::INFINITY, 0.5])).unwrap(), [0.0, 0.0, 0.5]);
    }

    #[test]
    fn commands_parse_the_shapes_the_app_sends() {
        let parse = |value: Value| Command::parse(value.to_string().as_bytes()).unwrap();
        assert_eq!(
            parse(json!({"cmd": "stop", "session": "a", "mode": " Agent ", "entities": []})),
            Command::Stop { session: "a".into(), mode: Some("Agent".into()) });
        assert_eq!(
            parse(json!({"cmd": "split", "session": "a", "next_session": "b"})),
            Command::Split { session: "a".into(), next: "b".into() });
        let Command::Start { context, .. } = parse(json!({"cmd": "start", "session": "a", "context": null}))
        else { panic!("start") };
        assert!(context.is_empty());
        assert!(matches!(parse(json!({"cmd": "edit_text"})), Command::Unsupported { .. }));
        assert!(Command::parse(b"[1]").is_err());
        assert!(Command::parse(b"\xff").is_err());
    }
}
