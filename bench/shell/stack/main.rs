//! Run Nanocode 3bd6e6f9's workspace_stack without unrelated simulator scenarios.
#![allow(dead_code)]

mod rng {
    include!(concat!(env!("SIM"), "/rng.rs"));
}
mod executor {
    include!(concat!(env!("SIM"), "/executor.rs"));
}
mod host {
    include!(concat!(env!("SIM"), "/host.rs"));
}
mod stack {
    // Match the re-export in crates/nanocode/src/lib.rs without its SQLite dependency.
    mod nanocode {
        pub use nanocode_backend_claude as claude;
    }
    include!(concat!(env!("SIM"), "/workspacestack.rs"));
}

fn main() -> std::process::ExitCode {
    host::install().expect("install the simulated platform");
    let seeds = 0..16;
    let mutation = stack::WorkspaceStackMutation::None;
    let mut totals = stack::WorkspaceStackStats::default();
    let mut failed = 0;
    for seed in seeds.clone() {
        if let Some(error) = stack::judge(seed, mutation, true, true, &mut totals) {
            eprintln!("seed {seed}: {error}");
            failed += 1;
        }
    }
    stack::report(&seeds, seeds.end - failed, failed, true, mutation, &totals)
}
