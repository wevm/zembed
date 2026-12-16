//! Restrict synchronous library requests to a cell's explicit host capabilities.
use crate::{Call, Random, Tape, Value, json};
use std::{
    collections::BTreeMap,
    sync::{Arc, Mutex},
};

/// The private volume's answer to one virtual filesystem request, in base64 payloads.
pub(crate) type Workspace = Arc<dyn Fn(&Value) -> Option<Value> + Send + Sync>;

/// The private Node workspace of one cell. Only the listed roots reach `fs`.
#[derive(Default, Clone)]
pub(crate) struct Host {
    /// Virtual working directory. The guest defaults to `/work`.
    pub(crate) cwd: Option<String>,
    pub(crate) fs: Option<Workspace>,
    /// Absolute virtual roots for reads and directory listings.
    pub(crate) read: Vec<String>,
    /// Absolute virtual roots for changes, including both sides of a rename.
    pub(crate) write: Vec<String>,
}

/// Roots to intersect with a workspace's own. An omitted list keeps the workspace's roots.
#[cfg(feature = "node")]
#[derive(Debug, Default, Clone)]
pub(crate) struct Roots {
    pub(crate) read: Option<Vec<String>>,
    pub(crate) write: Option<Vec<String>>,
}

fn valid(path: &str) -> bool {
    path == "/"
        || (path.starts_with('/')
            && !path.contains(['\0', '\\'])
            && path
                .split('/')
                .skip(1)
                .all(|part| !matches!(part, "" | "." | "..")))
}

fn under(path: &str, root: &str) -> bool {
    root == "/" || path == root || path.strip_prefix(root).is_some_and(|s| s.starts_with('/'))
}

#[cfg(feature = "node")]
fn intersect(roots: Vec<String>, requested: Option<Vec<String>>) -> Vec<String> {
    let mut roots = roots;
    roots.retain(|root| valid(root));
    let Some(mut paths) = requested else {
        return roots;
    };
    paths.retain(|path| valid(path));
    let mut allowed: Vec<_> = roots
        .iter()
        .filter(|root| paths.iter().any(|path| under(root, path)))
        .cloned()
        .collect();
    allowed.extend(
        paths
            .into_iter()
            .filter(|path| roots.iter().any(|root| under(path, root))),
    );
    allowed
}

/// The native callback keeps provider policy separate from the private volume protocol.
#[derive(Clone, Default)]
pub(crate) struct Adapter {
    pub(crate) host: Host,
    /// The variables this cell's view keeps from the owner's environment.
    pub(crate) env: BTreeMap<String, String>,
    /// The sandbox's random source. Without one, crypto reads the system's entropy.
    pub(crate) random: Option<Random>,
    pub(crate) private: bool,
    /// Granted synchronous tools. A session turn that names its tools keeps only those.
    pub(crate) tools: Arc<crate::sandbox::SyncTools>,
    /// The deterministic cell's answers, which record and replay its synchronous tool calls.
    pub(crate) tape: Option<Arc<Mutex<Tape>>>,
}

impl Adapter {
    #[cfg(feature = "node")]
    pub(crate) fn restrict(mut self, roots: Roots) -> Self {
        let host = &mut self.host;
        host.read = intersect(std::mem::take(&mut host.read), roots.read);
        host.write = intersect(std::mem::take(&mut host.write), roots.write);
        self
    }

    // A reply wraps the value, so an action's own null stays distinct from a denial.
    fn tool(&self, input: Value) -> Option<Value> {
        let Value::Array(mut parts) = input else {
            return None;
        };
        if parts.len() != 3 {
            return None;
        }
        let value = parts.pop()?;
        let (tool, action) = (parts.first()?.as_str()?, parts.get(1)?.as_str()?);
        let handler = self.tools.get(tool)?.get(action)?;
        let Some(tape) = &self.tape else {
            return Some(match handler(value) {
                Ok(value) => json!({ "value": value }),
                Err(_) => json!({ "failed": true }),
            });
        };
        let call = Call::Tool {
            id: 0,
            tool: format!("{tool}.{action}"),
            input: value.clone(),
            omitted: false,
        };
        // A replay returns the recorded reply without running the action.
        if let Some(reply) = tape.lock().ok()?.replayed(&call) {
            return Some(reply);
        }
        // The action runs without the lock, and its answer follows any it recorded first.
        let answered = handler(value).ok();
        let reply = match &answered {
            Some(value) => json!({ "value": value }),
            None => json!({ "failed": true }),
        };
        tape.lock().ok()?.keep(call, answered);
        Some(reply)
    }

    pub(crate) fn answer(&self, request: &[u8], capacity: u32) -> Option<Vec<u8>> {
        let host = &self.host;
        let (op, input): (&str, Value) = serde_json::from_slice(request).ok()?;
        let reply = match op {
            "info" if input.is_null() => {
                let mut info = json!({"connected": host.fs.is_some(), "env": self.env});
                if self.private {
                    info.as_object_mut()?
                        .insert("append".into(), Value::Bool(true));
                }
                if let Some(cwd) = host.cwd.as_ref().filter(|path| valid(path)) {
                    info.as_object_mut()?.insert("cwd".into(), json!(cwd));
                }
                info
            }
            "fs" => host.workspace(&input)?,
            "tool" => self.tool(input)?,
            "bytes" => {
                let n = u32::try_from(input.as_u64()?).ok()?;
                if n > capacity / 2 {
                    return None;
                }
                let mut bytes = vec![0; n as usize];
                let filled = match &self.random {
                    Some(random) => (random.bytes)(&mut bytes),
                    None => crate::native::entropy(&mut bytes),
                };
                if !filled {
                    return None;
                }
                // Serialize the byte slice directly instead of allocating one Value per byte.
                return serde_json::to_vec(&bytes).ok();
            }
            _ => return None,
        };
        serde_json::to_vec(&reply).ok()
    }
}

impl Host {
    fn workspace(&self, input: &Value) -> Option<Value> {
        let fs = self.fs.as_ref()?;
        let op = input.get("op")?.as_str()?;
        let path = |key: &str| input.get(key)?.as_str();
        let writable =
            |p: &str| valid(p) && !under(p, "/tmp") && self.write.iter().any(|root| under(p, root));
        let allowed = match op {
            "read" | "list" => {
                let p = path("path")?;
                if !valid(p) || under(p, "/tmp") {
                    return None;
                }
                if !self.read.iter().any(|root| under(p, root)) {
                    if op == "read"
                        && self
                            .read
                            .iter()
                            .chain(&self.write)
                            .any(|root| under(root, p))
                    {
                        return Some(json!({"kind":"dir"}));
                    }
                    return Some(json!({"kind": "none", "entries": []}));
                }
                true
            }
            "write" | "append" | "mkdir" | "remove" | "chmod" | "chown" | "utimes" | "symlink" => {
                writable(path("path")?)
            }
            "rename" | "link" => writable(path("from")?) && writable(path("to")?),
            _ => false,
        };
        if allowed { fs(input) } else { None }
    }
}
