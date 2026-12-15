#!/bin/zsh
set -eu
app="${0:A:h}/Моторограф.app"
if [[ ! -x "$app/Contents/MacOS/Motorgraph" ]]; then
    app="$HOME/Applications/Моторограф.app"
fi
if [[ ! -x "$app/Contents/MacOS/Motorgraph" ]]; then
    print -u2 'Приложение не найдено. Соберите его командой ./Native/build-app.sh.'
    exit 1
fi
if (( $# == 0 )); then
    exec /usr/bin/open "$app"
fi
exec "$app/Contents/MacOS/Motorgraph" "$@"
