# The bridge source of truth stays beside the sandbox image context; the deb packages it.
stage() {
  local dest="$1"
  install -D -m 0644 "$OS_DIR/../../containers/nucleic-sandbox/control-bridge.js" \
    "$dest/opt/nucleic/control-bridge.js"
}
