# Nucleic common-package installer (generated from Settings → Common packages)
echo "▸ Installing Golden Alpha …"
(
  set -e
  /usr/bin/true
  echo alpha
  echo "__NUCLEIC_PKG_OK__ golden-alpha"
) || echo "  ⚠ Golden Alpha install failed — skipping." >&2
echo "▸ Installing Golden Beta …"
(
  set -e
  /bin/echo beta
  echo "__NUCLEIC_PKG_OK__ golden-beta"
) || echo "  ⚠ Golden Beta install failed — skipping." >&2
