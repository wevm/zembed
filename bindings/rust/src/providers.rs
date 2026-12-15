//! Restrict synchronous library requests to a cell's explicit host capabilities.
use crate::{Random, Value, json};
use std::{collections::BTreeMap, sync::Arc};

/// A workspace callback accepts a virtual filesystem request and returns its JSON reply.
/// The provider confines symlinks and directory entries to the virtual workspace.
/// File payloads use base64. Reads return `kind` and optional `data`, lists return `entries`.
pub type Workspace = Arc<dyn Fn(&Value) -> Option<Value> + Send + Sync>;

/// Private runtime providers. No provider reads the process environment or filesystem by default.
#[derive(Default, Clone)]
pub struct JavaScriptSandbox {
    /// Virtual working directory. The guest defaults to `/work`.
    pub cwd: Option<String>,
    /// Node workspace. Only the listed roots reach this callback.
    pub fs: Option<Workspace>,
    /// Absolute virtual roots for reads and directory listings.
    pub read: Vec<String>,
    /// Absolute virtual roots for changes, including both sides of a rename.
    pub write: Vec<String>,
    /// Synchronous string requests from a custom image. Return None to deny a request.
    pub exchange: Option<Exchange>,
}

/// A bounded request and reply on the synchronous image bridge.
pub type Exchange = Arc<dyn Fn(&str) -> Option<String> + Send + Sync>;

/// Restrictions on the runtime sandbox. An omitted field inherits the runtime grant.
#[derive(Debug, Default, Clone)]
pub struct Grants {
    /// Intersect the readable roots with these virtual paths.
    pub read: Option<Vec<String>>,
    /// Intersect the writable roots with these virtual paths.
    pub write: Option<Vec<String>>,
    /// False withholds the custom image exchange.
    pub exchange: Option<bool>,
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
    pub(crate) host: JavaScriptSandbox,
    /// The variables this cell's view keeps from the owner's environment.
    pub(crate) env: BTreeMap<String, String>,
    /// The sandbox's random source. Without one, crypto reads the system's entropy.
    pub(crate) random: Option<Random>,
    pub(crate) private: bool,
    /// Granted synchronous tools. A session turn that names its tools keeps only those.
    pub(crate) tools: Arc<crate::sandbox::SyncTools>,
}

impl Adapter {
    pub(crate) fn restrict(mut self, grants: Grants) -> Self {
        let host = &mut self.host;
        host.read = intersect(std::mem::take(&mut host.read), grants.read);
        host.write = intersect(std::mem::take(&mut host.write), grants.write);
        if grants.exchange == Some(false) {
            host.exchange = None;
        }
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
        let handler = self
            .tools
            .get(parts.first()?.as_str()?)?
            .get(parts.get(1)?.as_str()?)?;
        Some(match handler(value) {
            Ok(value) => json!({ "value": value }),
            Err(_) => json!({ "failed": true }),
        })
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
            "exchange" => Value::String(host.exchange.as_ref()?(input.as_str()?)?),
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

impl JavaScriptSandbox {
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
            "write" | "append" | "mkdir" | "remove" => writable(path("path")?),
            "rename" => writable(path("from")?) && writable(path("to")?),
            _ => false,
        };
        if allowed { fs(input) } else { None }
    }
}
