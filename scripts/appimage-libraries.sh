#!/bin/bash
appimage_readelf() {
  if [ -n "${GNU_ARCH:-}" ] && command -v "${GNU_ARCH}-linux-gnu-readelf" >/dev/null 2>&1; then
    command -v "${GNU_ARCH}-linux-gnu-readelf"
    return 0
  fi
  if command -v readelf >/dev/null 2>&1; then
    command -v readelf
    return 0
  fi
  echo "ERROR: readelf not found (expected binutils for ${GNU_ARCH:-unknown})" >&2
  return 1
}

appimage_expected_machine() {
  case "${GNU_ARCH:-}" in
    "") return 0 ;;
    x86_64|amd64) printf '%s\n' "X86-64" ;;
    aarch64|arm64) printf '%s\n' "AArch64" ;;
    riscv64) printf '%s\n' "RISC-V" ;;
    *)
      echo "ERROR: unsupported GNU_ARCH=${GNU_ARCH}" >&2
      return 1
      ;;
  esac
}

appimage_elf_machine() {
  local file="$1"
  local readelf_bin machine out
  readelf_bin="$(appimage_readelf)" || return 1
  out="$(LC_ALL=C "$readelf_bin" -h "$file" 2>/dev/null)" || return 1
  machine="$(printf '%s\n' "$out" | sed -n 's/^[[:space:]]*Machine:[[:space:]]*//p')"
  [ -n "$machine" ] || return 1
  printf '%s\n' "$machine"
}

appimage_check_machine() {
  local file="$1"
  local expected machine
  expected="$(appimage_expected_machine)" || return 1
  machine="$(appimage_elf_machine "$file")" || {
    echo "ERROR: $file is not a readable ELF file" >&2
    return 1
  }
  [ -z "$expected" ] && return 0
  case "$machine" in
    *"$expected"*) return 0 ;;
  esac
  echo "ERROR: ELF machine mismatch for $file: expected $expected, got $machine" >&2
  return 1
}

appimage_needed_libs() {
  local file="$1"
  local readelf_bin out
  local status=0
  readelf_bin="$(appimage_readelf)" || return 1
  out="$(LC_ALL=C "$readelf_bin" -d "$file" 2>&1)" || status=$?
  case "$out" in
    *"no dynamic section"*) return 0 ;;
  esac
  if [ "$status" -ne 0 ]; then
    echo "ERROR: failed to read dynamic section of $file" >&2
    return 1
  fi
  printf '%s\n' "$out" | sed -n 's/.*(NEEDED).*\[\(.*\)\].*/\1/p'
}

appimage_is_excluded() {
  case "${1:-}" in
    libc.so*|libpthread.so*|libdl.so*|librt.so*|libm.so*|ld-linux*.so*|ld64.so*|linux-vdso.so*)
      return 0
      ;;
  esac
  return 1
}

appimage_find_lib() {
  local soname="$1"
  shift
  local root subdir candidate search_dir
  for root in "$@"; do
    for subdir in "" pulseaudio; do
      search_dir="$root"
      if [ -n "$subdir" ]; then
        search_dir="$root/$subdir"
      fi
      candidate="$search_dir/$soname"
      if [ -f "$candidate" ]; then
        printf '%s\n' "$candidate"
        return 0
      fi
    done
  done
  return 1
}

appimage_stage_needed_libs() {
  local binary="$1" destdir="$2"
  shift 2
  local needed lib found_path
  local -a needed_list=()
  appimage_check_machine "$binary" || return 1
  needed="$(appimage_needed_libs "$binary")" || return 1
  if [ -n "$needed" ]; then mapfile -t needed_list <<< "$needed"; fi
  for lib in "${needed_list[@]}"; do
    if appimage_is_excluded "$lib"; then
      continue
    fi
    if [ -f "$destdir/$lib" ]; then
      appimage_check_machine "$destdir/$lib" || return 1
      continue
    fi
    if ! found_path="$(appimage_find_lib "$lib" "$@")"; then
      echo "ERROR: required library $lib not found for $binary (searched: $*)" >&2
      return 1
    fi
    appimage_check_machine "$found_path" || return 1
    cp -L "$found_path" "$destdir/" || return 1
  done
}

