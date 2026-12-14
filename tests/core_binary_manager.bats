#!/usr/bin/env bats
# =============================================================================
# BATS tests for native binary discovery and distribution.
# =============================================================================

load './helpers/test_helper.bash'

setup() {
    setup_test_root
    export XDG_DATA_HOME="$BATS_TEST_TMPDIR/data"
}

# =============================================================================
# binary_get_arch_suffix
# =============================================================================

@test "binary_get_arch_suffix returns non-empty architecture string" {
    run bash -c '
        source "$1/src/core/bootstrap.sh"
        suffix=$(binary_get_arch_suffix)
        printf "%s" "$suffix"
    ' _ "$POWERKIT_ROOT"
    assert_success
    refute_output ""
}

@test "binary_get_arch_suffix returns darwin- prefix on macOS" {
    run bash -c '
        source "$1/src/core/bootstrap.sh"
        suffix=$(binary_get_arch_suffix)
        printf "%s" "${suffix%%-*}"
    ' _ "$POWERKIT_ROOT"
    assert_success
    assert_output "darwin"
}

# =============================================================================
# binary_has_missing
# =============================================================================

@test "binary_has_missing returns 1 when no missing binaries tracked" {
    run bash -c '
        source "$1/src/core/bootstrap.sh"
        binary_has_missing
    ' _ "$POWERKIT_ROOT"
    assert_failure
}

# =============================================================================
# binary_get_missing
# =============================================================================

@test "binary_get_missing returns empty when no missing binaries tracked" {
    run bash -c '
        source "$1/src/core/bootstrap.sh"
        binary_get_missing
    ' _ "$POWERKIT_ROOT"
    assert_success
    assert_output ""
}

# =============================================================================
# binary_clear_decision
# =============================================================================

@test "binary_clear_decision does not crash" {
    run bash -c '
        source "$1/src/core/bootstrap.sh"
        binary_clear_decision "test-binary"
    ' _ "$POWERKIT_ROOT"
    assert_success
}

@test "binary_clear_all_decisions does not crash" {
    run bash -c '
        source "$1/src/core/bootstrap.sh"
        binary_clear_all_decisions
    ' _ "$POWERKIT_ROOT"
    assert_success
}

# =============================================================================
# binary_exists
# =============================================================================

@test "binary_exists returns 0 for existing executable binary" {
    run bash -c '
        source "$1/src/core/bootstrap.sh"
        mkdir -p "$2/bin"
        touch "$2/bin/test-binary"
        chmod +x "$2/bin/test-binary"
        _BINARY_DIR="$2/bin"
        binary_exists "test-binary"
    ' _ "$POWERKIT_ROOT" "$BATS_TEST_TMPDIR"
    assert_success
}

@test "binary_exists returns 1 for non-existent binary" {
    run bash -c '
        source "$1/src/core/bootstrap.sh"
        binary_exists "nonexistent-binary-xyzzy"
    ' _ "$POWERKIT_ROOT"
    assert_failure
}
@test "native binary discovery prefers packaged and PATH executables to downloads" {
    run bash -c '
        source "$POWERKIT_ROOT/src/core/binary_manager.sh"
        _BINARY_DIR="$BATS_TEST_TMPDIR/package/bin"
        manual_dir="$BATS_TEST_TMPDIR/manual"
        downloaded_dir="$XDG_DATA_HOME/tmux-powerkit/bin"
        mkdir -p "$_BINARY_DIR" "$manual_dir" "$downloaded_dir"
        PATH="$manual_dir:$PATH"
        for dir in "$_BINARY_DIR" "$manual_dir" "$downloaded_dir"; do
            printf "#!/usr/bin/env bash\n" >"$dir/powerkit-test"
            chmod +x "$dir/powerkit-test"
        done
        binary_get_path powerkit-test
        chmod -x "$_BINARY_DIR/powerkit-test"
        binary_get_path powerkit-test
        chmod -x "$manual_dir/powerkit-test"
        binary_get_path powerkit-test
    '
    assert_success
    assert_output "$BATS_TEST_TMPDIR/package/bin/powerkit-test
$BATS_TEST_TMPDIR/manual/powerkit-test
$XDG_DATA_HOME/tmux-powerkit/bin/powerkit-test"
}

