#!/usr/bin/env bash

# error codes
# 0 - exited without problems
# 1 - parameters not supported were used or some unexpected error occurred
# 2 - OS not supported by this script
# 3 - installed version of ossutil is up to date
# 4 - supported unzip tools are not availabale
# 5 - sha256 verification failed, or the checksum list is unavailable

set -eu

base_url="https://gosspublic.alicdn.com/ossutil"
version_url="${base_url}/version-test.txt"

#when adding a tool to the list make sure to also add its corresponding command further in the script
unzip_tools_list=('unzip' '7z' 'busybox')

#create tmp directory and move to it with macOS compatibility fallback
tmp_dir=$(mktemp -d 2>/dev/null || mktemp -d -t 'ossutil-install.XXXXXXXXXX')
trap 'rm -rf "$tmp_dir"' EXIT
cd "$tmp_dir"

#make sure unzip tool is available and choose one to work with
unzip_tool=""
for tool in "${unzip_tools_list[@]}"; do
    if hash "$tool" >/dev/null 2>&1; then
        unzip_tool="$tool"
        break
    fi
done

# exit if no unzip tools available
if [ -z "$unzip_tool" ]; then
    printf "\nNone of the supported tools for extracting zip archives (${unzip_tools_list[*]}) were found. "
    printf "Please install one of them and try again.\n\n"
    exit 4
fi

#check installed version of ossutil to determine if update is necessary
current_version=$(curl -fsS "$version_url")
installed_version=""
if hash ossutil >/dev/null 2>&1; then
    installed_version=$(ossutil --version 2>/dev/null | head -n 1 || true)
fi

if [ -n "$installed_version" ] && [ "$installed_version" = "$current_version" ]; then
    printf "\nThe latest version of ossutil ${installed_version} is already installed.\n\n"
    exit 3
fi

#the version file holds "ossutil version: [v]<X.Y.Z>"; strip the label and an
#optional leading v so both "v1.7.19" and "2.4.1" styles parse
version_number=${current_version#ossutil version: }
version_number=${version_number#v}
if [ -z "$version_number" ] || [ "$version_number" = "$current_version" ]; then
    printf '\nUnexpected content in %s: %s\n' "$version_url" "$current_version" >&2
    exit 1
fi
#test track may carry pre-release suffixes (e.g. 1.7.20-beta.12031500); allow
#alphanumerics plus . - + but reject anything that could escape the version dir
case "$version_number" in
    *[!0-9A-Za-z.+-]*|*/*|*..*|[!0-9]*)
        printf '\nMalformed version number: %s\n' "$version_number" >&2; exit 1 ;;
esac

#detect the platform
cmd_suffix=""
OS="$(uname)"
case $OS in
  Linux)
    OS='linux'
    ;;
  Darwin)
    OS='mac'
    binTgtDir=/usr/local/bin
    cmd_suffix='mac'
    ;;
  *)
    echo 'OS not supported'
    exit 2
    ;;
esac

OS_type="$(uname -m)"
case "$OS_type" in
  x86_64|amd64)
    OS_type='amd64'
    cmd_suffix=${cmd_suffix}'64'
    ;;
  i?86|x86)
    OS_type='386'
    cmd_suffix=${cmd_suffix}'32'
    ;;
  aarch64|arm64)
    OS_type='arm64'
    cmd_suffix=${cmd_suffix}'64'
    ;;
  arm*)
    OS_type='arm'
    cmd_suffix=${cmd_suffix}'32'
    ;;
  *)
    echo 'OS type not supported'
    exit 2
    ;;
esac

#download from the versioned release directory: the checksum list covers the
#versioned package names, and pinning the version also removes the mutable
#"current" pointer and any silent downgrade
pkg_name="ossutil-v${version_number}-${OS}-${OS_type}"
ossutil_zip="${pkg_name}.zip"
download_link="${base_url}/${version_number}/${ossutil_zip}"
checksum_link="${base_url}/${version_number}/ossutil-v${version_number}-sha256sum.log"

curl -fsS -o "$ossutil_zip" "$download_link"
if ! curl -fsS -o sha256sum.log "$checksum_link"; then
    printf '\nChecksum list unavailable: %s\nAborting without installing.\n' "$checksum_link" >&2
    exit 5
fi

expected=""
while read -r sum name || [ -n "$sum" ]; do
    name=${name#\*}
    if [ "$name" = "$ossutil_zip" ]; then
        expected="$sum"
        break
    fi
done < sha256sum.log

if [ -z "$expected" ]; then
    printf '\nNo checksum entry for %s in %s\nAborting without installing.\n' "$ossutil_zip" "$checksum_link" >&2
    exit 5
fi

if hash sha256sum >/dev/null 2>&1; then
    actual=$(sha256sum "$ossutil_zip")
elif hash shasum >/dev/null 2>&1; then
    actual=$(shasum -a 256 "$ossutil_zip")
elif busybox sha256sum /dev/null >/dev/null 2>&1; then
    actual=$(busybox sha256sum "$ossutil_zip")
else
    printf '\nNo sha256 tool available (sha256sum / shasum / busybox).\nAborting without installing.\n' >&2
    exit 5
fi
actual=${actual%% *}

if [ "$actual" != "$expected" ]; then
    printf '\nChecksum mismatch for %s\nexpected: %s\nactual:   %s\nAborting without installing.\n' \
        "$ossutil_zip" "$expected" "$actual" >&2
    exit 5
fi

#unzip only after the archive has been verified
unzip_dir="tmp_unzip_dir_for_ossutil"
# there should be an entry in this switch for each element of unzip_tools_list
case "$unzip_tool" in
  'unzip')
    unzip -a "$ossutil_zip" -d "$unzip_dir"
    ;;
  '7z')
    7z x "$ossutil_zip" "-o$unzip_dir"
    ;;
  'busybox')
    mkdir -p "$unzip_dir"
    busybox unzip "$ossutil_zip" -d "$unzip_dir"
    ;;
esac

cd "${unzip_dir}/${pkg_name}"

#mounting ossutil to environment

case "$OS" in
  'linux')
    #binary
    cp ossutil /usr/bin/ossutil.new
    chmod 755 /usr/bin/ossutil.new
    chown root:root /usr/bin/ossutil.new
    mv /usr/bin/ossutil.new /usr/bin/ossutil
    ln -sf /usr/bin/ossutil "/usr/bin/ossutil${cmd_suffix}"
    ;;
  'mac')
    #stage under an unpredictable name so a writable /usr/local/bin cannot be
    #used to swap the binary between copy and rename
    mkdir -p "${binTgtDir}"
    stage=$(mktemp "${binTgtDir}/.ossutil.XXXXXX")
    cp ossutil "$stage"
    chmod 0755 "$stage"
    mv -f "$stage" "${binTgtDir}/ossutil"
    stage=$(mktemp "${binTgtDir}/.ossutil.XXXXXX")
    cp "ossutil${cmd_suffix}" "$stage"
    chmod 0755 "$stage"
    mv -f "$stage" "${binTgtDir}/ossutil${cmd_suffix}"
    ;;
  *)
    echo 'OS not supported'
    exit 2
    ;;
esac

#update version variable post install
version=$(ossutil --version 2>/dev/null | head -n 1 || true)

printf "\n${version} has successfully installed."
printf '\nNow run "ossutil config" for setup. Check https://help.aliyun.com/document_detail/50452.html for more details.\n\n'
exit 0