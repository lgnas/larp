# Shared helpers for larp Linux build, setup, and launch scripts.
# Sourced by linux/build.sh, linux/setup.sh, and linux/run.sh.

larp_repo_root() {
  local script_dir
  script_dir="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd -P)"
  (cd "$script_dir/.." && pwd -P)
}

larp_abspath() {
  local p="$1"
  if command -v realpath >/dev/null 2>&1; then
    realpath -m "$p"
  elif command -v readlink >/dev/null 2>&1; then
    readlink -f "$p" 2>/dev/null || printf '%s\n' "$p"
  else
    printf '%s\n' "$p"
  fi
}

larp_is_inside_repo() {
  local candidate repo
  candidate="$(larp_abspath "$1")"
  repo="$(larp_abspath "$2")"
  [[ "$candidate" == "$repo" || "$candidate" == "$repo/"* ]]
}

larp_toolchain_channel() {
  local repo_root="$1"
  local file="$repo_root/rust-toolchain.toml"
  local channel=""
  if [[ -f "$file" ]]; then
    channel="$(sed -n 's/^[[:space:]]*channel[[:space:]]*=[[:space:]]*"\([^"]*\)".*/\1/p' "$file" | head -n 1)"
  fi
  printf '%s\n' "${channel:-1.98.1}"
}

larp_to_wine_path() {
  local abs
  abs="$(larp_abspath "$1")"
  printf 'Z:%s\n' "${abs//\//\\}"
}

# Sources linux.env (variables already set in the environment keep their
# values), then sets LARP_LINUX_DATA and LARP_LINUX_CACHE where they are still
# unset. One function, so that a `declare` in linux.env reaches the defaults.
larp_load_dirs() {
  local cfg="${LARP_LINUX_CONFIG:-${XDG_CONFIG_HOME:-$HOME/.config}/larp/linux.env}"
  local -a saved_names=()
  local -A saved_vals=()
  local var

  # Preserve caller-provided environment overrides when sourcing linux.env defaults.
  while IFS= read -r var; do
    [[ -n "$var" ]] || continue
    if [[ -n "${!var+x}" ]]; then
      saved_names+=("$var")
      saved_vals["$var"]="${!var}"
    fi
  done < <(compgen -e LARP_ || true; printf '%s\n' WINEPREFIX PROTONPATH GAMEID VKD3D_CONFIG RADV_EXPERIMENTAL AMD_VULKAN_ICD VK_DRIVER_FILES VK_ICD_FILENAMES)

  if [[ -f "$cfg" && "$cfg" != "/dev/null" ]]; then
    local allexport_was=0
    [[ $- == *a* ]] && allexport_was=1
    set -a
    # shellcheck source=/dev/null
    source "$cfg"
    if [[ "$allexport_was" -eq 0 ]]; then
      set +a
    fi
  fi

  for var in "${saved_names[@]}"; do
    export "$var=${saved_vals[$var]}"
  done

  if [[ -n "${LARP_HOME:-}" ]]; then
    LARP_LINUX_DATA="${LARP_LINUX_DATA:-$LARP_HOME}"
    LARP_LINUX_CACHE="${LARP_LINUX_CACHE:-$LARP_HOME/cache}"
  else
    LARP_LINUX_DATA="${LARP_LINUX_DATA:-${XDG_DATA_HOME:-$HOME/.local/share}/larp}"
    LARP_LINUX_CACHE="${LARP_LINUX_CACHE:-${XDG_CACHE_HOME:-$HOME/.cache}/larp}"
  fi
}

larp_load_config() {
  local repo_root="$1"
  larp_load_dirs

  if larp_is_inside_repo "$LARP_LINUX_DATA" "$repo_root"; then
    printf 'error: LARP_LINUX_DATA (%s) must be outside the larp repo (%s) because of .larp-root.\n' "$LARP_LINUX_DATA" "$repo_root" >&2
    return 1
  fi
  if larp_is_inside_repo "$LARP_LINUX_CACHE" "$repo_root"; then
    printf 'error: LARP_LINUX_CACHE (%s) must be outside the larp repo (%s) because of .larp-root.\n' "$LARP_LINUX_CACHE" "$repo_root" >&2
    return 1
  fi

  export WINEPREFIX="${WINEPREFIX:-$LARP_LINUX_DATA/pfx}"
  if larp_is_inside_repo "$WINEPREFIX" "$repo_root"; then
    printf 'error: WINEPREFIX (%s) must be outside the larp repo (%s) because of .larp-root.\n' "$WINEPREFIX" "$repo_root" >&2
    return 1
  fi

  export LARP_LINUX_DATA
  export LARP_LINUX_CACHE
  export LARP_LINUX_DLSS_DIR="${LARP_LINUX_DLSS_DIR:-$LARP_LINUX_DATA/dlss}"
  export LARP_LINUX_FSR_DIR="${LARP_LINUX_FSR_DIR:-$LARP_LINUX_DATA/fsr}"
  export LARP_LINUX_LOG="${LARP_LINUX_LOG:-$LARP_LINUX_DATA/play.log}"
}

# Whether the Proton at $1 can run FSR 4 in place of FSR 3.1.
larp_proton_has_fsr4() {
  [[ -f "$1/proton" ]] &&
    grep -q 'PROTON_FSR4_UPGRADE' "$1/proton" 2>/dev/null &&
    grep -aq 'UpdateFfxApiProviderEx' "$1/files/lib/wine/x86_64-windows/amdxc64.dll" 2>/dev/null
}

# Whether a Vulkan ICD manifest file or directory entry selects Mesa RADV.
larp_icd_entry_is_radv() {
  local entry="$1"
  if [[ -d "$entry" ]]; then
    local f
    for f in "$entry"/*.json; do
      [[ -f "$f" ]] || continue
      if larp_icd_entry_is_radv "$f"; then
        return 0
      fi
    done
    return 1
  fi
  local base="${entry##*/}"
  base="${base,,}"
  if [[ "$base" == *radeon_icd* || "$base" == *radv* ]]; then
    return 0
  fi
  [[ -f "$entry" && -r "$entry" ]] && grep -qi 'libvulkan_radeon' "$entry" 2>/dev/null
}

# Whether an existing Vulkan ICD manifest file is a non-RADV AMD driver
# (AMDVLK or AMDGPU-PRO).
larp_icd_manifest_is_non_radv_amd() {
  local file="$1"
  if larp_icd_entry_is_radv "$file"; then
    return 1
  fi
  local base="${file##*/}"
  base="${base,,}"
  if [[ "$base" == amd_icd*.json || "$base" == amd_pro_icd*.json || "$base" == amdvlk*.json ]]; then
    return 0
  fi
  [[ -f "$file" && -r "$file" ]] && grep -Eqi 'amdvlk|amdgpu-pro' "$file" 2>/dev/null
}

# Whether the active Linux Vulkan setup targets AMD RADV (rather than NVIDIA,
# AMDVLK, or AMDGPU-PRO).
larp_using_radv() {
  local gpu="${1:-$(larp_detect_gpu)}"
  [[ "$gpu" == "amd" ]] || return 1

  # Explicit AMD Vulkan ICD selection (e.g. AMD_VULKAN_ICD=AMDVLK or PRO).
  if [[ -n "${AMD_VULKAN_ICD:-}" ]]; then
    local icd_choice="${AMD_VULKAN_ICD,,}"
    if [[ "$icd_choice" != "radv" ]]; then
      return 1
    fi
  fi

  # Explicit Vulkan loader driver list (VK_DRIVER_FILES supersedes
  # VK_ICD_FILENAMES per the Vulkan loader specification).
  local driver_files="${VK_DRIVER_FILES:-${VK_ICD_FILENAMES:-}}"
  if [[ -n "$driver_files" ]]; then
    local -a entries=()
    local entry
    IFS=':' read -r -a entries <<< "$driver_files" || true
    for entry in "${entries[@]}"; do
      [[ -n "$entry" ]] || continue
      if larp_icd_entry_is_radv "$entry"; then
        return 0
      fi
    done
    return 1
  fi

  # No explicit driver override: inspect installed Vulkan ICD manifests.
  # linux/run.sh defaults AMD_VULKAN_ICD to RADV, so RADV is active whenever a
  # RADV manifest is present; treat the host as non-RADV when AMDVLK or
  # AMDGPU-PRO manifests exist without any RADV manifest.
  local -a icd_dirs=()
  if [[ -n "${LARP_VULKAN_ICD_DIRS+x}" ]]; then
    if [[ -n "$LARP_VULKAN_ICD_DIRS" ]]; then
      IFS=':' read -r -a icd_dirs <<< "$LARP_VULKAN_ICD_DIRS" || true
    fi
  else
    icd_dirs=(
      "${XDG_CONFIG_HOME:-$HOME/.config}/vulkan/icd.d"
      "/etc/vulkan/icd.d"
      "${XDG_DATA_HOME:-$HOME/.local/share}/vulkan/icd.d"
      "/usr/local/share/vulkan/icd.d"
      "/usr/share/vulkan/icd.d"
      "/run/opengl-driver/share/vulkan/icd.d"
      "/opt/amdgpu-pro/etc/vulkan/icd.d"
    )
    if [[ -n "${XDG_DATA_DIRS:-}" ]]; then
      local -a xdg_dirs=()
      local d
      IFS=':' read -r -a xdg_dirs <<< "$XDG_DATA_DIRS" || true
      for d in "${xdg_dirs[@]}"; do
        [[ -n "$d" ]] && icd_dirs+=("$d/vulkan/icd.d")
      done
    fi
  fi

  local dir manifest has_radv=0 has_other_amd=0
  for dir in "${icd_dirs[@]}"; do
    [[ -d "$dir" ]] || continue
    for manifest in "$dir"/*.json; do
      [[ -f "$manifest" ]] || continue
      if larp_icd_entry_is_radv "$manifest"; then
        has_radv=1
      elif larp_icd_manifest_is_non_radv_amd "$manifest"; then
        has_other_amd=1
      fi
    done
  done

  if [[ "$has_radv" -eq 1 ]]; then
    return 0
  fi
  if [[ "$has_other_amd" -eq 1 ]]; then
    return 1
  fi
  # No AMD ICD manifests discoverable (e.g. non-standard container/CI): fall
  # back to RADV since linux/run.sh defaults AMD_VULKAN_ICD=RADV on AMD.
  return 0
}

# Whether the Proton directory at $1 is known to crash/abort on AMD RADV during
# auto-selection (explicit PROTONPATH still overrides).
larp_proton_radv_skip() {
  local cand="$1"
  local name="${cand##*/}"
  local minor ver cachy_date

  # GE-Proton 11 before 11-16 crashes RADV once host ray tracing starts
  # (11-3 seen). Match both GE-Proton11-3 and official tarball names like
  # GE-Proton11-3-x86_64.
  if [[ "$name" =~ ^GE-Proton11-([0-9]+)(-|$) ]]; then
    minor="${BASH_REMATCH[1]}"
    if ((10#$minor < 16)); then
      return 0
    fi
  fi

  # Older proton-cachyos 11.0 builds (e.g. 20261015) bundle pre-fix
  # vkd3d-proton and abort on RADV frame 1; 20261120 is a conservative cutoff
  # ahead of late-Nov/Dec builds with updated vkd3d-proton.
  if [[ "$name" == proton-cachyos* ]] && [[ -f "$cand/version" ]]; then
    ver="$(<"$cand/version")"
    if [[ "$ver" =~ cachyos-11\.0-([0-9]{8})(-|$) ]]; then
      cachy_date="${BASH_REMATCH[1]}"
      if ((10#$cachy_date < 20261120)); then
        return 0
      fi
    fi
  fi

  return 1
}

# Whether a GE-Proton folder name is a build whose vkd3d-proton has the
# dxil-spirv structurizer fix (GE-Proton11-16 and later, GE-Proton12+): older
# ones translate some of the title's shaders into SPIR-V a driver can crash on.
larp_ge_proton_fixed() {
  local name="${1##*/}"
  if [[ "$name" =~ ^GE-Proton([0-9]+)-([0-9]+)(-|$) ]]; then
    local major="${BASH_REMATCH[1]}" minor="${BASH_REMATCH[2]}"
    if ((10#$major > 11)) || { ((10#$major == 11)) && ((10#$minor >= 16)); }; then
      return 0
    fi
  fi
  return 1
}

# The newest Proton under the given Steam roots' compatibilitytools.d, or the
# system-wide one ($LARP_SYSTEM_COMPAT_TOOLS, /usr/share/steam/compatibilitytools.d),
# that can run FSR 4; nothing when there is none. Newest by the folder's name
# (GE-Proton11-16 before GE-Proton11-3), whichever root it is under.
larp_find_fsr4_proton() {
  local root cand
  local system="${LARP_SYSTEM_COMPAT_TOOLS:-/usr/share/steam/compatibilitytools.d}"
  local tier name
  local use_radv=0
  if larp_using_radv amd; then
    use_radv=1
  fi
  while IFS=$'\t' read -r tier name cand; do
    # GE-Proton 11 before 11-16 is never picked for FSR 4 on AMD (as in
    # v1.2.3-linux.1): besides the RADV ray-tracing crash, its vkd3d-proton's
    # dxil-spirv mistranslates some of the title's shaders on any driver.
    # The proton-cachyos date guard stays RADV-only.
    if [[ "$name" =~ ^GE-Proton ]] && ! larp_ge_proton_fixed "$name" \
      && [[ "$name" =~ ^GE-Proton11-([0-9]+)(-|$) ]]; then
      continue
    fi
    if [[ "$use_radv" -eq 1 ]] && larp_proton_radv_skip "$cand"; then
      continue
    fi
    if larp_proton_has_fsr4 "$cand"; then
      printf '%s\n' "$cand"
      return 0
    fi
  done < <(
    {
      for root in "$@"; do
        [[ -d "$root/compatibilitytools.d" ]] && compgen -G "$root/compatibilitytools.d/*" 2>/dev/null
      done
      [[ -d "$system" ]] && compgen -G "$system/*" 2>/dev/null
    } | while IFS= read -r cand; do
      name="${cand##*/}"
      # Prefer GE-Proton over lowercase system compatibility tools (e.g.
      # proton-cachyos-slr), which would otherwise outrank uppercase "GE-*"
      # under reverse ASCII version sort regardless of build recency.
      # (Only a GE-Proton with the shader translation fix; older ones go
      # with the rest.)
      if [[ "$name" == GE-Proton* ]] && larp_ge_proton_fixed "$name"; then
        tier=2
      else
        tier=1
      fi
      printf '%s\t%s\t%s\n' "$tier" "$name" "$cand"
    done | sort -t$'\t' -k1,1nr -k2,2Vr
  )
  return 1
}

larp_find_proton() {
  if [[ -n "${PROTONPATH:-}" ]]; then
    if [[ -f "$PROTONPATH/proton" ]]; then
      printf '%s\n' "$PROTONPATH"
      return 0
    fi
    return 1
  fi

  local steam_roots=(
    "$HOME/.local/share/Steam"
    "$HOME/.steam/root"
    "$HOME/.steam/steam"
    "$HOME/.var/app/com.valvesoftware.Steam/.local/share/Steam"
  )
  local system="${LARP_SYSTEM_COMPAT_TOOLS:-/usr/share/steam/compatibilitytools.d}"
  # Also discover secondary Steam library folders from libraryfolders.vdf (#720).
  local -a library_roots=()
  local -A seen_roots=()
  local -a skipped_radv=()
  local -A seen_skipped=()
  local root vdf lib cand gpu skip_name use_radv=0
  gpu="$(larp_detect_gpu)"
  if larp_using_radv "$gpu"; then
    use_radv=1
  fi

  # AMD: first a Proton that can turn FSR 3.1 into FSR 4 (PROTON_FSR4_UPGRADE)
  # and offer FSR's ML frame generation (an amdxc64.dll exporting
  # UpdateFfxApiProviderEx): GE-Proton 11, proton-cachyos. Proton
  # Experimental runs FSR 3.1 only.
  if [[ "$gpu" == "amd" ]]; then
    cand="$(larp_find_fsr4_proton "${steam_roots[@]}" || true)"
    if [[ -n "$cand" ]]; then
      printf '%s\n' "$cand"
      return 0
    fi
  fi
  for root in "${steam_roots[@]}"; do
    [[ -d "$root" ]] || continue
    if [[ -z "${seen_roots[$root]:-}" ]]; then
      seen_roots["$root"]=1
      library_roots+=("$root")
    fi
    for vdf in "$root/steamapps/libraryfolders.vdf" "$root/config/libraryfolders.vdf"; do
      [[ -r "$vdf" ]] || continue
      while IFS= read -r lib; do
        [[ -n "$lib" && -d "$lib" ]] || continue
        if [[ -z "${seen_roots[$lib]:-}" ]]; then
          seen_roots["$lib"]=1
          library_roots+=("$lib")
        fi
      done < <(sed -n 's/^[[:space:]]*"path"[[:space:]]*"\([^"]*\)".*/\1/p' "$vdf" | sed 's/\\\\/\//g')
    done
  done

  for root in "${library_roots[@]}"; do
    cand="$root/steamapps/common/Proton - Experimental"
    if [[ -f "$cand/proton" ]]; then
      printf '%s\n' "$cand"
      return 0
    fi
  done

  # Next a GE-Proton with the shader translation fix, in any library: stable
  # Proton 11.0 and older GE-Proton builds ship a vkd3d-proton whose
  # dxil-spirv cannot structure some of the title's shaders.
  for root in "${library_roots[@]}"; do
    while IFS= read -r cand; do
      if [[ -f "$cand/proton" ]] && larp_ge_proton_fixed "$cand"; then
        printf '%s\n' "$cand"
        return 0
      fi
    done < <((compgen -G "$root/compatibilitytools.d/GE-Proton*" 2>/dev/null || true) | sort -Vr)
  done

  for root in "${library_roots[@]}"; do
    while IFS= read -r cand; do
      if [[ -f "$cand/proton" ]]; then
        printf '%s\n' "$cand"
        return 0
      fi
    done < <(compgen -G "$root/steamapps/common/Proton *" 2>/dev/null | sort -Vr)

    while IFS= read -r cand; do
      if [[ -f "$cand/proton" ]]; then
        if [[ "$use_radv" -eq 1 ]] && larp_proton_radv_skip "$cand"; then
          skip_name="${cand##*/}"
          if [[ -z "${seen_skipped[$skip_name]:-}" ]]; then
            seen_skipped["$skip_name"]=1
            skipped_radv+=("$skip_name")
          fi
          continue
        fi
        printf '%s\n' "$cand"
        return 0
      fi
    done < <(
      (compgen -G "$root/compatibilitytools.d/GE-Proton*" 2>/dev/null || true) | sort -Vr
      (compgen -G "$root/compatibilitytools.d/proton-cachyos*" 2>/dev/null || true) | sort -Vr
    )
  done

  if [[ -d "$system" ]]; then
    while IFS= read -r cand; do
      if [[ -f "$cand/proton" ]]; then
        if [[ "$use_radv" -eq 1 ]] && larp_proton_radv_skip "$cand"; then
          skip_name="${cand##*/}"
          if [[ -z "${seen_skipped[$skip_name]:-}" ]]; then
            seen_skipped["$skip_name"]=1
            skipped_radv+=("$skip_name")
          fi
          continue
        fi
        printf '%s\n' "$cand"
        return 0
      fi
    done < <(
      (compgen -G "$system/GE-Proton*" 2>/dev/null || true) | sort -Vr
      (compgen -G "$system/proton-*" 2>/dev/null || true) | sort -Vr
    )
  fi

  if [[ "${#skipped_radv[@]}" -gt 0 ]]; then
    printf 'note: skipped known-incompatible Proton on AMD RADV: %s\n' "${skipped_radv[*]}" >&2
    printf '      install GE-Proton 11-16+ or Proton Experimental, or set PROTONPATH explicitly.\n' >&2
  fi

  return 1
}

larp_detect_gpu() {
  local override="${LARP_LINUX_GPU:-auto}"
  override="${override,,}"
  case "$override" in
    nvidia|amd)
      printf '%s\n' "$override"
      return 0
      ;;
  esac

  local drm_dir="${LARP_DRM_SYSFS:-/sys/class/drm}"
  local vendor_file vendor has_nvidia=0 has_amd=0
  for vendor_file in "$drm_dir"/card*/device/vendor; do
    [[ -r "$vendor_file" ]] || continue
    vendor="$(<"$vendor_file")"
    vendor="${vendor,,}"
    case "$vendor" in
      0x10de) has_nvidia=1 ;;
      0x1002) has_amd=1 ;;
    esac
  done

  if [[ "$has_nvidia" -eq 1 ]]; then
    printf 'nvidia\n'
  elif [[ "$has_amd" -eq 1 ]]; then
    printf 'amd\n'
  else
    printf 'unknown\n'
  fi
}

larp_wine_system32_dir() {
  printf '%s/pfx/drive_c/windows/system32\n' "$WINEPREFIX"
}

larp_has_native_d3dcompiler() {
  local dll size
  dll="$(larp_wine_system32_dir)/d3dcompiler_47.dll"
  [[ -f "$dll" ]] || return 1
  if command -v stat >/dev/null 2>&1; then
    size="$(stat -c '%s' "$dll" 2>/dev/null || echo 0)"
  else
    size="$(wc -c < "$dll" 2>/dev/null || echo 0)"
  fi
  [[ "$size" -ge 1000000 ]]
}
larp_has_old_d3dcompiler() {
  local dll
  dll="$(larp_wine_system32_dir)/d3dcompiler_47.dll"
  [[ -f "$dll" ]] && [[ "$(sha256sum "$dll" | cut -d ' ' -f 1)" == "e994847e01a6f1e4cbdc5a864616ac262f67ee4f14db194984661a8d927ab7f4" ]]
}


larp_find_nvidia_wine_dir() {
  local dirs=(
    "/run/opengl-driver/lib/nvidia/wine"
    "/usr/lib/nvidia/wine"
    "/usr/lib64/nvidia/wine"
    "/usr/lib/x86_64-linux-gnu/nvidia/wine"
    "/usr/lib/x86_64-linux-gnu/GL/default/lib/nvidia/wine"
  )
  local d
  for d in "${dirs[@]}"; do
    if [[ -d "$d" ]]; then
      printf '%s\n' "$d"
      return 0
    fi
  done
  return 1
}

larp_collect_pv_paths() {
  local -a raw_paths=()
  local item existing target parent

  if [[ -n "${PRESSURE_VESSEL_FILESYSTEMS_RW:-}" ]]; then
    IFS=':' read -r -a existing <<< "$PRESSURE_VESSEL_FILESYSTEMS_RW"
    raw_paths+=("${existing[@]}")
  fi

  for item in "$@"; do
    [[ -n "$item" ]] || continue
    if [[ -e "$item" ]]; then
      if [[ -L "$item" ]]; then
        target="$(realpath -e "$item" 2>/dev/null || true)"
        if [[ -n "$target" ]]; then
          parent="$target"
          [[ -f "$parent" ]] && parent="$(dirname "$parent")"
          raw_paths+=("$parent")
        fi
      fi
      parent="$(larp_abspath "$item")"
      [[ -f "$parent" ]] && parent="$(dirname "$parent")"
      raw_paths+=("$parent")
    else
      raw_paths+=("$(larp_abspath "$item")")
    fi
  done

  local -A seen=()
  local -a filtered=()
  local p
  for p in "${raw_paths[@]}"; do
    [[ -n "$p" && "$p" != *:* ]] || continue
    case "$p" in
      /|/home|/home/*|/tmp|/tmp/*|/usr|/usr/*|/var|/var/*|/etc|/etc/*|/run|/run/*|/dev|/dev/*|/proc|/proc/*|/sys|/sys/*|/nix|/nix/*)
        continue
        ;;
    esac
    if [[ -z "${seen[$p]:-}" ]]; then
      seen["$p"]=1
      filtered+=("$p")
    fi
  done

  local IFS=':'
  printf '%s\n' "${filtered[*]:-}"
}

# The cache directory larp_load_config settles on, without its checks. A script
# that has not loaded the configuration (build.sh) gets it from a subshell, so
# that nothing from linux.env reaches its environment.
larp_cache_dir() {
  if [[ -n "${LARP_LINUX_CACHE:-}" ]]; then
    printf '%s\n' "$LARP_LINUX_CACHE"
  else
    (larp_load_dirs >/dev/null && printf '%s\n' "$LARP_LINUX_CACHE")
  fi
}

# Every file of the checkout that flake.nix reads, itself included. All of
# them sit in the root of the checkout.
LARP_NIX_FLAKE_FILES=(flake.nix flake.lock)

# Percent-encodes a path for use in a `path:` flake reference, which is a URL:
# a space, `#`, `?` or `%` in it would otherwise be misread or rejected.
larp_url_encode_path() {
  local LC_ALL=C s="$1" out="" c i
  for ((i = 0; i < ${#s}; i++)); do
    c="${s:i:1}"
    case "$c" in
      [A-Za-z0-9/._~-]) out+="$c" ;;
      *)
        printf -v c '%%%02X' "'$c"
        out+="$c"
        ;;
    esac
  done
  printf '%s\n' "$out"
}

# Re-runs the calling script inside the flake's dev shell. Returns 1 when that
# cannot be done, so that the caller reports the missing tools itself.
#
# Nix copies the whole directory of a `path:` flake into the store, one copy
# per state of the tree: target/, .git and anything untracked, so each change
# leaves a new copy behind. So the dev shell is evaluated from a copy of
# LARP_NIX_FLAKE_FILES alone, in <cache dir>/nix-flake/<hash of those files>.
#
# A copy is filled in a staging.* directory beside it and renamed into place,
# and the scripts do not write to it again, so those started together or from
# checkouts with other flakes never see a half-written or foreign one. Nix
# does write to it once when the checkout has no flake.lock: the lock it
# resolves goes into the copy, not the checkout. Copies of earlier flakes, and
# the staging.* directory of a run killed while filling one, are left behind
# (about 2 KiB each).
larp_reexec_in_nix() {
  local repo_root="$1"
  local script_path="$2"
  shift 2
  if [[ "${LARP_NO_NIX_AUTO:-0}" == "1" || "${LARP_IN_NIX_SHELL:-0}" == "1" ]]; then
    return 1
  fi
  if ! command -v nix >/dev/null 2>&1; then
    return 1
  fi
  # Release folders ship the scripts without the flake.
  if [[ ! -f "$repo_root/flake.nix" ]]; then
    return 1
  fi

  local base sums key flake_dir staging file
  local -a files=()
  for file in "${LARP_NIX_FLAKE_FILES[@]}"; do
    if [[ -f "$repo_root/$file" ]]; then
      files+=("$file")
    fi
  done
  if [[ "${#files[@]}" -eq 0 ]] || ! sums="$(cd "$repo_root" && sha256sum "${files[@]}")"; then
    printf 'warning: cannot hash the flake files in %s; not entering nix develop.\n' "$repo_root" >&2
    return 1
  fi
  key="$(sha256sum <<< "$sums")" || return 1
  key="${key:0:16}"
  [[ "${#key}" -eq 16 ]] || return 1

  base="$(larp_cache_dir "$repo_root")/nix-flake" || return 1
  mkdir -p "$base" || return 1
  # Nix refuses a flake directory that is a symlink.
  base="$(cd "$base" && pwd -P)" || return 1
  flake_dir="$base/$key"
  if [[ ! -d "$flake_dir" ]]; then
    staging="$(mktemp -d "$base/staging.XXXXXX")" || return 1
    for file in "${files[@]}"; do
      if ! cp "$repo_root/$file" "$staging/$file"; then
        rm -rf "$staging"
        return 1
      fi
    done
    # Fails when another script got there first; its copy is the same.
    mv -T "$staging" "$flake_dir" 2>/dev/null || rm -rf "$staging"
    [[ -d "$flake_dir" ]] || return 1
  fi

  export LARP_IN_NIX_SHELL=1
  exec nix develop "path:$(larp_url_encode_path "$flake_dir")" -c "$script_path" "$@"
}
