#!/usr/bin/env bash

declare -A ANDROID_RELEASE_FOR_KVER=(
  ["5.10"]="12"
  ["5.15"]="13"
  ["6.1"]="14"
  ["6.6"]="15"
  ["6.12"]="16"
)

declare -A GKI_BRANCH=(
  ["5.10"]="android12-5.10"
  ["5.15"]="android13-5.15"
  ["6.1"]="android14-6.1"
  ["6.6"]="android15-6.6"
  ["6.12"]="android16-6.12"
)

declare -A GKI_AOSP_BRANCH=(
  ["5.10"]="android12-5.10-lts"
  ["5.15"]="android13-5.15-lts"
  ["6.1"]="android14-6.1"
  ["6.6"]="android15-6.6"
  ["6.12"]="android16-6.12-lts"
)

declare -A GKI_SUSFS_BRANCH=(
  ["5.10"]="gki-android12-5.10"
  ["5.15"]="gki-android13-5.15"
  ["6.1"]="gki-android14-6.1"
  ["6.6"]="gki-android15-6.6"
  ["6.12"]="gki-android16-6.12"
)

declare -A GKI_SUSFS_COMMIT=()

android_release_for_version() {
  echo "${ANDROID_RELEASE_FOR_KVER[$1]:-unknown}"
}

resolve_kernel_source() {
  local ver="$1"
  local branch="${GKI_AOSP_BRANCH[$ver]:-}"
  local kmi="${GKI_BRANCH[$ver]:-}"

  if [ -z "$branch" ]; then
    error "No AOSP GKI branch mapped for KERNEL_VERSION='$ver' (see GKI_AOSP_BRANCH in functions.sh)"
    exit 1
  fi

  echo "https://android.googlesource.com/kernel/common|$branch|$kmi"
}

resolve_susfs_branch() {
  local ver="$1"
  local branch="${GKI_SUSFS_BRANCH[$ver]:-}"

  if [ -z "$branch" ]; then
    error "No susfs4ksu branch mapped for KERNEL_VERSION='$ver'"
    exit 1
  fi

  echo "$branch"
}

