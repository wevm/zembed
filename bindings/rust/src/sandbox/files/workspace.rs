//! Serve the synchronous protocol of src/lib/host.js and src/lib/fs.js from a scoped volume.
use super::{FileType, Files, HostError, Mode};
use crate::{Grants, JavaScriptSandbox, Value, json, providers::Adapter};
use std::sync::Arc;

impl Files {
    // Fresh cells inherit filesystem policy, not environment, clocks or exchange providers.
    pub(in crate::sandbox) fn isolated_workspace(&self, source: &Adapter) -> Adapter {
        if self.access.is_none() && self.shared.lock().volume.is_some() {
            return Adapter::default();
        }
        if !source.private {
            // An external provider belongs to manual cells and sessions, never to fresh runs.
            return self.workspace(Adapter::default());
        }
        let adapter = Adapter {
            private: false,
            env: source.env.clone(),
            random: None,
            tools: std::sync::Arc::default(),
            host: JavaScriptSandbox {
                cwd: source.host.cwd.clone(),
                ..JavaScriptSandbox::default()
            },
        };
        // Rebind the session's roots to this branch, including its revocation checks.
        self.workspace(adapter).restrict(Grants {
            read: Some(source.host.read.clone()),
            write: Some(source.host.write.clone()),
            ..Grants::default()
        })
    }

    pub(in crate::sandbox) fn workspace(&self, mut adapter: Adapter) -> Adapter {
        let Some(access) = &self.access else {
            return adapter;
        };
        let host = &mut adapter.host;
        let roots = |s: &str| s.split_terminator('\0').map(str::to_owned).collect();
        if host.fs.is_some() {
            // A child may narrow an inherited session workspace but never widen its roots.
            if !self.branch.0.is_empty() {
                host.cwd = Some(access.cwd.clone());
                return adapter.restrict(Grants {
                    read: Some(roots(&access.read)),
                    write: Some(roots(&access.write)),
                    ..Grants::default()
                });
            }
            return adapter;
        }
        if host.cwd.is_none() || !self.branch.0.is_empty() {
            host.cwd = Some(access.cwd.clone());
        }
        host.read = roots(&access.read);
        host.write = roots(&access.write);
        let files = self.clone();
        host.fs = Some(Arc::new(move |input| files.answer(input)));
        adapter.private = true;
        adapter
    }

    fn answer(&self, input: &Value) -> Option<Value> {
        let path = |key: &str| input.get(key)?.as_str().map(str::as_bytes);
        let op = input.get("op")?.as_str()?;
        if op == "rename" {
            self.rename(path("from")?, path("to")?).ok()?;
            return Some(Value::Null);
        }
        let path = path("path")?;
        match op {
            "read" => match self.read_file(path, None) {
                Err(HostError::NotFound | HostError::NotDirectory) => {
                    return Some(json!({"kind":"none"}));
                }
                Err(HostError::IsDirectory) => return Some(json!({"kind":"dir"})),
                Ok(bytes) => return Some(json!({"kind":"file","data":encode(&bytes)?})),
                Err(_) => return None,
            },
            "list" => {
                let mut entries = Vec::new();
                for entry in self.readdir_with_file_types(path).ok()? {
                    let kind = if entry.kind == FileType::Directory {
                        "dir"
                    } else {
                        "file"
                    };
                    entries.push((String::from_utf8(entry.name).ok()?, kind));
                }
                return Some(json!({"entries":entries}));
            }
            "write" | "append" => {
                let bytes = decode(input.get("data")?.as_str()?)?;
                if op == "append" {
                    self.append_file(path, &bytes).ok()?;
                } else {
                    self.write_file(path, &bytes, Mode::Upsert).ok()?;
                }
            }
            "mkdir" => self.mkdir(path, true).ok()?,
            "remove" => self.rm(path, true, true).ok()?,
            _ => return None,
        }
        Some(Value::Null)
    }
}

const ALPHABET: &[u8; 64] = b"ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789+/";

fn encode(bytes: &[u8]) -> Option<String> {
    let mut out = String::with_capacity(bytes.len().div_ceil(3) * 4);
    for chunk in bytes.chunks(3) {
        let mut word = [0; 4];
        word.get_mut(..chunk.len())?.copy_from_slice(chunk);
        let bits = u32::from_be_bytes(word);
        for (i, shift) in [26, 20, 14, 8].into_iter().enumerate() {
            out.push(if i > chunk.len() {
                '='
            } else {
                char::from(*ALPHABET.get(((bits >> shift) & 63u32) as usize)?)
            });
        }
    }
    Some(out)
}

fn decode(data: &str) -> Option<Vec<u8>> {
    let body = data.trim_end_matches('=');
    if data.len() % 4 != 0 || data.len() - body.len() > 2 {
        return None;
    }
    let mut out = Vec::with_capacity(data.len() / 4 * 3);
    let mut bits = 0u16;
    let mut n = 0;
    for byte in body.bytes() {
        let value = match byte {
            b'A'..=b'Z' => byte - b'A',
            b'a'..=b'z' => byte - b'a' + 26,
            b'0'..=b'9' => byte - b'0' + 52,
            b'+' => 62,
            b'/' => 63,
            _ => return None,
        };
        bits = (bits << 6) | u16::from(value);
        n += 6;
        if n >= 8 {
            n -= 8;
            out.push(u8::try_from(bits >> n).ok()?);
            bits &= (1 << n) - 1;
        }
    }
    (bits == 0).then_some(out)
}
