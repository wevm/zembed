//! Builds runtime images from trusted setup scripts and checks them before a sandbox runs one.
use crate::native;
use crate::sandbox::HostError;

/// Options for [`build`].
#[derive(Debug, Clone, Default)]
pub struct BuildOptions {
    /// Trusted scripts that run once, in order, as sloppy-mode global code.
    pub scripts: Vec<String>,
    /// The setup heap in bytes. `None` takes the core's default of 64 MiB.
    pub memory_bytes: Option<u64>,
}

/// Run setup scripts once on this build's linked realm and return the result as an image.
/// Each sandbox that sets `JavaScriptOptions::image` starts every cell from it.
///
/// # Errors
/// Returns [`HostError::ImageSetup`] when a script throws, fails to parse, reads the clock or
/// `Math.random`, leaves a queued job or uses more than 100 million units of fuel. The core
/// returns [`HostError::Limit`] for a heap below 2 MiB or past the 32-bit offset range.
pub fn build(options: &BuildOptions) -> Result<Vec<u8>, HostError> {
    let scripts: Vec<&str> = options.scripts.iter().map(String::as_str).collect();
    native::build_image(options.memory_bytes, &scripts)?.map_err(HostError::ImageSetup)
}

/// Accept an image that [`build`] wrote for this build's realm and library.
///
/// # Errors
/// Returns [`HostError::InvalidImage`] for an image of another build or library, and for
/// damaged or truncated bytes.
pub fn validate(image: &[u8]) -> Result<(), HostError> {
    native::check_image(image)
}
