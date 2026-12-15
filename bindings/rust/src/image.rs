//! Builds runtime images from trusted setup scripts and checks them before a sandbox runs one.
use crate::sandbox::HostError;
use crate::{Error, native};

/// Options for [`build`].
#[derive(Debug, Clone)]
pub struct BuildOptions {
    /// Trusted scripts that run once, in order, as sloppy-mode global code.
    pub scripts: Vec<String>,
    /// The setup heap in bytes. Defaults to 64 MiB.
    pub memory_bytes: u64,
}

impl Default for BuildOptions {
    fn default() -> Self {
        Self {
            scripts: Vec::new(),
            memory_bytes: 64 << 20,
        }
    }
}

/// Run setup scripts once on this build's linked realm and return the result as an image.
/// Each sandbox that sets `JavaScriptOptions::image` starts every cell from it.
///
/// # Errors
/// Returns [`HostError::ImageSetup`] when a script throws, fails to parse, reads the clock or
/// `Math.random`, leaves a queued job or uses more than 100 million units of fuel.
pub fn build(options: &BuildOptions) -> Result<Vec<u8>, HostError> {
    if options.memory_bytes < 2 << 20 || options.memory_bytes > u64::from(u32::MAX) {
        return Err(HostError::Limit);
    }
    let scripts: Vec<&str> = options.scripts.iter().map(String::as_str).collect();
    match native::build_image(options.memory_bytes, &scripts) {
        Ok(Ok(image)) => Ok(image),
        Ok(Err(message)) => Err(HostError::ImageSetup(message)),
        Err(Error::Limit) => Err(HostError::Limit),
        Err(error) => Err(HostError::Driver(error)),
    }
}

/// Accept an image that [`build`] wrote for this build's realm and library.
///
/// # Errors
/// Returns [`HostError::InvalidImage`] for an image of another build or library, and for
/// damaged or truncated bytes.
pub fn validate(image: &[u8]) -> Result<(), HostError> {
    match native::check_image(image) {
        Ok(true) => Ok(()),
        Ok(false) => Err(HostError::InvalidImage),
        Err(error) => Err(HostError::Driver(error)),
    }
}
