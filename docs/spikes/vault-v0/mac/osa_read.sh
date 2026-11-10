#!/bin/sh
# Vault V0 (macOS): read a filled password field back through Apple Events JavaScript, as any same-user process
# could. Run from Terminal (a GUI process can raise the TCC Automation prompt; the exec context cannot).
# Prints the LENGTH of the first password input's value only.   osa_read.sh <tag>  -> /tmp/vault/osa-<tag>.txt
OUT=/tmp/vault/osa-$1.txt
JS='document.querySelector(\"input[type=password]\").value.length'
{
  echo "== Chrome execute javascript"
  osascript -e 'with timeout of 15 seconds' \
    -e "tell application \"Google Chrome for Testing\" to execute active tab of front window javascript \"$JS\"" \
    -e 'end timeout' 2>&1
  echo "== Safari do JavaScript"
  osascript -e 'with timeout of 15 seconds' \
    -e "tell application \"Safari\" to do JavaScript \"$JS\" in current tab of front window" \
    -e 'end timeout' 2>&1
} > "$OUT"
echo "done-$1"
