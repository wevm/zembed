//! Run the pinned Nanocode hand_router judge without the other simulation scenarios.

use nanocode_code_mode::{ToolContext, ToolOutput};
use nanocode_hands::{
    Auto, Chunks, Fetch, GetError, HostFuture, PutError, Sha256Digest, Shell, Stored, Target,
    Workspace, decide,
};
use serde_json::{Value, json};
use std::{io, num::NonZeroUsize, process::ExitCode};

#[allow(dead_code)]
#[path = "../../../../nano/bin/nanocode-sim/src/handrouter.rs"]
mod handrouter;
#[allow(dead_code)]
#[path = "../../../../nano/bin/nanocode-sim/src/rng.rs"]
mod rng;

// Match workspacestack.rs's Bash contract and offline Python commands without execution.
const BASH: &str = "Bash";
const AUTO: Auto = Auto {
    shells: &[Shell {
        tool: BASH,
        script: "command",
    }],
};

struct Offline;

impl Workspace for Offline {
    fn runs(&self, tool: &str) -> bool {
        tool == BASH
    }

    fn has(&self, command: &str) -> bool {
        nanocode_shell::has(command.as_bytes(), false) || matches!(command, "python3" | "python")
    }

    fn run<'a>(
        &'a self,
        _: &'a str,
        _: &'a str,
        _: Value,
        _: ToolContext<'a>,
    ) -> HostFuture<'a, ToolOutput> {
        unreachable!("decide must not execute a script")
    }

    fn put<'a>(
        &'a self,
        _: &'a str,
        _: &'a str,
        _: Box<dyn Chunks + 'a>,
        _: Sha256Digest,
    ) -> HostFuture<'a, Result<Stored, PutError>> {
        unreachable!("decide must not write files")
    }

    fn get<'a>(
        &'a self,
        _: &'a str,
        _: &'a str,
        _: NonZeroUsize,
    ) -> HostFuture<'a, Result<Fetch<'a>, GetError>> {
        unreachable!("decide must not read files")
    }
}

fn main() -> ExitCode {
    let mut args = std::env::args().skip(1);
    match (args.next().as_deref(), args.next()) {
        (Some("classify"), None) => {
            let script = io::read_to_string(io::stdin()).expect("read one UTF-8 script");
            let input = json!({"command": script});
            match decide(None, BASH, &input, &AUTO, &Offline).target {
                Target::Workspace => println!("workspace"),
                Target::Hand(_) => println!("hand"),
            }
            return ExitCode::SUCCESS;
        }
        (None, None) => {}
        _ => {
            eprintln!("usage: hand-router [classify]");
            return ExitCode::FAILURE;
        }
    }

    let seeds = 0..16;
    let mutation = handrouter::HandRouterMutation::None;
    let mut totals = handrouter::HandRouterStats::default();
    let mut failed = 0;
    for seed in seeds.clone() {
        if let Some(error) = handrouter::judge(seed, mutation, true, true, &mut totals) {
            eprintln!("seed {seed}: {error}");
            failed += 1;
        }
    }
    let passed = seeds.end - seeds.start - failed;
    handrouter::report(&seeds, passed, failed, true, mutation, &totals)
}
