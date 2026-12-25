# shellcheck shell=bash disable=SC2034  # NEXTEST and NEXTEST_TARGETED are read by the caller.
# to_nextest ARGS...: when ARGS is a `cargo test -p <crate> ...` call that cargo-nextest runs the
# same way, set NEXTEST to the equivalent `nextest run ...` arguments and return 0. Anything else
# returns 1 and leaves the call alone: no -p (bare `test --workspace` has its own script),
# --doc/--no-run/--benches (nextest skips doctests and has no plain build mode), --exact (nextest
# applies it only to filters after its own --, so a cargo-style call would match substrings), or an
# option this doesn't know. `--no-tests=warn` keeps cargo's exit 0 when a filter matches nothing.
# NEXTEST_TARGETED=1 when a target selector (--lib, --test, ...) is present: cargo test would then
# skip doctests too, so the caller only needs a doctest check when it is 0.
# Bash 3.2 safe (macOS /bin/bash): no mapfile, no empty "${a[@]}" under set -u.
to_nextest() {
  NEXTEST=()
  [ "${1:-}" = test ] || return 1
  shift
  local pre=() post=() package='' value
  NEXTEST_TARGETED=0
  while [ $# -gt 0 ]; do
    case $1 in
      --) shift; break ;;
      -p | --package | --bin | --test | --features | -F)
        [ $# -ge 2 ] || return 1
        case $1 in -p | --package) package=1 ;; --bin | --test) NEXTEST_TARGETED=1 ;; esac
        pre+=("$1" "$2"); shift ;;
      -p?* | --package=*) package=1; pre+=("$1") ;;
      --bin=* | --test=*) NEXTEST_TARGETED=1; pre+=("$1") ;;
      --features=*) pre+=("$1") ;;
      --lib | --bins | --tests) NEXTEST_TARGETED=1; pre+=("$1") ;;
      --all-features | --no-default-features | --release | --no-fail-fast) pre+=("$1") ;;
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
      --ignored | --include-ignored) post+=("$1") ;;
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

# has_doctests ROOT: whether any .rs file under ROOT/rust (outside target/) has a /// or //! code
# fence, or a doc = include_str!(...) attribute (which pulls in a file's content as the doc
# comment -- e.g. #![doc = include_str!("README.md")] -- and so may itself contain a code fence
# cargo test would run as a doctest), i.e. a doctest that plain cargo test would run and nextest
# would not.
has_doctests() {
  grep -rqE --include='*.rs' --exclude-dir=target \
    -e '^[[:space:]]*//[/!].*```' -e 'doc[[:space:]]*=[[:space:]]*include_str!' "$1/rust" 2>/dev/null
}

# args_look_secret ARGS...: true when any argument looks like a credential (see bin/rcargo's
# banner). One argument per line, so `^` anchors each argument, not only the first.
args_look_secret() {
  printf '%s\n' "$@" |
    grep -qiE 'token|pass|secret|cred|auth|bearer|api[-_]?key|private[-_]?key|://[^/]*@|login|^[[:alnum:]_]+=' ||
    printf '%s\n' "$@" |
    grep -qE '(^|[=:[:space:],]|-[[:upper:]]|(^|[=:[:space:],])-[[:lower:]])(gh[pousr]_|github_pat_|xox[a-z]-|xapp-|sk-|[sr]k_(live|test)_|glpat-|AKIA|ASIA|eyJ|AIza)'
}
