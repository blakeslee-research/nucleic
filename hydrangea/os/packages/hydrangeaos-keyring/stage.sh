# CI fetches the Gitea Debian registry's repository.key and dearmors it into
# os/repo/keys/. No key in the tree, no keyring package — skip cleanly.
stage() {
  local dest="$1" key="$OS_DIR/repo/keys/hydrangeaos-archive-keyring.gpg"
  if [ ! -f "$key" ]; then
    echo "public key missing: $key (CI materializes it from secrets)" > "$dest/.skip-reason"
    return 1
  fi
  install -D -m 0644 "$key" "$dest/usr/share/keyrings/hydrangeaos-archive-keyring.gpg"
}
