# to_nextest ARGS...: when ARGS is a `cargo test -p <crate> ...` call that cargo-nextest runs the
# same way, set NEXTEST to the equivalent `nextest run ...` arguments and return 0. Anything else
# returns 1 and leaves the call alone: no -p (bare `test --workspace` has its own script),
# --doc/--no-run/--benches (nextest skips doctests and has no plain build mode), or an option this
# doesn't know. `--no-tests=warn` keeps cargo's exit 0 when a filter matches nothing.
# Bash 3.2 safe (macOS /bin/bash): no mapfile, no empty "${a[@]}" under set -u.
to_nextest() {
  NEXTEST=()
  [ "${1:-}" = test ] || return 1
  shift
  local pre=() post=() package= value
  while [ $# -gt 0 ]; do
    case $1 in
      --) shift; break ;;
      -p | --package | --bin | --test | --features | -F)
        [ $# -ge 2 ] || return 1
        [ "$1" = -p ] || [ "$1" = --package ] && package=1
        pre+=("$1" "$2"); shift ;;
      -p?* | --package=*) package=1; pre+=("$1") ;;
      --bin=* | --test=* | --features=*) pre+=("$1") ;;
      --lib | --bins | --tests | --all-features | --no-default-features | --release | --no-fail-fast) pre+=("$1") ;;
      -j) [ $# -ge 2 ] || return 1; pre+=(--build-jobs "$2"); shift ;;
      -*) return 1 ;;
      *) pre+=("$1") ;;
    esac
    shift
  done
  [ -n "$package" ] || return 1
  while [ $# -gt 0 ]; do
    case $1 in
      --nocapture) pre+=(--no-capture) ;;
      --show-output) pre+=(--success-output immediate) ;;
      --test-threads) [ $# -ge 2 ] || return 1; pre+=(-j "$2"); shift ;;
      --test-threads=*) value=${1#--test-threads=}; pre+=(-j "$value") ;;
      --exact | --ignored | --include-ignored) post+=("$1") ;;
      --skip) [ $# -ge 2 ] || return 1; post+=("$1" "$2"); shift ;;
      -*) return 1 ;;
      *) pre+=("$1") ;;
    esac
    shift
  done
  NEXTEST=(nextest run --no-tests=warn "${pre[@]}")
  [ ${#post[@]} -eq 0 ] || NEXTEST+=(-- "${post[@]}")
  return 0
}
