#!/usr/bin/env bash
# First-time setup for mina4mac: verify dependencies, install mods, configure game.
# This is the "guided intro" that replaces manual cloning/setup.
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "$SCRIPT_DIR/.." && pwd)"

. "$SCRIPT_DIR/mina4mac_env.sh"

color_red='\033[0;31m'
color_green='\033[0;32m'
color_yellow='\033[0;33m'
color_reset='\033[0m'

section() {
    echo -e "\n${color_yellow}==>${color_reset} $*"
}

success() {
    echo -e "${color_green}✓${color_reset} $*"
}

error() {
    echo -e "${color_red}✗${color_reset} $*"
}

warning() {
    echo -e "${color_yellow}⚠${color_reset} $*"
}

check_command() {
    if command -v "$1" >/dev/null 2>&1; then
        success "Found $1"
        return 0
    else
        error "$1 not found"
        return 1
    fi
}

check_homebrew_package() {
    local pkg="$1"
    local brew_pkg="$2"
    
    if brew list "$pkg" >/dev/null 2>&1; then
        success "$pkg is installed"
        return 0
    else
        warning "$pkg is not installed"
        echo "   To install: brew install $brew_pkg"
        return 1
    fi
}

main() {
    echo "mina4mac Setup"
    echo "=============="
    echo ""
    echo "This will verify your system meets the requirements for running mina4mac."
    echo ""
    
    local missing_deps=0
    
    # Check basic requirements
    section "Checking system dependencies"
    
    check_command "clang" || missing_deps=1
    check_command "make" || missing_deps=1
    check_command "git" || missing_deps=1
    check_command "curl" || missing_deps=1
    
    # Check Homebrew packages
    if ! command -v brew >/dev/null 2>&1; then
        warning "Homebrew is not installed (optional for dependency management)"
        echo "   Consider installing: /bin/bash -c \"\$(curl -fsSL https://raw.githubusercontent.com/Homebrew/install/HEAD/install.sh)\""
    else
        check_homebrew_package "sdl2" "libsdl2" || missing_deps=1
        check_homebrew_package "sdl2_mixer" "sdl2_mixer" || true  # Optional for audio
        check_homebrew_package "sdl2_ttf" "sdl2_ttf" || true      # Optional for fonts
    fi
    
    # Check Python (used for monitoring tools)
    if command -v python3 >/dev/null 2>&1; then
        success "Python 3 is installed"
    else
        warning "Python 3 is not installed (used for monitoring tools)"
    fi
    
    # Check game files
    section "Checking game files"
    
    if [ -d "$MINA4MAC_GAME_DIR" ]; then
        success "Game directory detected: $MINA4MAC_GAME_DIR"
        
        # Check for noita.exe
        if [ -f "$MINA4MAC_GAME_DIR/noita.exe" ]; then
            success "noita.exe found"
        else
            error "noita.exe not found in $MINA4MAC_GAME_DIR"
            missing_deps=1
        fi
    else
        error "Game directory not found: $MINA4MAC_GAME_DIR"
        echo ""
        echo "Please install Noita first:"
        echo "   $tools/install-game.sh --steam"
        echo "   or"
        echo "   $tools/install-game.sh --gog <file>"
        echo ""
        echo "Then run this setup again."
        exit 1
    fi
    
    # Save directory
    section "Directory setup"
    
    if [ -d "$MINA4MAC_SAVE" ]; then
        success "Save directory exists: $MINA4MAC_SAVE"
    else
        success "Save directory will be created on first run: $MINA4MAC_SAVE"
    fi
    
    # Create the mine4mac directory structure if needed
    if [ -d "$MINA4MAC_SAVE" ]; then
        local config_file="$MINA4MAC_SAVE/config.xml"
        if [ -f "$config_file" ]; then
            success "Configuration found: $config_file"
        else
            warning "No configuration found at $config_file"
            echo "   This is normal for a fresh install. Configuration will be created on first run."
        fi
    fi
    
    # Summary
    section "Setup complete"
    
    if [ $missing_deps -eq 0 ]; then
        success "All requirements satisfied! You can now run:"
        echo "   tools/build-all.sh          # Build the project"
        echo "   tools/run-noita.sh         # Run the game"
    else
        error "Some dependencies are missing. Please install them and try again."
        exit 1
    fi
    
    # Pointer to更进一步 commands
    echo ""
    echo "Next steps:"
    echo "   tools/mod-cli.sh install <mod-src>       Install a mod"
    echo "   tools/mod-cli.sh enable <mod> [preset]   Enable a mod"
    echo "   tools/mod-cli.sh list                   List installed mods"
    echo "   tools/perf-bench.sh <scene> <start帧>   Run performance benchmark"
    echo ""
    
    # Tutorial or quick-reference links
    echo "For detailed documentation:"
    echo "   tools/mod-cli.sh help                  # Mod cli help"
    echo "   tools/save-snapshot.sh --help          # Save management"
    echo "   tools/difftest.sh                    # Main entry point"
    echo ""
}

main "$@"