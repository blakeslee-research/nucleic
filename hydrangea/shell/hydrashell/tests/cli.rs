//! Regression tests for bash-compatible invocation shapes reaching the shipped
//! binary. bash keeps parsing short options after `-c` and takes the command
//! from the first operand, so `hydrashell -c -l <cmd>` must run `<cmd>` rather than
//! reject the invocation for a missing `-c` value.

use std::process::{Command, Output};

fn run(args: &[&str]) -> Output {
    Command::new(env!("CARGO_BIN_EXE_hydrashell"))
        .args(args)
        .output()
        .expect("spawn hydrashell")
}

fn stdout_of(args: &[&str]) -> String {
    let output = run(args);
    assert!(
        output.status.success(),
        "hydrashell {args:?} failed: {}",
        String::from_utf8_lossy(&output.stderr)
    );
    String::from_utf8_lossy(&output.stdout).into_owned()
}

#[test]
fn command_follows_short_flags_after_dash_c() {
    assert_eq!(
        stdout_of(&["--noprofile", "--norc", "-c", "-l", "echo hi"]),
        "hi\n"
    );
}

#[test]
fn command_follows_several_short_flags_after_dash_c() {
    assert_eq!(
        stdout_of(&["--noprofile", "--norc", "-c", "-e", "-u", "echo hi"]),
        "hi\n"
    );
}

#[test]
fn short_flags_after_dash_c_still_take_effect() {
    // `-u` is hoisted ahead of `-c`, so the unset expansion must still fail.
    let output = run(&["--noprofile", "--norc", "-c", "-u", "echo ${undefined_var}"]);
    assert!(!output.status.success());
}

#[test]
fn positional_args_survive_short_flags_after_dash_c() {
    assert_eq!(
        stdout_of(&["--noprofile", "--norc", "-c", "-l", "echo $0", "myzero"]),
        "myzero\n"
    );
}

#[test]
fn combined_dash_lc_still_works() {
    assert_eq!(stdout_of(&["--noprofile", "--norc", "-lc", "echo hi"]), "hi\n");
}

#[test]
fn dot_builtin_finds_git_setup_script_on_path() {
    let scratch = std::env::temp_dir().join(format!("hydrashell-dot-path-{}", std::process::id()));
    let path_dir = scratch.join("git-core");
    let work_dir = scratch.join("worktree");
    let _ = std::fs::remove_dir_all(&scratch);
    std::fs::create_dir_all(&path_dir).unwrap();
    std::fs::create_dir_all(&work_dir).unwrap();
    std::fs::write(
        path_dir.join("git-sh-setup"),
        "require_work_tree() { echo sourced-git-setup; }\n",
    )
    .unwrap();

    // git-subtree uses this exact shape: GIT_EXEC_PATH is prepended to PATH,
    // then the script says `. git-sh-setup` without a slash.
    let output = Command::new(env!("CARGO_BIN_EXE_hydrashell"))
        .args([
            "--noprofile",
            "--norc",
            "-c",
            ". git-sh-setup; require_work_tree",
        ])
        .env("PATH", &path_dir)
        .current_dir(&work_dir)
        .output()
        .expect("spawn hydrashell");

    let _ = std::fs::remove_dir_all(&scratch);
    assert!(
        output.status.success(),
        "hydrashell failed: {}",
        String::from_utf8_lossy(&output.stderr)
    );
    assert_eq!(
        String::from_utf8_lossy(&output.stdout),
        "sourced-git-setup\n"
    );
}
