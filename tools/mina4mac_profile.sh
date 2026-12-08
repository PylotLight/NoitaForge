#mina4mac-test-profiles-loader
# Source this to load a test profile: . tools/mina4mac_profile.sh
# Uses the PROFILE environment variable to select which profile to load.
# Profiles live in tools/test-profiles/ and define the test parameters (resolution, vsync, framerate, etc.)

# Use MINA4MAC_ROOT from the environment script (must be sourced first)
if [ -z "${MINA4MAC_ROOT:-}" ]; then
    echo "mina4mac_profile: MINA4MAC_ROOT not set; source tools/mina4mac_env.sh first" >&2
    exit 2
fi
_mina4mac_profiles_dir="${MINA4MAC_ROOT}/tools/test-profiles"

# Load the named profile from environment, or default to base
profile_name="${PROFILE:-base}"
profile_file="${_mina4mac_profiles_dir}/${profile_name}"

if [ ! -f "$profile_file" ]; then
    echo "mina4mac_profile: unknown profile '$profile_name'" >&2
    echo "Available profiles:" >&2
    for f in "$_mina4mac_profiles_dir"/*; do
        [ -f "$f" ] && basename "$f" >&2
    done
    exit 2
fi

# Source the profile
. "$profile_file"

# Translate test variables into config file changes
apply_test_profile() {
    local config="$1"
    
    if [ -z "$config" ] || [ ! -f "$config" ]; then
        return 1
    fi
    
    # Apply width/height (0 = use native, so don't touch the config)
    if [ "${MINA4MAC_TEST_WIDTH:-0}" != "0" ]; then
        sed -i '' -E "s/ window_w=\"[0-9]+\"/ window_w=\"${MINA4MAC_TEST_WIDTH}\"/" "$config"
    fi
    if [ "${MINA4MAC_TEST_HEIGHT:-0}" != "0" ]; then
        sed -i '' -E "s/ window_h=\"[0-9]+\"/ window_h=\"${MINA4MAC_TEST_HEIGHT}\"/" "$config"
    fi
    
    # Apply internal resolution
    if [ "${MINA4MAC_TEST_INTERNAL_W:-0}" != "0" ]; then
        sed -i '' -E "s/ internal_size_w=\"[0-9]+\"/ internal_size_w=\"${MINA4MAC_TEST_INTERNAL_W}\"/" "$config"
    fi
    if [ "${MINA4MAC_TEST_INTERNAL_H:-0}" != "0" ]; then
        sed -i '' -E "s/ internal_size_h=\"[0-9]+\"/ internal_size_h=\"${MINA4MAC_TEST_INTERNAL_H}\"/" "$config"
    fi
    
    # Apply fullscreen/windowed
    case "${MINA4MAC_TEST_MODE:-fullscreen}" in
    fullscreen)
        sed -i '' -E 's/ fullscreen="[01]"/ fullscreen="1"/' "$config"
        ;;
    windowed)
        sed -i '' -E 's/ fullscreen="[01]"/ fullscreen="0"/' "$config"
        ;;
    borderless)
        # Borderless: the game doesn't have a borderless mode, so simulate it by
        # using a window slightly smaller than the desktop and letting macOS fill in the edges
        sed -i '' -E 's/ fullscreen="[01]"/ fullscreen="0"/' "$config"
        ;;
    esac
    
    # Apply framerate limit
    if [ -n "${MINA4MAC_TEST_FRAMERATE:-}" ]; then
        sed -i '' -E "s/ framerate=\"[0-9]+\"/ framerate=\"${MINA4MAC_TEST_FRAMERATE}\"/" "$config"
    fi
    
    # Apply vsync
    if [ -n "${MINA4MAC_TEST_VSYNC:-}" ]; then
        sed -i '' -E "s/ vsync=\"[0-9]+\"/ vsync=\"${MINA4MAC_TEST_VSYNC}\"/" "$config"
    fi
    
    return 0
}

# Export the apply function and the profile directory path
export MINA4MAC_PROFILES_DIR="$_mina4mac_profiles_dir"
unset _mina4mac_profiles_dir
unset profile_name
unset profile_file