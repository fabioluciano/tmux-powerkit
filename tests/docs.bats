#!/usr/bin/env bats
# Docs must name plugins and plugin options that exist in src/plugins.

load './helpers/test_helper.bash'

setup() {
    setup_test_root
    cd "$POWERKIT_ROOT"
    [[ -f wiki/Plugins.md ]] || skip "wiki submodule not checked out"
}

_plugin_files() {
    (cd src/plugins && printf '%s\n' *.sh) | sed 's/\.sh$//' | sort
}

@test "README plugin tables list exactly the plugins that exist" {
    run diff <(_plugin_files) <(sed -n '/^## .* Plugins$/,/^## .* Themes$/p' README.md |
        grep -oE '^\| `[a-z0-9_]+`' | tr -d '|` ' | sort)
    assert_success
}

@test "wiki plugin index lists exactly the plugins that exist" {
    run diff <(_plugin_files) <(grep -oE '^\| \[[a-z0-9_]+\]\(' wiki/Plugins.md | tr -d '|[]( ' | sort)
    assert_success
}

@test "documented plugin options are declared by their plugin" {
    local token rest plugin option undeclared=""
    while IFS= read -r token; do
        rest="${token#@powerkit_plugin_}"
        # Global renderer options that share the prefix.
        [[ "$rest" == group_* || "$rest" == "no_icon_bg_style" ]] && continue
        plugin="${rest%%_*}"
        option="${rest#*_}"
        [[ "$option" == "show_only_on_threshold" || "$option" == "icon_only" ]] && continue
        grep -qsF "declare_option \"$option\"" "src/plugins/$plugin.sh" "src/plugins/$plugin"/*.sh ||
            undeclared+="$token"$'\n'
    done < <(grep -ohE '@powerkit_plugin_[a-z0-9]+_[a-z0-9_]+' README.md wiki/*.md wiki/assets/*.conf | sort -u)
    [[ -z "$undeclared" ]] || {
        printf 'Documented but not declared:\n%s' "$undeclared"
        return 1
    }
}
