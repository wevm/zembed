//! Build, validate and start sandboxes from runtime images through the public `image` module.
#[path = "support.test.rs"]
mod support;

use std::sync::Arc;
use support::wait;
use zembed::{Output, Sandbox, SessionOptions, image, sandbox};

#[test]
fn runtime_images_start_every_cell_from_setup() -> Result<(), Box<dyn std::error::Error>> {
    let ledger = "(() => { let total = 5; globalThis.ledger = { add: (n) => total += n } })()";
    let bytes = image::build(&image::BuildOptions {
        scripts: vec![ledger.into(), "globalThis.rate = 2".into()],
        ..Default::default()
    })?;
    image::validate(&bytes)?;
    let shared: Arc<[u8]> = bytes.clone().into();
    let sandbox = Sandbox::with_tool(sandbox::JavaScriptOptions {
        image: Some(Arc::clone(&shared)),
        ..Default::default()
    })?;
    // Each fresh run and child starts at the setup state, so the totals never accumulate.
    let text = |run: zembed::Run| run.output;
    for _ in 0..2 {
        let run = wait(sandbox.js.exec("text(ledger.add(7) * rate)"))?;
        assert_eq!(text(run), [Output::Text("24".into())]);
    }
    let child = "const c = await tools.js.exec('text(ledger.add(1))'); text(c.output[0].text)";
    assert_eq!(
        text(wait(sandbox.js.exec(child))?),
        [Output::Text("6".into())]
    );
    let mut session = sandbox.js.session().create(SessionOptions::default())?;
    assert_eq!(
        text(wait(session.exec("text(ledger.add(1))"))?),
        [Output::Text("6".into())]
    );
    assert_eq!(
        text(wait(session.exec("text(ledger.add(1))"))?),
        [Output::Text("7".into())]
    );
    let snapshot = session.snapshot()?;
    let mut restored = sandbox.js.session().restore(&snapshot)?;
    assert_eq!(
        text(wait(restored.exec("text(ledger.add(1))"))?),
        [Output::Text("8".into())]
    );
    // A sandbox on another image refuses the checkpoint as stale, not as damaged bytes.
    let plain = Sandbox::with_tool(sandbox::JavaScriptOptions::default())?;
    assert!(matches!(
        plain.js.session().restore(&snapshot),
        Err(zembed::Error::StaleSnapshot(_))
    ));
    assert!(matches!(
        plain.js.session().restore(b"not a snapshot"),
        Err(zembed::Error::Restore)
    ));
    Ok(())
}

#[test]
fn damaged_images_and_impure_setup_are_refused() -> Result<(), Box<dyn std::error::Error>> {
    let bytes = image::build(&image::BuildOptions::default())?;
    // The last byte belongs to the heap checksum.
    let mut damaged = bytes.clone();
    if let Some(last) = damaged.last_mut() {
        *last ^= 1;
    }
    let truncated = bytes.get(..bytes.len() - 16).ok_or("short image")?;
    for bad in [damaged.as_slice(), truncated, &[0_u8; 4]] {
        assert_eq!(image::validate(bad), Err(sandbox::HostError::InvalidImage));
        let created = Sandbox::with_tool(sandbox::JavaScriptOptions {
            image: Some(bad.into()),
            ..Default::default()
        });
        assert!(matches!(created, Err(sandbox::HostError::InvalidImage)));
    }
    for (script, name) in [
        ("Date.now()", "ClockDuringSetup: "),
        ("Math.random()", "RandomDuringSetup: "),
        ("Promise.resolve().then(() => {})", "PendingJobs: "),
        ("throw new Error('no ledger')", "ScriptFailed: no ledger"),
        ("let = ;", "InvalidScript: "),
        ("for (;;) {}", "SetupFuelExhausted: "),
    ] {
        let failed = image::build(&image::BuildOptions {
            scripts: vec![script.into()],
            ..Default::default()
        });
        assert!(
            matches!(&failed, Err(sandbox::HostError::ImageSetup(text)) if text.starts_with(name)),
            "{script}: {failed:?}"
        );
    }
    // The setup heap is bounded on both sides: 2 MiB and the 32-bit offset range.
    for memory_bytes in [(2 << 20) - 1, u64::from(u32::MAX) + 1] {
        let refused = image::build(&image::BuildOptions {
            scripts: Vec::new(),
            memory_bytes: Some(memory_bytes),
        });
        assert_eq!(refused, Err(sandbox::HostError::Limit));
    }
    Ok(())
}

#[cfg(feature = "intl")]
#[test]
fn runtime_images_add_a_locale_beyond_the_default() -> Result<(), Box<dyn std::error::Error>> {
    // The linked Intl image formats English. A locale script adds German to a runtime image.
    let bytes = image::build(&image::BuildOptions {
        scripts: vec![include_str!("../../../src/lib/intl/locales/de.js").into()],
        ..Default::default()
    })?;
    let german = Sandbox::with_tool(sandbox::JavaScriptOptions {
        image: Some(bytes.into()),
        ..Default::default()
    })?;
    let english = Sandbox::with_tool(sandbox::JavaScriptOptions::default())?;
    // Expected values follow ECMA-402 and CLDR's de data: phonebook order sorts ä as ae. The
    // English sandbox sorts by the root order, ä before ad.
    let probe = "const utc = { timeZone: 'UTC', dateStyle: 'long' }
      text([new Intl.NumberFormat('de-DE').format(1234.5),
        new Intl.DateTimeFormat('de-DE', utc).format(0),
        ['ä', 'ad'].sort(new Intl.Collator('de-DE-u-co-phonebk').compare).join(),
        Intl.DateTimeFormat.supportedLocalesOf('de-DE').length].join('|'))";
    assert_eq!(
        wait(german.js.exec(probe))?.output,
        [Output::Text("1.234,5|1. Januar 1970|ad,ä|1".into())]
    );
    assert_eq!(
        wait(english.js.exec(probe))?.output,
        [Output::Text("1,234.5|January 1, 1970|ä,ad|0".into())]
    );
    Ok(())
}
