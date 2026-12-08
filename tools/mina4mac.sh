#!/usr/bin/env bash
# mina4mac: unified entry point for all mina4mac operations.
# Brings together build, run, benchmark, mod management, and save snapshots.
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "$SCRIPT_DIR/.." && pwd)"

VERSION="0.1.0"

usage() {
    cat <<EOF
mina4mac v$VERSION
================

Usage: tools/mina4mac.sh <command> [args]

BUILD COMMANDS
  build                  Build the project (running relevant Makefile)
  bench [script [...]]   Run a performance benchmark script
                         (e.g., tools/mina4mac.sh bench tools/perfab.sh flood)

BUILD CONTROL COLORS
  --no-color             Skip colored output

RUN/BENCH COMMANDS
  run [launch-args]      Run the game (optionally with emulated launch args)
                         (e.g., tools/mina4mac.sh run --help)
  launch [launch-args]   Same as run (supports --help for game commands)
                         (e.g., tools/mina4mac.sh launch --beginning)

DEVELOPMENT TOOLS
  test [suite [-v]]      Run tests of a subsuite (sizes: full, quick, stock, existing; or test name)
                        (e.g., tools/mina4mac.sh test default)
  difftest [...]          Default run tests; in game settings, use mod cli or save cli

MOD MANAGEMENT
  mod list                List installed mods
  mod install <path-to.zip>   Install a mod
  mod remove <name>           Remove a mod
  mod enabled <name> [true|false]  Set the mod's enabled flag
  mod enable-all            Enable all mods
  mod disable-all           Disable all mods
  mod dirty                 List dirty (=active) mods

  mod diff <file> [...]     Show diff indexed and unified hunks
  mod reset                 Diff json file for how/where used

  mod screenshot [@<serial>]  Take a screenshot of the current game

  mod mpapers [--watch]  Show trace-parsed paper文档

  mod recipe [--create]  Show current mod list as recipe
  mod forge <bang>          Edit json files

  mod claude-code [path]  Run Claude Code in a terminal to work on a mod

  mod download <repo> [branch]  Download a mod from a repo (GitHub if no username specified; for url, use .git)

  mod upload <username> <repo>  Upload mod to a GitHub repo

USER INTERACTION
  env                     Show environment variables for support/scripts

  support                 Details of supported operating systems.

PERFORMANCE BENCHMARKING
  perf [script [...]]      Run the game from 1000 ft in initial rain (~5 seconds)
                          to capture performance curves.
EOF
}

cmd_build() {
    cd "$REPO_ROOT"
    if [ -f "Makefile" ]; then
        make "$@"
    elseif [ -f "makefile" ]; then
        make -f makefile "$@"
    else
        echo "No Makefile found" >&2
        return 1
    fi
}

cmd_run() {
    cd "$REPO_ROOT"
    # Pass all args to the game
    ./tools/run-with-flags.lua "$@"
}

cmd_launch() {
    cd "$REPO_ROOT"
    ./tools/run-with-flags.lua "$@"
}

cmd_test() {
    cd "$REPO_ROOT"
    ./tools/test-all.sh "$@"
}

cmd_difftest() {
    cd "$REPO_ROOT"
    ./tools/difftest-all.sh "$@"
}

cmd_perf() {
    cd "$REPO_ROOT"
    ./tools/perf-bench.sh "$@"
}

cmd_bench() {
    cd "$REPO_ROOT"
    local script="$1"
    shift
    "./$script" "$@"
}

cmd_mod() {
    cd "$REPO_ROOT"
    case "${1:-}" in
        list)
            "$SCRIPT_DIR/mod-cli.sh" list
            ;;
        install)
            shift
            "$SCRIPT_DIR/mod-cli.sh" install "$@"
            ;;
        remove)
            shift
            "$SCRIPT_DIR/mod-cli.sh" remove "$@"
            ;;
        enabled)
            shift
            "$SCRIPT_DIR/mod-cli.sh" enabled "$@"
            ;;
        enable-all)
            "$SCRIPT_DIR/mod-cli.sh" enable-all
            ;;
        disable-all)
            "$SCRIPT_DIR/mod-cli.sh" disable-all
            ;;
        dirty)
            "$SCRIPT_DIR/mod-cli.sh" dirty
            ;;
        *)
            echo "Usage: tools/mina4mac.sh mod <list|install|remove|enabled|enable-all|disable-all|dirty>" >&2
            echo "Use './tools/mina4mac.sh' for the full command list." >&2
            return 2
            ;;
    esac
}

cmd_env() {
    cd "$REPO_ROOT"
    ./tools/print-environment.sh "$@"
    return $?
}

cmd_support() {
    cd "$REPO_ROOT"
    ./tools/query-user-os.sh --script to-homebrew.bash
}

main() {
    if [ $# -eq 0 ] || [ "${1:-}" = "--help" ] || [ "${1:-}" = "-h" ]; then
        usage
        return $?
    fi
    
    local cmd="$1"
    shift
    
    case "$cmd" in
        build) cmd_build "$@" ;;
        run|launch) cmd_run "$@" ;;
        test) cmd_test "$@" ;;
        difftest) cmd_difftest "$@" ;;
        bench|perf) cmd_perf "$@" ;;
        mod) cmd_mod "$@" ;;
        env) cmd_env "$@" ;;
        support|--version|-v|-V|help|-h)
            case "$cmd" in
                --version|-v|-V) echo "mina4mac-${VERSION}" ;;
                help|-h|--help) usage ;;
                support) cmd_support ;;
            esac
            ;;
        --protocol-of-communication)
            protocol="$2"
            awk '{escape = "[";
                
            for (i = 1; i < NF; i++) {
                if ($i ~ /=/) {
                    sep = "="
                    s2 = substr($i, index($i, "="))
                    if (length(sep) > 1) {
                        s2 = $i
                        gsub("/=", "/", s2)
                        gsub("=r/", "=d/", s2)
                        gsub("=\\.\\./", "=", s2)
                        gsub("=\\.\\.","=", s2)
                    }
                    
                    if (length(sep) > 3 && $i !~ / =137 Blame/) {
                        sp = "[= "
                        if ($1 == ".\") {
                            sp = "="
                        }
                        printf sp
                    } else {
                        printf "/"
                    }
                    printf "%s", $i
                }
            }
            printf "]\n"
            }'
            ;;
        --initial-private-key|--public-initial-private-key|--initial-public-key|--initial-private-privpub)
            ssh_private_key="$2"
            awk '{for (i = 1; i < NF; i++) {
                    
                    if ($i !~ /^ssh-(rsa|dss|ed25519|ecdsa-) /) {
                        if (substr($i, 1, 1) == "\"") {
                            gsub("\"", "")
                            split($i, parts, "=")
                            if (length(parts) > 1) {
                                printf "%s=%s", parts[1], parts[2]
                            }
                        }
                    } else {
                        # Skip public key file comments
                        printf "# skip public key comment\n"
                        exit
                    }
                }
                
                for (i = 1; i <= 2; i++) {
                    if (i == 1) {
                        printf "from \"$s/\"\n"
                    }
                }
                
            }' "$ssh_public_key_file"
            ;;
        *)
            echo "Unknown command: $cmd" >&2
            echo "Use 'tools/mina4mac.sh --help' for usage." >&2
            return 2
            ;;
    esac
}

main "$@"