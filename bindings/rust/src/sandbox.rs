//! Restrict synchronous library requests to a cell's explicit host capabilities.
use crate::{Value, json};
use std::{collections::BTreeMap, sync::Arc};

/// A workspace callback accepts a virtual filesystem request and returns its JSON reply.
/// The provider confines symlinks and directory entries to the virtual workspace.
/// File payloads use base64. Reads return `kind` and optional `data`, lists return `entries`.
pub type Workspace = Arc<dyn Fn(&Value) -> Option<Value> + Send + Sync>;

/// Clocks in milliseconds, independent of the host process's clock.
#[derive(Clone)]
pub struct Clock {
    /// Milliseconds since the Unix epoch.
    pub wall: Arc<dyn Fn() -> f64 + Send + Sync>,
    /// Milliseconds since a stable origin.
    pub monotonic: Arc<dyn Fn() -> f64 + Send + Sync>,
}

/// Private runtime providers. No provider reads the process environment or filesystem by default.
#[derive(Default, Clone)]
pub struct Providers {
    /// Virtual working directory. The guest defaults to `/work`.
    pub cwd: Option<String>,
    /// Explicit environment entries, never the process environment.
    pub env: BTreeMap<String, String>,
    /// Node workspace. Only the listed roots reach this callback.
    pub fs: Option<Workspace>,
    /// Optional wall and monotonic clock overrides.
    pub clock: Option<Clock>,
    /// Optional `Math.random` override. Values must fall in `[0, 1)`.
    pub random: Option<Arc<dyn Fn() -> f64 + Send + Sync>>,
    /// Fill a bounded buffer with random bytes. Return false on failure.
    pub bytes: Option<ByteSource>,
    /// Synchronous string requests from a custom image. Return None to deny a request.
    pub exchange: Option<Exchange>,
}

/// A bounded request and reply on the synchronous image bridge.
pub type Exchange = Arc<dyn Fn(&str) -> Option<String> + Send + Sync>;

/// A source of random bytes for web crypto and Node.
pub type ByteSource = Arc<dyn Fn(&mut [u8]) -> bool + Send + Sync>;

/// Restrictions on the runtime sandbox. An omitted field inherits the runtime grant.
#[derive(Debug, Default, Clone)]
pub struct Grants {
    /// Keep only these environment keys.
    pub env: Option<Vec<String>>,
    /// Intersect both workspace grants with these roots. Missing lists deny access.
    pub fs: Option<crate::os::files::Permissions>,
    /// False withholds the runtime clock provider.
    pub clock: Option<bool>,
    /// False withholds the runtime random number provider.
    pub random: Option<bool>,
    /// False withholds the runtime byte provider.
    pub bytes: Option<bool>,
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

#[derive(Default, Clone)]
pub(crate) struct Host {
    providers: Providers,
    read: Vec<String>,
    write: Vec<String>,
}

impl Host {
    pub(crate) fn bind(mut providers: Providers, permissions: &mut crate::os::Permissions) -> Self {
        providers
            .env
            .retain(|name, _| permissions.env.contains(name));
        if !permissions.exchange {
            providers.exchange = None;
        }
        let roots = permissions.fs.take().unwrap_or_default();
        Self {
            providers,
            read: roots.read,
            write: roots.write,
        }
    }

    pub(crate) fn restrict(&self, grants: Grants) -> Self {
        let mut host = self.clone();
        if let Some(names) = grants.env {
            host.providers.env.retain(|name, _| names.contains(name));
        }
        let (read, write) = grants
            .fs
            .map_or((None, None), |fs| (Some(fs.read), Some(fs.write)));
        host.read = intersect(host.read, read);
        host.write = intersect(host.write, write);
        if grants.clock == Some(false) {
            host.providers.clock = None;
        }
        if grants.random == Some(false) {
            host.providers.random = None;
        }
        if grants.bytes == Some(false) {
            host.providers.bytes = None;
        }
        if grants.exchange == Some(false) {
            host.providers.exchange = None;
        }
        host
    }

    pub(crate) fn answer(&self, request: &[u8], capacity: u32) -> Option<Vec<u8>> {
        let (op, input): (&str, Value) = serde_json::from_slice(request).ok()?;
        let reply = match op {
            "policy" if input.is_null() => json!({
                "clock": self.providers.clock.is_some(), "random": self.providers.random.is_some()
            }),
            "info" if input.is_null() => {
                let mut info =
                    json!({"connected": self.providers.fs.is_some(), "env": self.providers.env});
                if let Some(cwd) = self.providers.cwd.as_ref().filter(|path| valid(path)) {
                    info.as_object_mut()?.insert("cwd".into(), json!(cwd));
                }
                info
            }
            "fs" => self.workspace(&input)?,
            "exchange" => Value::String(self.providers.exchange.as_ref()?(input.as_str()?)?),
            "bytes" => {
                let fill = self.providers.bytes.as_ref()?;
                let n = u32::try_from(input.as_u64()?).ok()?;
                if n > capacity / 2 {
                    return None;
                }
                let mut bytes = vec![0; n as usize];
                if !fill(&mut bytes) {
                    return None;
                }
                // Serialize the byte slice directly instead of allocating one Value per byte.
                return serde_json::to_vec(&bytes).ok();
            }
            "wall" | "monotonic" | "random" if input.is_null() => {
                let number = match op {
                    "wall" => (self.providers.clock.as_ref()?.wall)(),
                    "monotonic" => (self.providers.clock.as_ref()?.monotonic)(),
                    _ => (self.providers.random.as_ref()?)(),
                };
                if op == "random" && !(0.0..1.0).contains(&number) {
                    return None;
                }
                Value::Number(serde_json::Number::from_f64(number)?)
            }
            _ => return None,
        };
        serde_json::to_vec(&reply).ok()
    }

    fn workspace(&self, input: &Value) -> Option<Value> {
        let fs = self.providers.fs.as_ref()?;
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
