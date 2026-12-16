//! Send guest `fetch` requests through one host transport. The core checks each hop, including
//! every redirect, against the grants before the transport sees it.
use crate::ActionError;
use std::{future::Future, pin::Pin, sync::Arc};

/// One HTTPS GET. The transport sends it as is and never follows a redirect.
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct Request {
    /// An absolute `https` URL on a granted host.
    pub url: String,
}

/// The transport's answer to one hop.
#[derive(Clone, Debug, Default, PartialEq, Eq)]
pub struct Response {
    /// HTTP status code.
    pub status: u16,
    /// The `Location` header. The sandbox follows it only after a 301, 302, 303, 307 or 308.
    pub location: Option<String>,
    /// Response bytes. A body over 1 MiB rejects the request with `Limit`.
    pub body: Vec<u8>,
}

/// A transport's pending answer. Dropping it cancels the request.
pub type Sending = Pin<Box<dyn Future<Output = Result<Response, ActionError>> + Send>>;
pub(crate) type Transport = Arc<dyn Fn(Request) -> Sending + Send + Sync>;
