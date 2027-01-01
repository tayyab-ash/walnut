# Sourced by the build scripts. fetch <url> <sha256> <file>: downloads once,
# resumes stalled transfers, and refuses anything with the wrong checksum.
fetch() {
  local file="$3" try
  mkdir -p "$(dirname "$file")"
  if [[ ! -f "$file" ]]; then
    echo "Downloading $(basename "$file")"
    for try in 1 2 3 4 5 6; do
      curl -fsSL -C - --connect-timeout 10 --speed-limit 2000 --speed-time 10 -o "$file.part" "$1" && break
      [[ $try == 6 ]] && { echo "error: couldn't download $1" >&2; exit 1; }
    done
    mv "$file.part" "$file"
  fi
  if ! echo "$2  $file" | shasum -a 256 -c - >/dev/null; then
    echo "error: checksum mismatch for $(basename "$file")" >&2
    rm -f "$file"
    exit 1
  fi
}
