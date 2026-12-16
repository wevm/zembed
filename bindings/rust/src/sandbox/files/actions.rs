//! Translate automatic guest file requests into the same guarded operations as the Rust API.
use super::{Commit, EditRequest, File, Files, HostError, Mode, Stat, Target, Version};
use crate::{Value, json};
use serde::Deserialize;
use std::{hash::BuildHasher, sync::Arc};

#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
struct Observation<'a> {
    path: &'a str,
    version: &'a str,
    whole: bool,
    start_byte: u32,
    end_byte: u32,
}

fn field<'a, T: Deserialize<'a>>(input: &'a Value, key: &str) -> Result<T, HostError> {
    T::deserialize(input.get(key).ok_or(HostError::Unsupported)?)
        .map_err(|_| HostError::Unsupported)
}

fn option<'a, T: Deserialize<'a>>(input: &'a Value, key: &str, default: T) -> Result<T, HostError> {
    if input.get(key).is_some() {
        field(input, key)
    } else {
        Ok(default)
    }
}

fn name(bytes: Vec<u8>) -> Result<String, HostError> {
    String::from_utf8(bytes).map_err(|_| HostError::InvalidPath)
}

// Guests read Node's `Stats` names, which every host writes in this order.
fn stats(stat: &Stat) -> Value {
    json!({
        "atimeMs": stat.atime_ms,
        "birthtimeMs": stat.birthtime_ms,
        "ctimeMs": stat.ctime_ms,
        "gid": stat.gid,
        "mode": stat.mode,
        "mtimeMs": stat.mtime_ms,
        "nlink": stat.nlink,
        "size": stat.size,
        "type": stat.kind,
        "uid": stat.uid,
    })
}

fn names(bytes: Vec<Vec<u8>>) -> Result<Value, HostError> {
    bytes
        .into_iter()
        .map(|s| name(s).map(Value::String))
        .collect::<Result<_, _>>()
        .map(Value::Array)
}

impl Files {
    pub(in crate::sandbox) fn allows(action: &str) -> bool {
        matches!(
            action,
            "fs.readText"
                | "fs.writeText"
                | "fs.edit"
                | "fs.readFile"
                | "fs.writeFile"
                | "fs.appendFile"
                | "fs.mkdir"
                | "fs.readdir"
                | "fs.stat"
                | "fs.access"
                | "fs.rm"
                | "fs.rmdir"
                | "fs.unlink"
                | "fs.realpath"
                | "fs.mkdtemp"
                | "fs.glob"
                | "fs.copyFile"
                | "fs.cp"
                | "fs.rename"
                | "fs.truncate"
                | "fs.chmod"
                | "fs.chown"
                | "fs.link"
                | "fs.lstat"
                | "fs.lutimes"
                | "fs.readlink"
                | "fs.symlink"
                | "fs.utimes"
        )
    }

    // A version distinguishes machines without exposing a pointer. It grants no authority.
    fn token(&self, revision: u32) -> String {
        match self.incarnation {
            Some(id) => format!("{:032x}:{revision}", u128::from_be_bytes(id)),
            None => format!(
                "{:016x}{:016x}:{revision}",
                self.shared.binding.hash_one(0u8),
                self.shared.binding.hash_one(1u8)
            ),
        }
    }

    fn observed(&self, input: &Value) -> Result<File, HostError> {
        if input.get("path").is_some() {
            return Err(HostError::Unsupported);
        }
        let file: Observation = field(input, "file")?;
        let revision = file
            .version
            .split_once(':')
            .and_then(|(_, n)| n.parse::<u32>().ok())
            .filter(|&n| file.version == self.token(n))
            .unwrap_or(0);
        Ok(File {
            path: file.path.into(),
            version: Version {
                machine: Arc::downgrade(&self.shared),
                incarnation: self.incarnation,
                revision,
            },
            whole: file.whole,
            start_byte: file.start_byte,
            end_byte: file.end_byte,
        })
    }

    fn text_action(&self, action: &str, input: &Value) -> Result<Value, HostError> {
        let commit = match action {
            "fs.readText" => {
                let lines = (
                    option(input, "startLine", 1)?,
                    option(input, "lineCount", u32::MAX)?,
                );
                let read = self.read_text(field(input, "path")?, Some(lines))?;
                let file = read.file;
                return Ok(json!({"file":{
                    "path":file.path, "version":self.token(file.version.revision),
                    "whole":file.whole, "startByte":file.start_byte, "endByte":file.end_byte
                }, "lineCount":read.line_count, "startLine":read.start_line,
                "text":read.text, "truncated":read.truncated}));
            }
            "fs.writeText" => {
                let file;
                let target = if input.get("file").is_some() {
                    file = self.observed(input)?;
                    Target::File(&file)
                } else {
                    Target::Path(field(input, "path")?)
                };
                self.write_text(target, field(input, "text")?)?
            }
            "fs.edit" => {
                let retry = if let Some(request) = input.get("request") {
                    Some(EditRequest {
                        stream: field(request, "stream")?,
                        sequence: field(request, "sequence")?,
                    })
                } else {
                    None
                };
                self.edit_with_request(
                    &self.observed(input)?,
                    field(input, "oldText")?,
                    field(input, "newText")?,
                    option(input, "replaceAll", false)?,
                    retry,
                )?
            }
            _ => return Err(HostError::Unsupported),
        };
        let status = match commit {
            Commit::Committed { .. } => "committed",
            Commit::Conflict => "conflict",
            Commit::Ambiguous => "ambiguous",
            Commit::NoMatch => "no-match",
        };
        Ok(json!({"status":status}))
    }

