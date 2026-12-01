# Source in every lane shell before cargo: sccache (already the rustc-wrapper in ~/.cargo/config.toml)
# caches every non-incremental crate, so deps compile once across all lane worktrees; line-tables-only
# debug info keeps each worktree's rust/target small. Tests that need rust/target/debug still find it.
export CARGO_INCREMENTAL=0
export CARGO_PROFILE_DEV_DEBUG=line-tables-only
export CARGO_PROFILE_TEST_DEBUG=line-tables-only
export CARGO_BUILD_JOBS=4
export CMAKE_BUILD_PARALLEL_LEVEL=1
