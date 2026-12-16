//! Serve the synchronous protocol of src/lib/host.js and src/lib/fs.js from a scoped volume.
use super::{FileType, Files, HostError, Mode};
use crate::{
    Value, json,
    providers::{Adapter, Host, Roots},
};
use std::sync::Arc;

impl Files {
    // Fresh cells inherit filesystem policy, not environment or clocks.
    pub(in crate::sandbox) fn isolated_workspace(&self, source: &Adapter) -> Adapter {
        if self.access.is_none() && self.shared.lock().volume.is_some() {
            return Adapter::default();
        }
        if !source.private {
            return self.workspace(Adapter::default());
        }
        let adapter = Adapter {
            private: false,
            env: source.env.clone(),
            random: None,
            tools: std::sync::Arc::default(),
            tape: None,
            host: Host {
                cwd: source.host.cwd.clone(),
                ..Host::default()
            },
        };
        // Rebind the session's roots to this branch, including its revocation checks.
        self.workspace(adapter).restrict(Roots {
            read: Some(source.host.read.clone()),
            write: Some(source.host.write.clone()),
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
                return adapter.restrict(Roots {
                    read: Some(roots(&access.read)),
                    write: Some(roots(&access.write)),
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
        let number = |key: &str| input.get(key)?.as_f64();
        let id = |key: &str| u32::try_from(input.get(key)?.as_u64()?).ok();
        let op = input.get("op")?.as_str()?;
        // Writes stamp the cell's clock, so a deterministic cell repeats its file times.
        let mut files = self.clone();
        if let Some(time) = input.get("time") {
            files.time = Some(time.as_f64()?);
        }
        if op == "rename" || op == "link" {
            if op == "link" {
                files.link(path("from")?, path("to")?).ok()?;
            } else {
                files.rename(path("from")?, path("to")?).ok()?;
            }
            return Some(Value::Null);
        }
        let path = path("path")?;
        match op {
            "read" => return files.entry(path),
            "list" => {
                let mut entries = Vec::new();
                for entry in files.readdir_with_file_types(path).ok()? {
                    let kind = match entry.kind {
                        FileType::Directory => "dir",
                        FileType::Symlink => "link",
                        FileType::File => "file",
                    };
                    entries.push((String::from_utf8(entry.name).ok()?, kind));
                }
                return Some(json!({"entries":entries}));
            }
            "chmod" => files.chmod(path, id("mode")?).ok()?,
            "chown" => files.chown(path, id("uid")?, id("gid")?).ok()?,
            "utimes" => files
                .utimes(path, number("atime")?, number("mtime")?)
                .ok()?,
            "lutimes" => files
                .lutimes(path, number("atime")?, number("mtime")?)
                .ok()?,
            "symlink" => files
                .symlink(input.get("target")?.as_str()?.as_bytes(), path)
                .ok()?,
            "write" | "append" => {
                let bytes = decode(input.get("data")?.as_str()?)?;
                if op == "append" {
                    files.append_file(path, &bytes).ok()?;
                } else {
                    files.write_file(path, &bytes, Mode::Upsert).ok()?;
                }
            }
            "mkdir" => files.mkdir(path, true).ok()?,
            "remove" => files.rm(path, true, true).ok()?,
            _ => return None,
        }
        Some(Value::Null)
    }

    // Describe a path without following a final link: its kind, its metadata, and a file's
    // bytes or a link's target.
    fn entry(&self, path: &[u8]) -> Option<Value> {
        let stat = match self.lstat(path) {
            Err(HostError::NotFound | HostError::NotDirectory) => {
                return Some(json!({"kind":"none"}));
            }
            Err(_) => return None,
            Ok(stat) => stat,
        };
        let mut reply = json!({
            "mode": stat.mode, "uid": stat.uid, "gid": stat.gid, "nlink": stat.nlink,
            "atimeMs": stat.atime_ms, "mtimeMs": stat.mtime_ms, "ctimeMs": stat.ctime_ms,
            "birthtimeMs": stat.birthtime_ms,
        });
        let fields = reply.as_object_mut()?;
        match stat.kind {
            FileType::Directory => {
                fields.insert("kind".into(), json!("dir"));
            }
            FileType::Symlink => {
                let target = String::from_utf8(self.readlink(path).ok()?).ok()?;
                fields.insert("kind".into(), json!("link"));
                fields.insert("target".into(), json!(target));
            }
            FileType::File => {
                let bytes = self.read_file(path, None).ok()?;
                fields.insert("kind".into(), json!("file"));
                fields.insert("data".into(), json!(encode(&bytes)?));
            }
        }
        Some(reply)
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
