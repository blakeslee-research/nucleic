//! nash — the Nucleic agent shell (see docs/NASH.md).
//!
//! M0: a transparent embedding of the vendored brush shell, reusing its full
//! bash-compatible CLI (`-c`, scripts, stdin, set flags). The observation layer
//! (`nash-observe`) and the brush-core `Gate` patch land in M1; until then this
//! binary must behave byte-for-byte like upstream brush.

fn main() {
    // docs/NASH.md §2: let scripts/tests detect they are running under nash.
    // SAFETY: called before any other threads exist.
    unsafe { std::env::set_var("NUCLEIC_NASH", "1") };
    brush_shell::entry::run();
}