    fn write_data(&self, action: &str, path: &[u8], input: &Value) -> Result<Value, HostError> {
        let bytes: Vec<u8>;
        let data = if let Some(text) = input.get("data").and_then(Value::as_str) {
            text.as_bytes()
        } else {
            bytes = field(input, "data")?;
            &bytes
        };
        let mode = match option(input, "mode", "upsert")? {
            "create" => Mode::Create,
            "replace" => Mode::Replace,
            "upsert" => Mode::Upsert,
            _ => return Err(HostError::Unsupported),
        };
        let default = if action == "fs.appendFile" { "a" } else { "w" };
        let result = match option(input, "flag", default)? {
            "a" | "a+" => self.append_file(path, data)?,
            "wx" | "wx+" | "ax" | "ax+" => self.write_file(path, data, Mode::Create)?,
            "w" | "w+" => self.write_file(path, data, mode)?,
            _ => return Err(HostError::Unsupported),
        };
        if result == Commit::Conflict {
            return Err(HostError::Exists);
        }
        Ok(Value::Null)
    }

    pub(in crate::sandbox) fn action(
        &self,
        action: &str,
        input: &Value,
    ) -> Result<Value, HostError> {
        if matches!(action, "fs.readText" | "fs.writeText" | "fs.edit") {
            return self.text_action(action, input);
        }
        let path = field::<&str>(input, "path")?.as_bytes();
        let dest = || field::<&str>(input, "dest").map(str::as_bytes);
        let recursive = option(input, "recursive", false)?;
        match action {
            "fs.readFile" => {
                let range = if let Some(r) = input.get("range") {
                    Some((field(r, "offset")?, field(r, "length")?))
                } else {
                    None
                };
                return match option(input, "encoding", None::<&str>)? {
                    Some("utf8" | "utf-8") => {
                        Ok(Value::String(Self::decode(self.read_file(path, range)?)))
                    }
                    None | Some("buffer") => Ok(json!(self.read_file(path, range)?)),
                    _ => Err(HostError::Unsupported),
                };
            }
            "fs.writeFile" | "fs.appendFile" => return self.write_data(action, path, input),
            "fs.stat" => return Ok(stats(&self.stat(path)?)),
            "fs.lstat" => return Ok(stats(&self.lstat(path)?)),
            "fs.readlink" => return Ok(Value::String(Self::decode(self.readlink(path)?))),
            "fs.chmod" => self.chmod(path, field(input, "mode")?)?,
            "fs.chown" => self.chown(path, field(input, "uid")?, field(input, "gid")?)?,
            "fs.link" => self.link(path, dest()?)?,
            "fs.symlink" => self.symlink(field::<&str>(input, "target")?.as_bytes(), path)?,
            // Node's numeric times count seconds.
            "fs.utimes" => self.utimes(
                path,
                field::<f64>(input, "atime")? * 1000.0,
                field::<f64>(input, "mtime")? * 1000.0,
            )?,
            "fs.lutimes" => self.lutimes(
                path,
                field::<f64>(input, "atime")? * 1000.0,
                field::<f64>(input, "mtime")? * 1000.0,
            )?,
            "fs.readdir" if option(input, "withFileTypes", false)? => {
                let mut entries = Vec::new();
                for entry in self.readdir_with_file_types(path)? {
                    entries.push(json!({"name":name(entry.name)?,"type":entry.kind}));
                }
                return Ok(Value::Array(entries));
            }
            "fs.readdir" => return names(self.readdir(path)?),
            "fs.glob" => return names(self.glob(path)?),
            "fs.realpath" => return Ok(Value::String(name(self.realpath(path)?)?)),
            "fs.mkdtemp" => return Ok(Value::String(name(self.mkdtemp(path)?)?)),
            "fs.access" => self.access(path)?,
            "fs.mkdir" => self.mkdir(path, recursive)?,
            "fs.rename" => self.rename(path, dest()?)?,
            "fs.copyFile" => self.copy_file(
                path,
                dest()?,
                option(input, "exclusive", false)? || option(input, "mode", 0u32)? & 1 != 0,
            )?,
            "fs.cp" => self.cp(path, dest()?, recursive, option(input, "force", true)?)?,
            "fs.truncate" => self.truncate(path, option(input, "length", 0)?)?,
            "fs.rm" => self.rm(path, recursive, option(input, "force", false)?)?,
            "fs.rmdir" => self.rmdir(path, recursive)?,
            "fs.unlink" => self.unlink(path)?,
            _ => return Err(HostError::Unsupported),
        }
        Ok(Value::Null)
    }
}
