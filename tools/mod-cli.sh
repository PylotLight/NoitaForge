#!/usr/bin/env bash
# Mod management: copy mod directories into the game, flip their enabled flag in each
# save slot's mod_config.xml, and keep named presets of the on/off set.
#
# The on/off flags live per save slot: <save dir>/save<N>/mod_config.xml holds one
# <Mod enabled="[01]" name="..." ...> element per mod (attribute order: enabled first,
# then name, as the game writes them). save_shared/config.xml has no mod list; this tool
# never touches the sandbox flag there.
#
# Presets are plain "<mod name>: <0|1>" lines under
# ~/Library/Application Support/noitaforge/mod-presets (override with $NOITAFORGE_PRESET_DIR).
#
#   tools/mod-cli.sh <command> [args]
#
# Commands:
#   install <mod-src> [<mod-name>]   copy a mod directory into <game dir>/mods/<name>
#   remove <mod-name>               delete the mod directory and its entry in every save slot
#   enable <mod-name>              set its enabled flag in every save slot
#   disable <mod-name>             clear its enabled flag in every save slot
#   save-preset [preset-name]     write the current on/off set to a preset
#   load-preset <preset-name>     apply a preset to every save slot
#   list                        installed mods, per-slot flags and presets
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
. "$SCRIPT_DIR/noitaforge_env.sh"

PRESET_DIR="${NOITAFORGE_PRESET_DIR:-$HOME/Library/Application Support/noitaforge/mod-presets}"

usage() {
    sed -n '2,22p' "$0" | sed 's/^#[[:space:]]\{0,1\}//'
    exit 2
}

# --- state helpers (house style: one slot per config, flat text presets) ---

slot_configs() { # one existing per-slot mod_config.xml path per line
    local f
    for f in "$NOITAFORGE_SAVE"/save*/mod_config.xml; do
        [ -f "$f" ] && printf '%s\n' "$f"
    done
    return 0
}

require_configs() {
    [ -n "$(slot_configs)" ] || {
        echo "mod-cli: no save with a mod_config.xml found (launch the game once, or set \$NOITAFORGE_SAVE)" >&2
        exit 1
    }
}

# get_flag <config> <name>: the enabled flag of one mod, "0"/"1", empty when absent
get_flag() {
    sed -nE "s:.*<Mod[[:space:]]+enabled=\"([01])\"[[:space:]]+name=\"$2\".*:\1:p" "$1" | head -1
}

# set_flag <0|1> <name>: flip the flag in every slot config. Enabling adds the element when
# absent (house pattern from perfbench.sh); disabling a never-listed mod is a no-op.
# Sets SET_FLAG_CHANGES to the number of configs actually updated, for callers to report.
SET_FLAG_CHANGES=0

set_flag() {
    local flag=$1 name=$2 cfg
    case $name in
    *[!A-Za-z0-9._-]*) echo "mod-cli: invalid mod name: '$name'" >&2; exit 1 ;;
    esac
    local found=0
    SET_FLAG_CHANGES=0
    for cfg in "$NOITAFORGE_SAVE"/save*/mod_config.xml; do
        [ -f "$cfg" ] || continue
        found=1
        if grep -q "name=\"$name\"" "$cfg"; then
            sed -i '' -E "s/(<Mod[[:space:]]+)enabled=\"[01]\"([[:space:]]+name=\"$name\")/\1enabled=\"$flag\"\2/" "$cfg"
            SET_FLAG_CHANGES=$((SET_FLAG_CHANGES + 1))
        elif [ "$flag" = 1 ]; then
            sed -i '' 's#</Mods>#  <Mod enabled="1" name="'"$name"'" settings_fold_open="0" workshop_item_id="0" >\
  </Mod>\
</Mods>#' "$cfg"
            SET_FLAG_CHANGES=$((SET_FLAG_CHANGES + 1))
        fi
    done
    [ "$found" = 1 ] || {
        echo "mod-cli: no slot configs were found; nothing changed" >&2
        exit 1
    }
}

report_flag() { # report_flag <verb> <name>: an honest one-liner about what set_flag did
    if [ "$SET_FLAG_CHANGES" -gt 0 ]; then
        echo "$1 module: '$2' (updated $SET_FLAG_CHANGES save slot config(s))"
    else
        echo "$1 module: '$2' (not listed in any save slot config; nothing changed)"
    fi
}

