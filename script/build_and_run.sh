#!/usr/bin/env bash
set -euo pipefail

cd "$(dirname "${BASH_SOURCE[0]}")/.."
case "$(uname -s)" in
    Darwin) exec ./desktop/macos/script/build_and_run.sh "$@" ;;
    Linux) exec cargo run --locked --release --manifest-path desktop/linux/Cargo.toml -- "$@" ;;
    *) printf 'Nora Desktop supports macOS and Linux.\n' >&2; exit 1 ;;
esac
