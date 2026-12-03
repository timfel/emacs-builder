#!/usr/bin/env bash
set -euo pipefail

archive=${1:?usage: verify-bundle.sh ARCHIVE}
archive=$(readlink -f "$archive")
if [[ -f $archive.sha256 ]]; then
    (cd "$(dirname "$archive")" && sha256sum --check "$(basename "$archive").sha256")
fi

work=$(mktemp -d)
daemon_started=false
cleanup() {
    if $daemon_started; then
        "$prefix/bin/emacsclient" --socket-name portable-verification \
            --eval '(kill-emacs)' >/dev/null 2>&1 || true
    fi
    rm -rf "$work"
}
trap cleanup EXIT
mkdir -p "$work/first" "$work/relocated" "$work/home" "$work/host-bin"
tar --zstd -xf "$archive" -C "$work/first"
prefix=$(find "$work/first" -mindepth 1 -maxdepth 1 -type d -name 'Emacs-*' -print -quit)
[[ -n $prefix ]] || { echo 'Archive has no Emacs prefix' >&2; exit 1; }
mv "$prefix" "$work/relocated/"
prefix=$(find "$work/relocated" -mindepth 1 -maxdepth 1 -type d -name 'Emacs-*' -print -quit)

cat >"$work/host-bin/gcc" <<'EOF'
#!/bin/sh
printf 'host-gcc\n'
EOF
chmod +x "$work/host-bin/gcc"
export HOME="$work/home"
export PATH="$prefix/bin:$work/host-bin:/usr/local/bin:/usr/bin:/bin"
[[ ! -e $prefix/environment.sh ]] || {
    echo 'The prefix unexpectedly contains environment.sh' >&2
    exit 1
}

# Everything the executable needs but does not ship has to come from this
# distribution; the ldd check below is the actual test of that promise.
is_bundled_library() {
    local name=${1##*/}
    case "$name" in
        libtree-sitter.so.*|libtiff.so.*|libdeflate.so.*|libjbig.so.*|\
        libLerc.so.*|libgccjit.so.*|libgmp.so.*|libmpfr.so.*|libmpc.so.*|\
        libisl.so.*) return 0 ;;
        *) return 1 ;;
    esac
}

for library in "$prefix"/lib/private/*; do
    [[ -e $library || -L $library ]] || continue
    if ! is_bundled_library "${library##*/}"; then
        printf 'Library that should come from the host is bundled: %s\n' "${library##*/}" >&2
        exit 1
    fi
done

for executable in "$prefix/bin/emacs.real" "$prefix/bin/emacsclient.real"; do
    unresolved=$(ldd "$executable" | grep 'not found' || true)
    if [[ -n $unresolved ]]; then
        printf '%s is unresolved for %s\n' "$unresolved" "${executable##*/}" >&2
        exit 1
    fi
done

while IFS= read -r -d '' elf; do
    if ! type=$(readelf -h "$elf" 2>/dev/null | awk '/Type:/ { print $2; exit }'); then
        continue
    fi
    [[ $type == DYN || $type == EXEC ]] || continue
    dynamic=$(readelf -d "$elf")
    if grep -q '(RPATH)' <<<"$dynamic"; then
        printf 'Legacy RPATH found in %s\n' "$elf" >&2
        exit 1
    fi
    runpath=$(awk -F'[][]' '/RUNPATH/ { print $2; exit }' <<<"$dynamic")
    if [[ -n $runpath && $runpath != *'$ORIGIN'* ]]; then
        printf 'Non-relative RUNPATH in %s: %s\n' "$elf" "$runpath" >&2
        exit 1
    fi
done < <(find "$prefix" -type f -print0)

for forbidden in LD_LIBRARY_PATH GCC_EXEC_PREFIX COMPILER_PATH LIBRARY_PATH; do
    if grep -R -n --include='emacs' --include='emacsclient' \
            --include='site-start.el' "$forbidden" "$prefix"; then
        printf 'Forbidden environment mechanism appears in the prefix: %s\n' "$forbidden" >&2
        exit 1
    fi
done

fingerprint=$("$prefix/bin/emacs" --fingerprint)
printf 'Portable dump fingerprint: %s\n' "$fingerprint"