# --- commands ---

cmd_list() {
    local dir="$NOITAFORGE_GAME_DIR/mods" name cfg states slot flag found=0
    # the union of installed mod directories and mods named in the configs, so a flag
    # state survives even if its directory was removed meanwhile
    local names=""
    for cfg in "$dir"/*/; do
        [ -d "$cfg" ] || continue
        name="$(basename "${cfg%/}")"
        case " $names " in *" $name "*) ;; *) names="$names $name" ;; esac
    done
    for cfg in "$NOITAFORGE_SAVE"/save*/mod_config.xml; do
        [ -f "$cfg" ] || continue
        while IFS= read -r name; do
            [ -n "$name" ] || continue
            case " $names " in *" $name "*) ;; *) names="$names $name" ;; esac
        done < <(sed -nE 's:.*[[:space:]]name="([^"]+)".*:\1:p' "$cfg")
    done
    echo "Mods under $dir:"
    for name in $names; do
        found=1
        states=""
        for slot in "$NOITAFORGE_SAVE"/save*; do
            [ -d "$slot" ] || continue
            [ -f "$slot/mod_config.xml" ] || continue
            flag="$(get_flag "$slot/mod_config.xml" "$name")"
            states="$states $(basename "$slot")=${flag:--}"
        done
        printf '  %-28s%s\n' "$name" "${states:+ ($states )}"
    done
    [ "$found" = 1 ] || echo "  (none)"
    echo ""
    echo "Presets:"
    local p found_p=0
    for p in "$PRESET_DIR"/*; do
        [ -f "$p" ] || continue
        found_p=1
        printf '  %s\n' "$(basename "$p")"
    done
    [ "$found_p" = 1 ] || echo "  (none)"
}

cmd_install() {
    local src=${1:-} name=${2:-}
    [ -n "$src" ] && [ -d "$src" ] || {
        echo "usage: mod-cli install <mod-src> [<mod-name>]" >&2
        exit 2
    }
    name="${name:-$(basename "$src")}"
    case $name in
    *[!A-Za-z0-9._-]*) echo "mod-cli: invalid module name: '$name'" >&2; exit 1 ;;
    esac
    local dst="$NOITAFORGE_GAME_DIR/mods/$name"
    [ ! -e "$dst" ] || {
        echo "mod-cli: destination already exists: $dst (remove it first)" >&2
        exit 1
    }
    mkdir -p "$dst"
    local entry
    for entry in "$src"/* "$src"/.[!.]*; do
        [ -e "$entry" ] || continue
        cp -R "${entry%/}" "$dst/"
    done
    echo "Installed module: '$name' (copied from $src; flag untouched, use 'enable' to turn it on)"
}

cmd_remove() {
    local name=${1:-}
    [ -n "$name" ] || {
        echo "usage: mod-cli remove <mod-name>" >&2
        exit 2
    }
    require_configs
    set_flag 0 "$name"
    # Drop the entry itself (opening <Mod> line and its </Mod> line), not just the flag: a
    # disabled ghost would linger in every save config and keep showing up in list.
    local cfg tmp
    for cfg in "$NOITAFORGE_SAVE"/save*/mod_config.xml; do
        [ -f "$cfg" ] || continue
        tmp="$cfg.tmp.$$"
        awk -v name="$name" '
            $0 ~ "^[[:space:]]*<Mod[[:space:]][^>]*name=\"" name "\"[^>]*>[[:space:]]*$" { skip = 1; next }
            skip && /<\/Mod>[[:space:]]*$/ { skip = 0; next }
            { skip = 0; print }
        ' "$cfg" >"$tmp" && mv "$tmp" "$cfg"
    done
    local removed=0
    local dst="$NOITAFORGE_GAME_DIR/mods/$name"
    if [ -e "$dst" ]; then
        rm -rf "$dst"
        removed=1
    fi
    if [ "$removed" = 1 ]; then
        echo "Removed module: '$name' (deleted $dst)"
    else
        echo "Removed module: '$name' (directory already absent)"
    fi
    [ "$SET_FLAG_CHANGES" -gt 0 ] && echo "  (disabled its flag in $SET_FLAG_CHANGES save slot config(s))"
    return 0
}

