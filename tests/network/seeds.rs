//! Drive the unmodified Nanocode 3bd6e6f9 judges with their simulated host and memory origin.

use std::process::ExitCode;

#[allow(dead_code)]
#[path = "../../../nano/bin/nanocode-sim/src/executor.rs"]
mod executor;
#[allow(dead_code)]
#[path = "../../../nano/bin/nanocode-sim/src/gitremote.rs"]
mod gitremote;
#[allow(dead_code)]
#[path = "../../../nano/bin/nanocode-sim/src/host.rs"]
mod host;
#[path = "../../../nano/bin/nanocode-sim/src/log.rs"]
mod log;
#[path = "../../../nano/bin/nanocode-sim/src/rng.rs"]
mod rng;
#[allow(dead_code)]
#[path = "../../../nano/bin/nanocode-sim/src/workspacecrash.rs"]
mod workspacecrash;

fn main() {
    log::install();
    host::install().expect("simulated platform");
    // Match the simulator's worker stack for the embedded runtimes.
    std::thread::Builder::new()
        .stack_size(64 << 20)
        .spawn(run)
        .unwrap()
        .join()
        .unwrap();
}

fn run() {
    use gitremote::GitRemoteMutation;
    use workspacecrash::WorkspaceCrashMutation;

    let seeds = 0..32;
    for mutation in [GitRemoteMutation::None, GitRemoteMutation::StaleTracking] {
        let mut totals = gitremote::GitRemoteStats::default();
        let mut failed = 0;
        for seed in seeds.clone() {
            if let Some(error) = gitremote::judge(seed, mutation, true, false, &mut totals) {
                assert_ne!(
                    mutation,
                    GitRemoteMutation::None,
                    "git_remote {seed}: {error}"
                );
                assert!(
                    error.contains("fetch left origin/main behind the server"),
                    "{seed}: {error}"
                );
                failed += 1;
            }
        }
        let passed = seeds.end - seeds.start - failed;
        if mutation == GitRemoteMutation::None {
            assert!(totals.pushes > 0);
            assert!(totals.rejected_pushes > 0);
        }
        let status = gitremote::report(&seeds, passed, failed, true, mutation, &totals);
        assert_eq!(status, ExitCode::SUCCESS);
    }
    for mutation in [
        WorkspaceCrashMutation::None,
        WorkspaceCrashMutation::TrackingRefTorn,
    ] {
        let mut totals = workspacecrash::WorkspaceCrashStats::default();
        let mut failed = 0;
        for seed in seeds.clone() {
            if let Some(error) = workspacecrash::judge(seed, mutation, true, false, &mut totals) {
                assert_ne!(
                    mutation,
                    WorkspaceCrashMutation::None,
                    "workspace_crash {seed}: {error}"
                );
                assert!(
                    error.contains("the remote-tracking ref of"),
                    "{seed}: {error}"
                );
                failed += 1;
            }
        }
        let passed = seeds.end - seeds.start - failed;
        if mutation == WorkspaceCrashMutation::None {
            assert_eq!(totals.points_push, passed);
        }
        let status = workspacecrash::report(&seeds, passed, failed, true, mutation, &totals);
        assert_eq!(status, ExitCode::SUCCESS);
    }
}
