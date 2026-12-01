#!/usr/bin/env bats

setup() {
    REPO_ROOT="$(cd "$BATS_TEST_DIRNAME/../.." && pwd)"
    LIB_DIR="$BATS_TEST_TMPDIR/lib"

    mkdir -p "$LIB_DIR"

    eval "$(sed -n \
        '/^install_web_app() {/,/^}/p' \
        "$REPO_ROOT/install.sh")"

    python3() {
        if [[ "$1" == "-m" && "$2" == "venv" ]]; then
            mkdir -p "$3/bin"
            printf '#!/bin/sh\nexit 0\n' > "$3/bin/pip"
            chmod +x "$3/bin/pip"
        else
            command python3 "$@"
        fi
    }
}

@test "fresh web installation creates importable package layout" {
    install_web_app

    test -f "$LIB_DIR/web/src/web/__init__.py"
    test -f "$LIB_DIR/web/src/web/wsgi.py"

    PYTHONPATH="$LIB_DIR/web/src" \
        command python3 -c \
        'import importlib.util; assert importlib.util.find_spec("web")'
}

@test "repeated web installation preserves package layout" {
    install_web_app
    install_web_app

    test -f "$LIB_DIR/web/src/web/wsgi.py"
    test ! -e "$LIB_DIR/web/src/web/web/wsgi.py"
}