appimage_collect_libs() {
  local destdir="$1"
  shift
  local roots=() seeds=()
  local seed libfile count prev_count=-1
  while [ "$#" -gt 0 ] && [ "$1" != "--" ]; do
    roots+=("$1")
    shift
  done
  if [ "$#" -eq 0 ] || [ "$1" != "--" ]; then
    echo "ERROR: appimage_collect_libs requires -- before seed files" >&2
    return 1
  fi
  shift
  seeds=("$@")
  if [ "${#seeds[@]}" -eq 0 ]; then
    echo "ERROR: appimage_collect_libs requires at least one seed file" >&2
    return 1
  fi
  for seed in "${seeds[@]}"; do
    appimage_stage_needed_libs "$seed" "$destdir" "${roots[@]}" || return 1
  done
  while true; do
    for libfile in "$destdir"/*.so*; do
      [ -f "$libfile" ] || continue
      appimage_stage_needed_libs "$libfile" "$destdir" "${roots[@]}" || return 1
    done
    count="$(find "$destdir" -maxdepth 1 -type f | wc -l)"
    count="${count//[[:space:]]/}"
    if [ "$prev_count" -eq "$count" ]; then
      break
    fi
    prev_count="$count"
  done
}

appimage_verify_closed() {
  local destdir="$1"
  shift
  local targets=("$@")
  local -a needed_list=()
  local target needed lib extra
  for extra in "$destdir"/*.so*; do
    [ -f "$extra" ] || continue
    targets+=("$extra")
  done
  for target in "${targets[@]}"; do
    appimage_check_machine "$target" || return 1
    needed="$(appimage_needed_libs "$target")" || return 1
    needed_list=(); if [ -n "$needed" ]; then mapfile -t needed_list <<< "$needed"; fi
    for lib in "${needed_list[@]}"; do
      if appimage_is_excluded "$lib"; then
        continue
      fi
      if [ ! -f "$destdir/$lib" ]; then
        echo "ERROR: $target requires $lib, but $destdir/$lib is missing" >&2
        return 1
      fi
    done
  done
}

appimage_jpeg_sonames() {
  local loader needed lib seen=" "
  local -a needed_list=()
  for loader in "$@"; do
    appimage_check_machine "$loader" || return 1
    needed="$(appimage_needed_libs "$loader")" || return 1
    needed_list=(); if [ -n "$needed" ]; then mapfile -t needed_list <<< "$needed"; fi
    for lib in "${needed_list[@]}"; do
      case "$lib" in
        libjpeg.so.*|libturbojpeg.so.*) ;;
        *) continue ;;
      esac
      case "$seen" in
        *" $lib "*) continue ;;
      esac
      seen="$seen$lib "
      printf '%s\n' "$lib"
    done
  done
}

appimage_require_jpeg() {
  local destdir="$1"
  shift
  local sonames soname consumer
  local -a soname_list=()
  local -a consumers=("$@")
  for consumer in "$destdir"/*.so*; do
    [ -f "$consumer" ] || continue
    consumers+=("$consumer")
  done
  sonames="$(appimage_jpeg_sonames "${consumers[@]}")" || return 1
  if [ -z "$sonames" ]; then
    echo "ERROR: no JPEG dependency found in: $* (expected a target requiring libjpeg.so.*)" >&2
    return 1
  fi
  mapfile -t soname_list <<< "$sonames"
  for soname in "${soname_list[@]}"; do
    if [ ! -f "$destdir/$soname" ]; then
      echo "ERROR: required JPEG library $soname is missing from $destdir" >&2
      return 1
    fi
    appimage_check_machine "$destdir/$soname" || return 1
  done
}
