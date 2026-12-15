#!/bin/bash
set -euo pipefail

EXTRACTDIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
MOK_KEY="${MOK_KEY:-}"
MOK_CERT="${MOK_CERT:-}"
SKIP_SIGN="${SKIP_SIGN:-0}"
MOK_PASS="agni"

while [ $# -gt 0 ]; do
    case "$1" in
        --key)      MOK_KEY="$2"; shift 2 ;;
        --cert)     MOK_CERT="$2"; shift 2 ;;
        --no-sign)  SKIP_SIGN=1; shift ;;
        *)          echo "Unknown option: $1"; exit 1 ;;
    esac
done

if [ "$UID" -ne 0 ]; then
    echo "Please attempt to install with superuser/admin rights (sudo/su)"
    exit 1
fi

echo "Installing AGNi-xanmod kernel...."
dpkg -i "$EXTRACTDIR"/*.deb

if [ "$SKIP_SIGN" -eq 1 ]; then
    echo "Skipping signing (--no-sign)."
    exit 0
fi

# Load build metadata (with fallbacks)
KVER=""
SIG_HASH=""
if [ -f "$EXTRACTDIR/signing.env" ]; then
    # shellcheck disable=SC1091
    . "$EXTRACTDIR/signing.env"
fi

if [ -z "$KVER" ]; then
    IMG_DEB="$(ls "$EXTRACTDIR"/linux-image-*.deb 2>/dev/null | grep -v -- '-dbg_' | head -n1 || true)"
    if [ -n "$IMG_DEB" ]; then
        KVER="$(dpkg-deb -f "$IMG_DEB" Package | sed 's/^linux-image-//')"
    fi
fi

if [ -z "$KVER" ] || [ ! -f "/boot/vmlinuz-$KVER" ]; then
    echo "ERROR: Could not locate installed kernel /boot/vmlinuz-${KVER:-unknown}"
    exit 1
fi

if [ -f "/boot/config-$KVER" ] && ! grep -q '^CONFIG_EFI_STUB=y' "/boot/config-$KVER"; then
    echo "ERROR: Kernel $KVER lacks CONFIG_EFI_STUB=y and cannot be booted by shim under Secure Boot."
    exit 1
fi

if ! command -v sbsign >/dev/null 2>&1; then
    echo "ERROR: 'sbsign' not found. Install 'sbsigntool' (sudo apt install sbsigntool) and re-run."
    exit 1
fi

if [ -z "$SIG_HASH" ] && [ -f "/boot/config-$KVER" ]; then
    SIG_HASH="$(sed -n 's/^CONFIG_MODULE_SIG_HASH="\([^"]*\)"/\1/p' "/boot/config-$KVER")"
fi
SIG_HASH="${SIG_HASH:-sha512}"

TMP_DIR="$(mktemp -d)"
trap 'rm -rf "$TMP_DIR"' EXIT

cert_inform() {
    if grep -q "BEGIN CERTIFICATE" "$1" 2>/dev/null; then
        echo "PEM"
    else
        echo "DER"
    fi
}

# Return 0 if cert has OID_EKU_MODSIGN (1.3.6.1.4.1.2312.16.1.2), which shim
# restricts strictly to kernel modules and rejects on vmlinuz images.
is_module_only_mok() {
    local cert_file="$1" inform
    inform="$(cert_inform "$cert_file")"
    openssl x509 -inform "$inform" -in "$cert_file" -noout -ext extendedKeyUsage 2>/dev/null \
        | grep -Fq "1.3.6.1.4.1.2312.16.1.2"
}

# Return 0 if cert is enrolled in UEFI MokList
is_mok_enrolled() {
    local cert_file="$1" inform fp test_out=""
    command -v mokutil >/dev/null 2>&1 || return 1
    inform="$(cert_inform "$cert_file")"

    if [ "$inform" = "DER" ]; then
        test_out="$(mokutil --test-key "$cert_file" 2>&1 || true)"
        if echo "$test_out" | grep -Fq "is already enrolled"; then
            return 0
        fi
    fi

    fp="$(openssl x509 -inform "$inform" -in "$cert_file" -noout -fingerprint -sha1 2>/dev/null \
        | sed 's/^.*=//' | tr '[:upper:]' '[:lower:]')"
    [ -n "$fp" ] && mokutil --list-enrolled 2>/dev/null | tr '[:upper:]' '[:lower:]' | grep -Fq "$fp"
}

# Return 0 if cert is already queued in MokNew for enrollment on next reboot
is_mok_pending() {
    local cert_file="$1" inform fp
    command -v mokutil >/dev/null 2>&1 || return 1
    inform="$(cert_inform "$cert_file")"
    fp="$(openssl x509 -inform "$inform" -in "$cert_file" -noout -fingerprint -sha1 2>/dev/null \
        | sed 's/^.*=//' | tr '[:upper:]' '[:lower:]')"
    [ -n "$fp" ] && mokutil --list-new 2>/dev/null | tr '[:upper:]' '[:lower:]' | grep -Fq "$fp"
}

# Validate explicitly provided --key / --cert
if [ -n "$MOK_KEY" ] || [ -n "$MOK_CERT" ]; then
    if [ ! -f "$MOK_KEY" ] || [ ! -f "$MOK_CERT" ]; then
        echo "ERROR: Specified MOK key ($MOK_KEY) or certificate ($MOK_CERT) does not exist."
        exit 1
    fi
    if is_module_only_mok "$MOK_CERT"; then
        echo "ERROR: $MOK_CERT has module-only EKU (1.3.6.1.4.1.2312.16.1.2) and cannot sign vmlinuz."
        exit 1
    fi
fi

# Auto-detect existing kernel-capable MOK keypair (prefer one already enrolled in UEFI)
if [ -z "$MOK_KEY" ] || [ -z "$MOK_CERT" ]; then
    FALLBACK_KEY=""
    FALLBACK_CERT=""
    for dir in /etc/mok /root/mok /var/lib/shim-signed/mok; do
        for ext in der pem; do
            if [ -f "$dir/MOK.priv" ] && [ -f "$dir/MOK.$ext" ]; then
                if is_module_only_mok "$dir/MOK.$ext"; then
                    echo "Skipping module-only MOK in $dir/MOK.$ext (OID 1.3.6.1.4.1.2312.16.1.2)."
                    continue
                fi
                if is_mok_enrolled "$dir/MOK.$ext"; then
                    MOK_KEY="$dir/MOK.priv"
                    MOK_CERT="$dir/MOK.$ext"
                    break 2
                elif [ -z "$FALLBACK_KEY" ]; then
                    FALLBACK_KEY="$dir/MOK.priv"
                    FALLBACK_CERT="$dir/MOK.$ext"
                fi
            fi
        done
    done
    if [ -z "$MOK_KEY" ] && [ -n "$FALLBACK_KEY" ]; then
        MOK_KEY="$FALLBACK_KEY"
        MOK_CERT="$FALLBACK_CERT"
    fi
fi

# Automatically generate a new kernel-capable MOK in /etc/mok if none exists
NEW_MOK_ENROLLED=0
if [ -z "$MOK_KEY" ] || [ -z "$MOK_CERT" ]; then
    MOK_DIR="/etc/mok"
    echo "No existing kernel-capable MOK keypair found. Generating new MOK in $MOK_DIR..."
    mkdir -p "$MOK_DIR"
    chmod 700 "$MOK_DIR"
    MOK_KEY="$MOK_DIR/MOK.priv"
    MOK_CERT="$MOK_DIR/MOK.der"
    openssl req -new -x509 -newkey rsa:4096 \
        -keyout "$MOK_KEY" -outform DER -out "$MOK_CERT" \
        -nodes -days 36500 -subj "/CN=$(hostname) AGNi Kernel MOK/"
    chmod 600 "$MOK_KEY"
fi

# Verify private key matches certificate
KEY_PUB="$(openssl pkey -in "$MOK_KEY" -pubout 2>/dev/null | openssl sha256)"
CERT_PUB="$(openssl x509 -inform "$(cert_inform "$MOK_CERT")" -in "$MOK_CERT" -pubkey -noout 2>/dev/null | openssl sha256)"
if [ "$KEY_PUB" != "$CERT_PUB" ]; then
    echo "ERROR: Private key $MOK_KEY does not match certificate $MOK_CERT."
    exit 1
fi

# Prepare both PEM (for sbsign) and DER (for mokutil and sign-file)
if [ "$(cert_inform "$MOK_CERT")" = "PEM" ]; then
    MOK_PEM="$MOK_CERT"
    MOK_DER="$TMP_DIR/MOK.der"
    openssl x509 -inform PEM -in "$MOK_CERT" -outform DER -out "$MOK_DER"
else
    MOK_DER="$MOK_CERT"
    MOK_PEM="$TMP_DIR/MOK.pem"
    openssl x509 -inform DER -in "$MOK_CERT" -outform PEM -out "$MOK_PEM"
fi

# Verify MOK enrollment in UEFI NVRAM and import with password "agni" if not enrolled
if ! is_mok_enrolled "$MOK_DER"; then
    if is_mok_pending "$MOK_DER"; then
        echo "MOK $MOK_CERT is already queued for enrollment on next reboot (password: $MOK_PASS)."
        NEW_MOK_ENROLLED=1
    elif command -v mokutil >/dev/null 2>&1; then
        echo "MOK $MOK_CERT is not enrolled in UEFI firmware. Queuing MOK import with password '$MOK_PASS'..."
        if ! printf '%s\n%s\n' "$MOK_PASS" "$MOK_PASS" | mokutil --import "$MOK_DER"; then
            echo "Non-interactive import failed; please enter '$MOK_PASS' when prompted:"
            mokutil --import "$MOK_DER"
        fi
        NEW_MOK_ENROLLED=1
    else
        echo "ERROR: MOK $MOK_CERT is not enrolled and 'mokutil' is not installed."
        exit 1
    fi
else
    echo "Verified MOK $MOK_CERT is enrolled in UEFI NVRAM."
fi

# 1. Sign kernel image for Secure Boot
VMLINUZ="/boot/vmlinuz-$KVER"
echo "Signing kernel image $VMLINUZ..."
cp "$VMLINUZ" "$TMP_DIR/vmlinuz.unsigned"
if command -v sbattach >/dev/null 2>&1; then
    sbattach --remove "$TMP_DIR/vmlinuz.unsigned" 2>/dev/null || true
fi
sbsign --key "$MOK_KEY" --cert "$MOK_PEM" --output "$TMP_DIR/vmlinuz.signed" "$TMP_DIR/vmlinuz.unsigned"
chmod --reference="$VMLINUZ" "$TMP_DIR/vmlinuz.signed"
mv -f "$TMP_DIR/vmlinuz.signed" "$VMLINUZ"
sbverify --cert "$MOK_PEM" "$VMLINUZ"

# 2. Locate (or build) a runnable sign-file binary on this target machine
test_sign_file() {
    local bin="$1" rc=0
    [ -x "$bin" ] || return 1
    "$bin" >/dev/null 2>&1 || rc=$?
    [ "$rc" -ne 126 ] && [ "$rc" -ne 127 ] && [ "$rc" -lt 128 ]
}

SIGN_FILE=""
for candidate in \
    "/lib/modules/$KVER/build/scripts/sign-file" \
    "/usr/src/linux-headers-$KVER/scripts/sign-file" \
    "$EXTRACTDIR/sign-file"; do
    if test_sign_file "$candidate"; then
        SIGN_FILE="$candidate"
        break
    fi
done

if [ -z "$SIGN_FILE" ] && [ -f "$EXTRACTDIR/sign-file.c" ] && command -v gcc >/dev/null 2>&1; then
    echo "Compiling sign-file locally for target glibc..."
    if gcc -O2 "$EXTRACTDIR/sign-file.c" -lcrypto -o "$TMP_DIR/sign-file" 2>/dev/null; then
        SIGN_FILE="$TMP_DIR/sign-file"
    fi
fi

# 3. Sign all modules under /lib/modules/$KVER (handles compressed & uncompressed)
if [ -n "$SIGN_FILE" ]; then
    echo "Signing kernel modules for $KVER using $SIG_HASH..."
    find "/lib/modules/$KVER" -type f \
        \( -name '*.ko' -o -name '*.ko.zst' -o -name '*.ko.xz' -o -name '*.ko.gz' \) -print0 | \
    xargs -0 -n 1 -P "$(nproc)" bash -c '
        set -euo pipefail
        sign_file="$1"; hash_algo="$2"; key="$3"; cert="$4"; mod="$5"

        case "$mod" in
            *.ko)
                "$sign_file" "$hash_algo" "$key" "$cert" "$mod"
                ;;
            *.ko.zst|*.ko.xz|*.ko.gz)
                tmp="$(mktemp "${mod}.XXXXXX")"
                trap '\''rm -f "$tmp" "${tmp}.comp"'\'' EXIT
                case "$mod" in
                    *.ko.zst) zstd -q -dc "$mod" > "$tmp" ;;
                    *.ko.xz)  xz -dc "$mod" > "$tmp" ;;
                    *.ko.gz)  gzip -dc "$mod" > "$tmp" ;;
                esac
                "$sign_file" "$hash_algo" "$key" "$cert" "$tmp"
                case "$mod" in
                    *.ko.zst) zstd -q -c "$tmp" > "${tmp}.comp" ;;
                    *.ko.xz)  xz -c "$tmp" > "${tmp}.comp" ;;
                    *.ko.gz)  gzip -c "$tmp" > "${tmp}.comp" ;;
                esac
                chmod --reference="$mod" "${tmp}.comp"
                mv -f "${tmp}.comp" "$mod"
                ;;
        esac
    ' _ "$SIGN_FILE" "$SIG_HASH" "$MOK_KEY" "$MOK_DER"

    echo "Updating module dependencies and initramfs..."
    depmod -a "$KVER"
    if command -v update-initramfs >/dev/null 2>&1; then
        update-initramfs -u -k "$KVER"
    elif command -v dracut >/dev/null 2>&1; then
        dracut --force --kver "$KVER"
    fi
else
    echo "WARNING: No working sign-file binary found (install linux-headers or gcc + libssl-dev). Modules NOT signed."
fi

if command -v update-grub >/dev/null 2>&1; then
    update-grub
fi

echo ""
echo "AGNi kernel $KVER installation and signing complete."
if [ "$NEW_MOK_ENROLLED" -eq 1 ]; then
    echo "========================================================================"
    echo "IMPORTANT: Reboot now to complete Secure Boot MOK enrollment:"
    echo "  1. On the blue MokManager screen, select: Enroll MOK -> Continue -> Yes"
    echo "  2. Enter password: $MOK_PASS"
    echo "  3. Select Reboot"
    echo "========================================================================"
fi