kernel_version_lt() {
  [ "$1" = "$2" ] && return 1
  local IFS=.
  local -a a=($1) b=($2)
  local i max=${#a[@]}
  [ ${#b[@]} -gt "$max" ] && max=${#b[@]}
  for ((i=0; i<max; i++)); do
    local ai="${a[i]:-0}"
    local bi="${b[i]:-0}"
    if ((10#$ai < 10#$bi)); then return 0; fi
    if ((10#$ai > 10#$bi)); then return 1; fi
  done
  return 1
}

kernel_version_eq() {
  [ "$1" = "$2" ] || return 1
  return 0
}

kernel_version_ge() {
  kernel_version_lt "$1" "$2" && return 1
  return 0
}

kernel_version_gt() {
  [ "$1" = "$2" ] && return 1
  kernel_version_lt "$2" "$1"
}

kernel_version_le() {
  kernel_version_gt "$1" "$2" && return 1
  return 0
}

apply_ntsync_compat_patch() {
  local branch="$1"
  local url="https://github.com/WildKernels/kernel_patches/raw/main/common/ntsync/ntsync_compat_${branch}.patch"

  if command curl -LSsf -o /dev/null "$url" 2>/dev/null; then
    curl -LSs "$url" | patch -p1 --fuzz=3
    success "NTSync compat patch applied for $branch"
  else
    warning "No NTSync compat patch found for $branch"
  fi
}

install_ksu() {
  local REPO="$1"
  local REF="$2"
  local URL

  if [ -z "$REPO" ] || [ -z "$REF" ]; then
    echo "Usage: install_ksu <user/repo> <ref>"
    exit 1
  fi

  URL="https://raw.githubusercontent.com/$REPO/$REF/kernel/setup.sh"
  log "Installing KernelSU from $REPO | $REF"
  curl -LSs "$URL" | bash -s "$REF"
}

susfs_included() {
  [ "$KSU_SUSFS" == "true" ]
  return $?
}

resolve_stock_identity() {
  local line="${STOCK_VERSION:-}"
  local release=""

  STOCK_LOCALVERSION=""
  STOCK_SUBLEVEL=""
  STOCK_BUILD_USER=""
  STOCK_BUILD_HOST=""
  STOCK_BUILD_TIMESTAMP=""
  STOCK_COMPILER=""

  line="${line#"${line%%[![:space:]]*}"}"
  line="${line%"${line##*[![:space:]]}"}"
  line="${line#Linux version }"

  if [[ "$line" == *" "* ]]; then
    local re='^([^ ]+) \(([A-Za-z0-9._-]+)@([A-Za-z0-9._-]+)\) \((.+)\) #[0-9]+ SMP (PREEMPT[A-Z_]* )?(.+)$'
    if [[ ! "$line" =~ $re ]]; then
      error "STOCK_VERSION is not a kernel version line"
      return 1
    fi
    release="${BASH_REMATCH[1]}"
    STOCK_BUILD_USER="${BASH_REMATCH[2]}"
    STOCK_BUILD_HOST="${BASH_REMATCH[3]}"
    STOCK_COMPILER="${BASH_REMATCH[4]}"
    STOCK_BUILD_TIMESTAMP="${BASH_REMATCH[6]}"

    if [[ ! "$STOCK_COMPILER" =~ ^[A-Za-z0-9\ .,:/+\(\)_-]+$ ]] || [[ ! "$STOCK_BUILD_TIMESTAMP" =~ ^[A-Za-z0-9\ :+-]+$ ]]; then
      error "STOCK_VERSION has unexpected characters in its compiler or build date"
      return 1
    fi
  else
    release="$line"
  fi

  if [[ "$release" =~ ^([0-9]+\.[0-9]+)\.([0-9]+)(-[A-Za-z0-9._+-]+)$ ]]; then
    if [ "${BASH_REMATCH[1]}" != "${LINUX_VERSION%.*}" ]; then
      error "STOCK_VERSION is a ${BASH_REMATCH[1]} kernel, but this build is ${LINUX_VERSION%.*}"
      return 1
    fi
    STOCK_SUBLEVEL="${BASH_REMATCH[2]}"
    STOCK_LOCALVERSION="${BASH_REMATCH[3]}"
  elif [[ "$release" =~ ^-[A-Za-z0-9._+-]+$ ]]; then
    STOCK_LOCALVERSION="$release"
  elif [ -n "$release" ]; then
    error "STOCK_VERSION release '$release' must look like 6.6.143-android15-8-g...-4k"
    return 1
  else
    local branch="" kmi_gen="" f
    for f in build.config.constants build.config.common; do
      [ -f "$f" ] || continue
      [ -n "$branch" ] || branch=$(sed -n 's/^BRANCH=//p' "$f" | head -n1)
      [ -n "$kmi_gen" ] || kmi_gen=$(sed -n 's/^KMI_GENERATION=//p' "$f" | head -n1)
    done
    [ -n "$branch" ] || branch="${GKI_BRANCH[$KERNEL_VERSION]:-}"

    local android_release sha
    android_release=$(echo "$branch" | sed -n 's/^\(android[0-9]\{2,\}\)-.*/\1/p')
    sha=$(git rev-parse --short=12 HEAD 2>/dev/null)

    if [ -z "$android_release" ] || [[ ! "$kmi_gen" =~ ^[0-9]+$ ]] || [ -z "$sha" ]; then
      error "Could not derive a stock release (BRANCH='$branch' KMI_GENERATION='$kmi_gen' sha='$sha')"
      return 1
    fi

    local defconfig_suffix
    defconfig_suffix=$(sed -n 's/^CONFIG_LOCALVERSION="\(.*\)"$/\1/p' "$DEFCONFIG_FILE" | tail -n1)
    STOCK_LOCALVERSION="-${android_release}-${kmi_gen}-g${sha}${defconfig_suffix}"
  fi

  if [ -z "$STOCK_BUILD_USER" ]; then
    if kernel_version_ge "$KERNEL_VERSION" "6.6"; then
      STOCK_BUILD_USER="kleaf"
    else
      STOCK_BUILD_USER="build-user"
    fi
    STOCK_BUILD_HOST="build-host"
  fi
}

find_autofdo_profile() {
  local p
  for p in gki/aarch64/afdo/kernel.afdo android/gki/aarch64/afdo/kernel.afdo; do
    if [ -f "$KSRC/$p" ]; then
      echo "$KSRC/$p"
      return 0
    fi
  done
  return 1
}

simplify_gh_url() {
  local URL="$1"
  echo "$URL" | sed "s|https://github.com/||g" | sed "s|.git||g"
}

config() {
  $KSRC/scripts/config --file $DEFCONFIG_FILE $@
}

log() { echo -e "[*] $*"; }
info() { log "$@"; }
success() { echo -e "[+] $*"; }
warning() { echo -e "[!] $*"; }
error() { echo -e "[-] $*"; }

assert_no_rejects() {
  local stage="${1:-patch}"
  local rejs
  rejs=$(find . -name "*.rej" -type f 2>/dev/null || true)
  if [ -n "$rejs" ]; then
    error "Rejected hunks detected after $stage:"
    echo "$rejs"
    for r in $rejs; do
      echo "=== $r ==="
      cat "$r" || true
    done
    return 1
  fi
  return 0
}

retry() {
    local max_attempts=5
    local delay=2
    local attempt=1

    while [ $attempt -le $max_attempts ]; do
        if "$@"; then
            return 0
        fi
        error "Command failed (attempt $attempt/$max_attempts): $*"
        log "Retrying in ${delay}s..."
        sleep $delay
        delay=$((delay + 1))
        attempt=$((attempt + 1))
    done

    error "Command failed after $max_attempts attempts: $*" >&2
    return 1
}

curl() { retry command curl "$@"; }
wget() { retry command wget "$@"; }

bash() {
    case "$*" in
        *curl*|*wget*|*git*clone*|*git*fetch*|*git*pull*|*git*push*|*git*ls-remote*|*git*submodule*)
            retry command bash "$@"
            ;;
        *)
            command bash "$@"
            ;;
    esac
}

git() {
    local cmd="$1"
    shift
    case "$cmd" in
        clone|fetch|pull|push|ls-remote|submodule)
            retry command git "$cmd" "$@"
            ;;
        *)
            command git "$cmd" "$@"
            ;;
    esac
}

export -f retry curl git wget bash

generate_gh_changelog() {
    local repo="$1"
    local branch="$2"
    local count="${3:-5}"
    local output="$4"

    gh api "repos/${repo}/commits?sha=${branch}&per_page=${count}" \
        --jq '.[] | "- [" + .sha[0:7] + "](" + .html_url + ") " + (.commit.message | split("\n")[0])' \
        > "$output"
}

apply_patch_file() {
    local patch="$1"
    local patch_data=""

    if [[ -n "$patch" && -f "$patch" ]]; then
        patch_data=$(cat "$patch")
        info "Applying: $(basename "$patch")"
    elif [[ -n "$patch" ]]; then
        patch_data="$patch"
        info "Applying patch from data"
    else
        patch_data=$(cat)
        info "Applying patch from stdin"
    fi

    [[ -z "$patch_data" ]] && { error "No patch data"; return 1; }

    if echo "$patch_data" | git apply --check - 2>/dev/null; then
        if echo "$patch_data" | git apply - 2>/dev/null; then
            success "Applied patch successfully"
            return 0
        fi
    fi

    warning "git apply failed, trying patch with fuzz"

    if ! echo "$patch_data" | patch -p1 --fuzz=3 --dry-run 2>/dev/null; then
        warning "Skipping: patch does not apply"
        return 1
    fi

    if echo "$patch_data" | patch -p1 --fuzz=3 2>/dev/null; then
        success "Applied patch with fuzz"
        return 0
    else
        error "Failed to apply patch"
        return 1
    fi
}

apply_kernel_patches() {
    local patch_dir="${1:-$KERNEL_PATCHES/common}"
    local failed=0

    [[ ! -d "$patch_dir" ]] && { error "$patch_dir not found"; return 1; }

    local patches=()
    while IFS= read -r -d '' patch; do
        patches+=("$patch")
    done < <(find "$patch_dir" -maxdepth 1 -type f \( -name "*.patch" -o -name "*.diff" \) -print0 | sort -z -V)

    [[ ${#patches[@]} -eq 0 ]] && { warning "No patches found in $patch_dir"; return 0; }

    info "Found ${#patches[@]} patches in $patch_dir"

    local ver_dir="$patch_dir/${KERNEL_VERSION:-none}"
    local skipped=0

    for patch in "${patches[@]}"; do
        local name base
        name=$(basename "$patch")
        base="${name%.*}"

        if [[ -f "$ver_dir/$base.skip" ]]; then
            info "Skipping $name on $KERNEL_VERSION: $(head -n1 "$ver_dir/$base.skip")"
            skipped=$((skipped + 1))
            continue
        fi

        if [[ -f "$ver_dir/$name" ]]; then
            info "Using $KERNEL_VERSION variant of $name"
            patch="$ver_dir/$name"
        fi

        if ! apply_patch_file "$patch"; then
            ((failed++))
        fi
    done

    local total=$((${#patches[@]} - skipped))
    [[ $failed -eq 0 ]] && success "All patches applied successfully ($total applied, $skipped skipped)" || warning "Applied $((total - failed))/$total patches, $failed failed"
    return $failed
}

apply_force_load_module_patch() {
    local file=""

    if [[ -f "kernel/module/version.c" ]]; then
        file="kernel/module/version.c"
    elif [[ -f "kernel/module.c" ]]; then
        file="kernel/module.c"
    else
        warning "Module file not found - skipping force load patch"
        return 0
    fi

    if grep -q "disagrees about version of symbol.*but ignore" "$file"; then
        success "Force load module patch already applied"
        return 0
    fi

    python3 - "$file" <<'PYEOF'
import re
import sys

path = sys.argv[1]
with open(path, "r") as f:
    content = f.read()

pattern = re.compile(
    r'(pr_warn\("%s: disagrees about version of symbol %s\\n",\s*'
    r'\n?\s*info->name, symname\);\s*\n\s*)return 0;'
)

def repl(m):
    prefix = m.group(1).replace(
        'disagrees about version of symbol %s\\n"',
        'disagrees about version of symbol %s, but ignore...\\n"',
    )
    return prefix + "return 1;"

new_content, n = pattern.subn(repl, content, count=1)
if n == 0:
    print("PATCH_PATTERN_NOT_FOUND", file=sys.stderr)
    sys.exit(1)

with open(path, "w") as f:
    f.write(new_content)
PYEOF

    if [[ $? -eq 0 ]]; then
        success "Force load module patch applied to $file"
    else
        warning "Force load module patch pattern not found in $file - skipping"
        return 1
    fi
}

apply_s2idle_wake_gate() {
    local file="drivers/base/power/wakeup.c"

    if [[ ! -f "$file" ]]; then
        warning "$file not found - skipping s2idle wake gate"
        return 0
    fi

    python3 - "$file" <<'PYEOF'
import re
import sys

path = sys.argv[1]
src = open(path).read()

m = re.search(r'^void pm_system_wakeup\(void\)\n\{\n(.*?)^\}\n', src, re.M | re.S)
if not m:
    print("FUNC_NOT_FOUND", file=sys.stderr)
    sys.exit(1)

body = m.group(1)
if "atomic_inc_return_relaxed(&pm_abort_suspend)" in body:
    sys.exit(2)

inc = "\tatomic_inc(&pm_abort_suspend);\n"
wake = "\ts2idle_wake();\n"
if body.count(inc) != 1 or body.count(wake) != 1 or body.index(inc) > body.index(wake):
    sys.stderr.write("UNEXPECTED_BODY\n" + m.group(0))
    sys.exit(1)

new_body = ("\tunsigned int abort_count;\n\n"
            + body.replace(inc, "\tabort_count = atomic_inc_return_relaxed(&pm_abort_suspend);\n")
                  .replace(wake, "\tif (abort_count == 1)\n\t\ts2idle_wake();\n"))
src = src[:m.start(1)] + new_body + src[m.end(1):]
open(path, "w").write(src)
PYEOF

    local rc=$?
    if [[ $rc -eq 2 ]]; then
        success "s2idle wake gate already present in $file"
    elif [[ $rc -eq 0 ]]; then
        success "s2idle wake gate applied to $file"
    else
        warning "s2idle wake gate not applied in $file"
        return 1
    fi
}

apply_extract_cert_key_pass_patch() {
    local file="certs/extract-cert.c"

    if [[ ! -f "$file" ]]; then
        warning "extract-cert.c not found - skipping key_pass patch"
        return 0
    fi

    if grep -q "ifdef USE_PKCS11_ENGINE" "$file" && grep -qB2 "static const char \*key_pass;" "$file" | grep -q "ifdef USE_PKCS11_ENGINE"; then
        success "extract-cert key_pass patch already applied"
        return 0
    fi

    sed -i '/^static const char \*key_pass;/i #ifdef USE_PKCS11_ENGINE' "$file"
    sed -i '/^static const char \*key_pass;/a #endif' "$file"

    sed -i 's/^\([[:space:]]*\)if (key_pass)$/\1#ifdef USE_PKCS11_ENGINE\n\1if (key_pass)/' "$file"
    sed -i '/ERR(!ENGINE_ctrl_cmd_string(e, "PIN", key_pass, 0), "Set PKCS#11 PIN");/a #endif' "$file"

    success "extract-cert key_pass patch applied via sed"
}

keep_gki_ll_max_header() {
    local file="include/linux/netdevice.h"
    local mesh_check='^# if defined(CONFIG_MAC80211_MESH)$'

    if grep -q "GKI's LL_MAX_HEADER" "$file"; then
        success "LL_MAX_HEADER already kept at GKI's value"
        return 0
    fi

    if ! grep -q "$mesh_check" "$file"; then
        warning "MAC80211_MESH check for LL_MAX_HEADER not found in $file - skipping"
        return 0
    fi

    sed -i "s|$mesh_check|# if 0 /* Keep GKI's LL_MAX_HEADER even with CONFIG_MAC80211_MESH */|" "$file"
    success "LL_MAX_HEADER kept at GKI's value with mesh enabled"
}

hide_counted_by_from_genksyms() {
    local file="include/linux/compiler_types.h"

    if grep -q "__counted_by hidden from genksyms" "$file" 2>/dev/null; then
        success "__counted_by already hidden from genksyms"
        return 0
    fi

    if ! grep -A1 '^#ifdef CONFIG_CC_HAS_COUNTED_BY$' "$file" 2>/dev/null | grep -q '^# define __counted_by(member)'; then
        info "No CONFIG_CC_HAS_COUNTED_BY __counted_by in $file - nothing to hide"
        return 0
    fi

    sed -i '/^#ifdef CONFIG_CC_HAS_COUNTED_BY$/{N;s|^#ifdef CONFIG_CC_HAS_COUNTED_BY\n\(# define __counted_by(member)\)|#if defined(CONFIG_CC_HAS_COUNTED_BY) \&\& !defined(__GENKSYMS__) /* __counted_by hidden from genksyms, GKI CRCs */\n\1|}' "$file"
    if grep -q "__counted_by hidden from genksyms" "$file"; then
        success "__counted_by hidden from genksyms (GKI's KMI CRCs)"
    else
        warning "Could not hide __counted_by from genksyms in $file"
    fi
}

default_init_on_free_on() {
    local decl='^static bool _init_on_free_enabled_early __read_mostly$'
    local file

    for file in mm/mm_init.c mm/page_alloc.c; do
        [[ -f "$file" ]] && grep -q "$decl" "$file" || continue
        if ! grep -q "init_on_free on by default" "$file"; then
            sed -i "/$decl/{n;s|= IS_ENABLED(CONFIG_INIT_ON_FREE_DEFAULT_ON);|= true; /* init_on_free on by default, GKI's KMI */|}" "$file"
        fi
        if grep -q "init_on_free on by default" "$file"; then
            success "init_on_free on by default ($file)"
            return 0
        fi
    done

    warning "init_on_free default not found - init_on_free stays off by default"
}

fix_task_mmu_corruption() {
    local file="fs/proc/task_mmu.c"
    local patch="$KERNEL_PATCHES/susfs/0001-fix-sync-task_mmu.c-SuSFS-patch-with-upstream.patch"

    if [[ ! -f "$file" ]]; then
        warning "task_mmu.c not found, skipping fix"
        return 0
    fi

    git checkout -- "$file"
    apply_patch_file "$patch"
}

fix_namespace_susfs_mount() {
    local file="fs/namespace.c"

    if [[ ! -f "$file" ]]; then
        warning "namespace.c not found - skipping fix"
        return 0
    fi

    if grep -q "#define CL_COPY_MNT_NS" "$file" && grep -q "extern struct static_key_true susfs_is_sdcard_android_data_not_decrypted" "$file"; then
        success "namespace.c SuSFS mount definitions already applied"
        return 0
    fi

    sed -i '/#include <linux\/mnt_idmapping.h>/a #ifdef CONFIG_KSU_SUSFS_SUS_MOUNT\n#include <linux/susfs_def.h>\n#endif' "$file"
    sed -i '/#include "internal.h"/a \\n#ifdef CONFIG_KSU_SUSFS_SUS_MOUNT\nextern bool susfs_is_current_ksu_domain(void);\nextern struct static_key_true susfs_is_sdcard_android_data_not_decrypted;\n\n#define CL_COPY_MNT_NS BIT(25)\n\n#endif' "$file"
    success "namespace.c SuSFS mount definitions added via sed"
}

cleanup_abi_gki_protected_exports() {
    local files_found=0

    for path in "android" "."; do
        if [[ -d "$path" ]] && compgen -G "$path/*protected_exports*" > /dev/null; then
            mkdir -p "$KMI_REF_DIR"
            cp "$path"/*protected_exports* "$KMI_REF_DIR/"
            rm -rf "$path"/*protected_exports*
            files_found=1
        fi
    done

    if [[ $files_found -eq 0 ]]; then
        success "No ABI GKI protected exports files found to remove"
    else
        success "Removed ABI GKI protected exports file(s)"
    fi
}

build_and_install_pahole() {
    local pahole_dir="$HOME/.local/src/pahole"
    local install_prefix="$HOME/.local"
    local bin_dir="$install_prefix/bin"
    local lib_dir="$install_prefix/lib"
    local start_dir
    start_dir="$(pwd)"

    export CCACHE_DIR="${CCACHE_DIR:-$HOME/.ccache}"
    export PATH="$bin_dir:$PATH"
    export LD_LIBRARY_PATH="$lib_dir${LD_LIBRARY_PATH:+:$LD_LIBRARY_PATH}"

    mkdir -p "$bin_dir" "$CCACHE_DIR"

    if command -v apt-get >/dev/null 2>&1; then
        sudo apt-get remove -y --purge dwarves pahole 2>/dev/null || true
        sudo apt-get autoremove -y 2>/dev/null || true
        hash -r
    fi

    local missing=()
    for pkg in cmake libdw-dev libelf-dev zlib1g-dev; do
        if ! dpkg -s "$pkg" &>/dev/null; then
            missing+=("$pkg")
        fi
    done
    if (( ${#missing[@]} )); then
        sudo apt-get update -qq
        sudo apt-get install -y -qq "${missing[@]}" || {
            error "failed to install build deps: ${missing[*]}"
            return 1
        }
    fi

    if [[ ! -d "$pahole_dir/.git" ]]; then
        rm -rf "$pahole_dir"
        git clone --depth=1 https://git.kernel.org/pub/scm/devel/pahole/pahole.git "$pahole_dir" || {
            error "failed to clone pahole"
            return 1
        }
    else
        git -C "$pahole_dir" fetch --depth=1 origin master
        git -C "$pahole_dir" reset --hard origin/master
    fi

    local build_dir="$pahole_dir/build"
    rm -rf "$build_dir"
    mkdir -p "$build_dir"
    cd "$build_dir" || return 1

    cmake \
        -DCMAKE_BUILD_TYPE=Release \
        -DCMAKE_INSTALL_PREFIX="$install_prefix" \
        -DCMAKE_C_COMPILER_LAUNCHER=ccache \
        -DCMAKE_CXX_COMPILER_LAUNCHER=ccache \
        -DCMAKE_INSTALL_RPATH="$lib_dir" \
        -DCMAKE_BUILD_WITH_INSTALL_RPATH=ON \
        -D__LIB=lib \
        .. || {
        error "cmake failed"
        cd "$start_dir"
        return 1
    }

    make -j"$(nproc)" || {
        error "pahole build failed"
        cd "$start_dir"
        return 1
    }

    make install || {
        error "pahole install failed"
        cd "$start_dir"
        return 1
    }

    cd "$start_dir"

    hash -r
    if ! command -v pahole >/dev/null 2>&1; then
        error "pahole not found in PATH after install"
        return 1
    fi
    if ! pahole --version >/dev/null 2>&1; then
        error "pahole found but fails to run"
        return 1
    fi

    success "pahole $(pahole --version | head -1) installed to $bin_dir"
    return 0
}

apply_susfs_patches() {
    log "Applying SUSFS patches"

    cp -R $SUSFS_PATCHES/fs/* ./fs
    cp -R $SUSFS_PATCHES/include/linux/* ./include/linux/

    if ! patch -p1 --fuzz=3 < "$SUSFS_PATCHES/50_add_susfs_in_${SUSFS_PATCH}.patch"; then
        if [ "$KERNEL_KMI" = "android13-5.15" ]; then
            fix_namespace_susfs_mount
        else
            error "SUSFS patch failed on $SUSFS_PATCH"
            assert_no_rejects "SUSFS" || true
            return 1
        fi
    fi

    if [ "$KERNEL_VERSION" = "6.12" ]; then
      fix_task_mmu_corruption
    fi

    assert_no_rejects "SUSFS" || return 1

    SUSFS_VERSION=$(grep -E '^#define SUSFS_VERSION' ./include/linux/susfs.h | cut -d' ' -f3 | sed 's/"//g')
    echo "SUSFS_VERSION=$SUSFS_VERSION" >> $GITHUB_ENV
}

register_bakasu_susfs_types() {
    local ksu_dir="KernelSU"
    local sepolicy="$ksu_dir/kernel/selinux/sepolicy.c"
    local patch="$PATCHES_DIR/0001-feat-susfs-register-injected-sepolicy-types.patch"
    local start="$PWD"

    if [ ! -f "$sepolicy" ]; then
        error "BakaSU sepolicy.c not found at $sepolicy"
        return 1
    fi

    if grep -q "susfs_add_sus_type" "$sepolicy"; then
        success "BakaSU already registers injected sepolicy types with SuSFS, skipping"
        return 0
    fi

    log "Wiring BakaSU sepolicy injection into SuSFS (sus_type + avd spoof)"
    cd "$ksu_dir"
    if ! apply_patch_file "$patch"; then
        cd "$start"
        error "Failed to register BakaSU injected sepolicy types with SuSFS"
        return 1
    fi
    cd "$start"
    success "BakaSU sepolicy types registered with SuSFS"
}

apply_prism_nomount() {
    local nm_dir="$WORKDIR/nomount-suite"
    local hl="$nm_dir/hookless"
    local integ="$hl/patches/nomount_kernel_integration.patch"
    local ioctl_patch

    if kernel_version_ge "$KERNEL_VERSION" "5.10"; then
        ioctl_patch="$hl/patches/nomount_fionread_do_vfs_ioctl.patch"
    else
        ioctl_patch="$hl/patches/nomount_fionread_file_ioctl.patch"
    fi

    log "Cloning Prism (Bouteillepleine/NoMount-Suite) hookless engine"
    rm -rf "$nm_dir"
    git clone -q --depth=1 -b main "https://github.com/Bouteillepleine/NoMount-Suite.git" "$nm_dir"

    cp "$hl/src/nomount.c" "$KSRC/fs/nomount.c"
    cp "$hl/src/nomount.h" "$KSRC/fs/nomount.h"
    # Netlink proto 29 collides with Motorola Goodix FOD (gf_fod_tee.c GF_NETLINK_ROUTE=29);
    # move Prism to unused proto 28 (requires matching nm built with NOMOUNT_NL_PROTO=28).
    sed -i -E 's/^[[:space:]]*#define[[:space:]]+NOMOUNT_NL_PROTO[[:space:]]+29([[:space:]]|$)/#define NOMOUNT_NL_PROTO 28\1/' "$KSRC/fs/nomount.h"
    grep -qE '^[[:space:]]*#define[[:space:]]+NOMOUNT_NL_PROTO[[:space:]]+28([[:space:]]|$)' "$KSRC/fs/nomount.h" || {
        error "Failed to set NOMOUNT_NL_PROTO 28 in fs/nomount.h"
        return 1
    }

    local integ_no_mmu="/tmp/nomount_integ_no_mmu.patch"
    python3 - "$integ" "$integ_no_mmu" <<'PYEOF'
import re
import sys

src = open(sys.argv[1], "r", encoding="utf-8").read()
parts = re.split(r'(?m)^(?=diff --git )', src)
kept = [p for p in parts if p.startswith("diff --git ") and "a/fs/proc/task_mmu.c" not in p]
if len(kept) != 3:
    raise SystemExit(f"Expected 3 non-task_mmu hunks in nomount_kernel_integration.patch, got {len(kept)}")
open(sys.argv[2], "w", encoding="utf-8").write("".join(kept))
PYEOF

    log "Applying Prism integration hunks (fs/Kconfig, fs/Makefile, fs/xattr.c) at --fuzz=0"
    patch -p1 --fuzz=0 < "$integ_no_mmu"
    rm -f "$integ_no_mmu"

    log "Applying Prism hook in fs/proc/task_mmu.c::show_map_vma()"
    python3 - <<'PYEOF'
import re

path = "fs/proc/task_mmu.c"
src = open(path, "r", encoding="utf-8").read()
m = re.search(r'(show_map_vma\(.*?\)\n\{)(.*?)(^\}\n)', src, re.M | re.S)
if not m:
    raise SystemExit("FATAL: show_map_vma() not found in fs/proc/task_mmu.c")

body = m.group(2)
if "vfs_map_meta_override(" not in body:
    anchor = "\t\tdev = inode->i_sb->s_dev;\n\t\tino = inode->i_ino;\n"
    after = "\t\tpgoff = ((loff_t)vma->vm_pgoff) << PAGE_SHIFT;"
    target = anchor + after
    if body.count(target) != 1:
        raise SystemExit("FATAL: expected unique dev/ino/pgoff anchor in show_map_vma()")
    insert = (
        "#ifdef CONFIG_NOMOUNT\n"
        "\t\t{ extern void vfs_map_meta_override(const struct inode *,\n"
        "\t\t\t\t\t\t  dev_t *, unsigned long *);\n"
        "\t\t  vfs_map_meta_override(inode, &dev, &ino); }\n"
        "#endif\n"
    )
    new_body = body.replace(target, anchor + insert + after, 1)
    src = src[:m.start(2)] + new_body + src[m.end(2):]
    open(path, "w", encoding="utf-8").write(src)
PYEOF

    log "Applying Prism size/open hooks ($(basename "$ioctl_patch")) at --fuzz=0"
    patch -p1 --fuzz=0 < "$ioctl_patch"

    assert_no_rejects "Prism (NoMount-Suite)"

    log "Verifying Prism hook placement inside target functions"
    python3 - "${KSU_SUSFS:-false}" <<'PYEOF'
import re
import sys

susfs_on = sys.argv[1].lower() == "true"

def func_body(path, fname):
    src = open(path, "r", encoding="utf-8").read()
    m = re.search(r'\b' + re.escape(fname) + r'\([^;{]*?\)\n\{(.*?)^\}\n', src, re.M | re.S)
    if not m:
        raise SystemExit(f"FATAL: function {fname}() not found in {path}")
    return m.group(1)

assert "config NOMOUNT" in open("fs/Kconfig").read(), "config NOMOUNT missing from fs/Kconfig"
assert "obj-$(CONFIG_NOMOUNT) += nomount.o" in open("fs/Makefile").read(), "nomount.o missing from fs/Makefile"
assert "NOMOUNT_NL_PROTO 28" in open("fs/nomount.h").read(), "NOMOUNT_NL_PROTO 28 missing from fs/nomount.h"

show_body = func_body("fs/proc/task_mmu.c", "show_map_vma")
assert "vfs_map_meta_override(" in show_body, "vfs_map_meta_override missing from show_map_vma()"
if susfs_on:
    assert "susfs_sus_kstat_spoof_show_map_vma(" in show_body, "susfs_sus_kstat_spoof_show_map_vma missing from show_map_vma()"

xattr_body = func_body("fs/xattr.c", "vfs_getxattr")
assert "nm_inode_hidden_from_caller(" in xattr_body, "nm_inode_hidden_from_caller missing from vfs_getxattr()"

ioctl_src = open("fs/ioctl.c").read()
assert "nm_fioqsize_bytes(" in ioctl_src and "nm_fionread_isize(" in ioctl_src, "ioctl hooks missing"
assert "nm_lock_eof(" in open("fs/locks.c").read(), "nm_lock_eof missing from fs/locks.c"

open_body = func_body("fs/namei.c", "do_open")
assert "nm_open_gate(" in open_body, "nm_open_gate missing from do_open()"
print("[+] All Prism & SUSFS hook assertions passed!")
PYEOF

    success "Prism (NoMount-Suite) hookless engine applied and verified"
}

clone_susfs() {
    DEPTH=${1:-1}
    local pin="${GKI_SUSFS_COMMIT[$KERNEL_VERSION]:-}"

    if [ ! -d "$SUSFS_DIR" ]; then
        if [ -n "$pin" ]; then
            log "Cloning $SUSFS_URL (branch $SUSFS_BRANCH) to pin commit $pin"
            git clone -q --single-branch -b "$SUSFS_BRANCH" "$SUSFS_URL" "$SUSFS_DIR"
        else
            log "Cloning $SUSFS_URL (branch $SUSFS_BRANCH, depth $DEPTH, no pin)"
            git clone --depth=$DEPTH -q "$SUSFS_URL" -b "$SUSFS_BRANCH" "$SUSFS_DIR"
        fi
    else
        log "$SUSFS_DIR already exists, reusing existing clone"
    fi

    if [ -n "$pin" ]; then
        git -C "$SUSFS_DIR" fetch -q origin "$pin" 2>/dev/null || true
        if ! git -C "$SUSFS_DIR" checkout -q "$pin"; then
            error "Failed to checkout pinned commit $pin for KERNEL_VERSION=$KERNEL_VERSION on branch $SUSFS_BRANCH"
            exit 1
        fi
        success "Commit pin $pin applied for KERNEL_VERSION=$KERNEL_VERSION (branch $SUSFS_BRANCH)"
    else
        log "No commit pin configured for KERNEL_VERSION=$KERNEL_VERSION, using branch $SUSFS_BRANCH tip"
    fi

    log "susfs4ksu HEAD is now $(git -C "$SUSFS_DIR" rev-parse HEAD)"
}