cmd_enable() {
    local name=${1:-}
    [ -n "$name" ] || {
        echo "usage: mod-cli enable <mod-name>" >&2
        exit 2
    }
    require_configs
    set_flag 1 "$name"
    report_flag Enabled "$name"
}

cmd_disable() {
    local name=${1:-}
    [ -n "$name" ] || {
        echo "usage: mod-cli disable <mod-name>" >&2
        exit 2
    }
    require_configs
    set_flag 0 "$name"
    report_flag Disabled "$name"
}

cmd_save_preset() {
    local preset="${1:-default}"
    case $preset in
    *[!A-Za-z0-9._-]*) echo "mod-cli: invalid preset name: '$preset'" >&2; exit 1 ;;
    esac
    mkdir -p "$PRESET_DIR"
    local file="$PRESET_DIR/$preset"
    [ ! -e "$file" ] || {
        echo "mod-cli: preset already exists: $file (remove it first)" >&2
        exit 1
    }
    # the preset covers the union of installed mod directories and mods named in the
    # configs, so a flag state survives even if its directory was removed meanwhile
    local mods="" mod cfg name
    for cfg in "$NOITAFORGE_GAME_DIR/mods"/*/; do
        [ -d "$cfg" ] || continue
        mod="$(basename "${cfg%/}")"
        case " $mods " in *" $mod "*) ;; *) mods="$mods $mod" ;; esac
    done
    for cfg in "$NOITAFORGE_SAVE"/save*/mod_config.xml; do
        [ -f "$cfg" ] || continue
        while IFS= read -r name; do
            [ -n "$name" ] || continue
            case " $mods " in *" $name "*) ;; *) mods="$mods $name" ;; esac
        done < <(sed -nE 's:.*[[:space:]]name="([^"]+)".*:\1:p' "$cfg")
    done
    [ -n "${mods// /}" ] || {
        echo "mod-cli: no mods to record (nothing installed, nothing listed in configs)" >&2
        exit 1
    }
    {
        for mod in $mods; do
            local flag="" c
            for c in "$NOITAFORGE_SAVE"/save*/mod_config.xml; do
                [ -f "$c" ] || continue
                flag="$(get_flag "$c" "$mod")"
                [ -n "$flag" ] && break
            done
            echo "$mod: ${flag:-0}"
        done
    } >"$file"
    echo "Saved preset: '$preset' ($(wc -l <"$file" | tr -d ' ') module flags recorded)"
}

cmd_load_preset() {
    local preset="${1:-}"
    [ -n "$preset" ] || {
        echo "usage: mod-cli load-preset <preset-name>" >&2
        exit 2
    }
    local file="$PRESET_DIR/$preset"
    [ -f "$file" ] || {
        echo "mod-cli: preset does not exist: $file" >&2
        exit 1
    }
    require_configs
    local line name flag entries=0 updated=0
    while IFS= read -r line || [ -n "$line" ]; do
        line=${line//[[:space:]]/} # names and flags carry no whitespace; tolerate spacing in the file
        case $line in
        \#* | "") continue ;;
        *:*) ;;
        *)
            echo "mod-cli: unreadable preset line: '$line'" >&2
            exit 1
            ;;
        esac
        name=${line%%:*}
        flag=${line#*:}
        case $flag in
        0 | 1) ;;
        *)
            echo "mod-cli: invalid flag in preset: '$flag' (expected 0 or 1)" >&2
            exit 1
            ;;
        esac
        set_flag "$flag" "$name"
        entries=$((entries + 1))
        updated=$((updated + SET_FLAG_CHANGES))
    done <"$file"
    echo "Loaded preset: '$preset' ($entries entries, $updated config file updates)"
}

case "${1:-}" in
install)
    shift
    cmd_install "$@"
    ;;
remove)
    shift
    cmd_remove "$@"
    ;;
enable)
    shift
    cmd_enable "$@"
    ;;
disable)
    shift
    cmd_disable "$@"
    ;;
save-preset)
    shift
    cmd_save_preset "$@"
    ;;
load-preset)
    shift
    cmd_load_preset "$@"
    ;;
list)
    shift
    cmd_list "$@"
    ;;
-h | --help)
    usage
    ;;
"")
    usage
    ;;
*)
    echo "mod-cli: unknown command: '${1:-}'" >&2
    usage
    ;;
esac