install_release_fixture() (
    local scenario="$1" asset=powerkit-test-darwin-arm64
    local payload="${BATS_TEST_TMPDIR}/asset" digest
    local immutable_root="${BATS_TEST_TMPDIR}/package-${scenario}"
    mkdir -p "$immutable_root/bin"
    [[ -L "$immutable_root/src" ]] || ln -s "$POWERKIT_ROOT/src" "$immutable_root/src"
    chmod 555 "$immutable_root/bin"
    trap 'chmod 755 "$immutable_root/bin"' EXIT
    POWERKIT_ROOT="$immutable_root"
    source "$POWERKIT_ROOT/src/core/binary_manager.sh"
    printf '%s' 'native release fixture' >"$payload"
    digest=$(shasum -a 256 "$payload" 2>/dev/null || sha256sum "$payload")
    digest=${digest%% *}

    get_arch() { printf 'arm64'; }
    file() { printf 'Mach-O 64-bit executable arm64\n'; }
    toast() { :; }
    cache_get() { [[ "$scenario" == changing_release ]] || printf '1.2.3'; }
    cache_set() { :; }
    curl() {
        local url arg output_file bounded=0
        while (( $# )); do
            arg=$1
            shift
            case "$arg" in
                https://*) url=$arg ;;
                --max-time) bounded=1; shift ;;
                -o|--output) output_file=$1; shift ;;
            esac
        done
        case "$url" in
            https://api.github.com/repos/*/releases/latest)
                if [[ -e "$BATS_TEST_TMPDIR/lookup-${scenario}" ]]; then
                    printf '{"tag_name":"v2.0.0"}\n'
                else
                    touch "$BATS_TEST_TMPDIR/lookup-${scenario}"
                    printf '{"tag_name":"v1.2.3"}\n'
                fi
                ;;
            https://github.com/*/releases/download/v1.2.3/"$asset")
                (( bounded )) || return 28
                if [[ -n "$output_file" ]]; then
                    cp "$payload" "$output_file"
                else
                    cat "$payload"
                fi
                ;;
            https://github.com/*/releases/download/v1.2.3/SHA256SUMS-darwin-arm64.txt)
                case "$scenario" in
                    bad_checksum) printf '%064d  ./%s\n' 0 "$asset" ;;
                    wrong_basename) printf '%s  ./other-%s\n' "$digest" "$asset" ;;
                    oversized_manifest)
                        printf '%s  ./%s\n' "$digest" "$asset"
                        dd if=/dev/zero bs=1024 count=65 2>/dev/null
                        ;;
                    partial_manifest)
                        printf '%s  ./%s\n' "$digest" "$asset"
                        return 28
                        ;;
                    *) printf '%s  ./%s\n' "$digest" "$asset" ;;
                esac
                ;;
            *) return 22 ;;
        esac
    }

    binary_download powerkit-test
)

@test "native binary download pins both assets to one release and leaves the package untouched" {
    run install_release_fixture changing_release
    assert_success
    run "$BASH" -c 'source "$POWERKIT_ROOT/src/core/binary_manager.sh"; binary_get_path powerkit-test'
    assert_success
    assert_output "$XDG_DATA_HOME/tmux-powerkit/bin/powerkit-test"
    cmp "$BATS_TEST_TMPDIR/asset" "$output"
    [ ! -e "$BATS_TEST_TMPDIR/package-changing_release/bin/powerkit-test" ]
}

@test "native binary download rejects bad, unrelated, oversize and incomplete checksums without leaving files" {
    local scenario
    for scenario in bad_checksum wrong_basename oversized_manifest partial_manifest; do
        run install_release_fixture "$scenario"
        assert_failure
        run bash -O nullglob -O dotglob -c 'files=("$XDG_DATA_HOME"/tmux-powerkit/bin/*); printf "%s" "${files[*]}"'
        assert_output ''
    done
}

@test "macOS release build compiles each helper once for the selected architecture" {
    [[ "$OSTYPE" == darwin* ]] || skip 'macOS release build'
    local fixture="$BATS_TEST_TMPDIR/build"
    mkdir -p "$fixture/scripts" "$fixture/src/native/macos" "$fixture/tools"
    cp "$POWERKIT_ROOT/scripts/build.sh" "$fixture/scripts/"
    cp "$POWERKIT_ROOT/src/native/macos/Makefile" "$POWERKIT_ROOT/src/native/macos/"*.m "$fixture/src/native/macos/"
    cat >"$fixture/tools/clang" <<'EOF'
#!/usr/bin/env bash
case "$1" in
    --version) printf 'clang version fixture\n'; exit ;;
    -arch) arch=$2 ;;
    *) exit 1 ;;
esac
output=${@: -1}
printf '%s\n' "$arch" >>"$BUILD_CALLS"
printf '%s\n' "$arch" >"$output"
chmod +x "$output"
EOF
    cat >"$fixture/tools/lipo" <<'EOF'
#!/usr/bin/env bash
cat "$2"
EOF
    printf '#!/usr/bin/env bash\nprintf "Xcode fixture\\n"\n' >"$fixture/tools/xcodebuild"
    chmod +x "$fixture/tools/"*
    local arch=amd64 target=x86_64
    if [[ "$(uname -m)" == x86_64 ]]; then arch=arm64; target=arm64; fi
    run env PATH="$fixture/tools:$PATH" BUILD_CALLS="$fixture/build-calls" "$fixture/scripts/build.sh" "darwin-$arch"
    assert_success
    run cat "$fixture/build-calls"
    assert_output "$target
$target
$target
$target
$target"
    run bash -c 'cd "$1/dist" && shasum -a 256 -c "SHA256SUMS-darwin-$2.txt"' _ "$fixture" "$arch"
    assert_success
}