cat >"$work/smoke.el" <<'EOF'
;;; -*- lexical-binding: t; -*-
(defun portable-native-smoke (value) (+ value 1))
EOF
cat >"$work/verify.el" <<EOF
;;; -*- lexical-binding: t; -*-
(let ((required '("--with-pgtk" "--with-xwidgets" "--with-rsvg"
                  "--with-native-compilation" "--with-tree-sitter"
                  "--with-modules" "--with-dbus"))
      (forbidden '("--with-imagemagick" "--with-x-toolkit=lucid"
                   "--with-gsettings" "--with-selinux" "--with-gpm"
                   "--with-xml2")))
  (when (libxml-available-p) (error "libxml2 support leaked into the build"))
  (dolist (option required)
    (unless (string-match-p (regexp-quote option) system-configuration-options)
      (error "Missing configure feature: %s" option)))
  (dolist (option forbidden)
    (when (string-match-p (regexp-quote option) system-configuration-options)
      (error "Removed configure feature is enabled: %s" option))))
(unless (native-comp-available-p) (error "Native compilation is unavailable"))
(unless (treesit-available-p) (error "Tree-sitter is unavailable"))
(unless (featurep 'xwidget-internal) (error "Xwidgets are unavailable"))
(dolist (name '("GCC_EXEC_PREFIX" "COMPILER_PATH" "LIBRARY_PATH"
                "LD_LIBRARY_PATH"))
  (when (getenv name) (error "%s is present in process-environment" name)))
(when (string-match-p "libexec/native-comp" (or (getenv "PATH") ""))
  (error "Private compiler PATH leaked into process-environment"))
(with-temp-buffer
  (unless (zerop (call-process "gcc" nil t nil))
    (error "Host gcc subprocess failed"))
  (unless (equal (buffer-string) "host-gcc\n")
    (error "Emacs did not invoke the host gcc: %S" (buffer-string))))
(require 'comp)
(unless (member "-nostdlib" native-comp-driver-options)
  (error "Private native compiler driver options were not installed"))
(unless (seq-some (lambda (option)
                    (string-match-p "libexec/native-comp" option))
                  native-comp-driver-options)
  (error "Native compiler options do not identify the private toolchain"))
(let ((output (native-compile "$work/smoke.el")))
  (load output nil t)
  (unless (= (portable-native-smoke 41) 42)
    (error "Native-compiled code returned the wrong value")))
(princ "Batch, subprocess, and native-compilation checks passed\n")
EOF
"$prefix/bin/emacs" --batch -l "$work/verify.el"

# A PGTK build opens the display at startup, so the daemon and every GUI check
# need a Wayland session; the containers have none.
# shortcut: run this script on a Wayland desktop to cover daemon, PGTK frames,
# librsvg, and WebKitGTK xwidgets.
if [[ -z ${WAYLAND_DISPLAY:-} ]]; then
    printf 'No WAYLAND_DISPLAY: skipping the daemon, PGTK, SVG, and xwidget checks\n'
else
    "$prefix/bin/emacs" --daemon=portable-verification
    daemon_started=true
    result=
    for _ in $(seq 1 30); do
        if result=$("$prefix/bin/emacsclient" --socket-name portable-verification \
                --eval '(+ 20 22)' 2>/dev/null); then
            [[ $result == 42 ]] || { printf 'Unexpected emacsclient result: %s\n' "$result" >&2; exit 1; }
            break
        fi
        sleep 1
    done
    [[ $result == 42 ]] || { echo 'emacsclient could not contact the daemon' >&2; exit 1; }
    "$prefix/bin/emacsclient" --socket-name portable-verification \
        --eval '(kill-emacs)' >/dev/null
    daemon_started=false

    cat >"$work/icon.svg" <<'SVG'
<?xml version="1.0" encoding="UTF-8"?>
<svg xmlns="http://www.w3.org/2000/svg" width="8" height="8" viewBox="0 0 8 8">
  <rect width="8" height="8" fill="#00ff00"/>
</svg>
SVG
    cat >"$work/gui.el" <<EOF
;;; -*- lexical-binding: t; -*-
(unless (eq window-system 'pgtk)
  (error "PGTK build did not create a PGTK frame: %S" window-system))
(unless (image-type-available-p 'svg) (error "librsvg SVG support is unavailable"))
(let* ((image (create-image "$work/icon.svg" 'svg))
       (size (image-size image t)))
  (unless (and (> (car size) 0) (> (cdr size) 0))
    (error "librsvg did not render the test image")))
(unless (xwidgetp (make-xwidget 'browser "verification" 200 200))
  (error "WebKitGTK did not create an xwidget"))
(princ "PGTK, librsvg, and WebKitGTK xwidget checks passed\n")
(kill-emacs 0)
EOF
    "$prefix/bin/emacs" -l "$work/gui.el"
fi

printf 'Verified %s\n' "$archive"
