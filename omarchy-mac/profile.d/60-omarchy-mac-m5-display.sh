# Export the M5 two-card DCP display environment for greetd's Hyprland greeter
# (which runs with source_profile=true and does not run systemd
# user-environment-generators) and login shells, matching the scope of
# /usr/lib/systemd/user-environment-generators/60-omarchy-mac-m5-display.
if [ -x /usr/lib/omarchy-mac/m5-display-env ]; then
  while IFS= read -r _omarchy_m5_kv; do
    case "$_omarchy_m5_kv" in
      *=*)
        case "${_omarchy_m5_kv%%=*}" in
          ''|[!A-Za-z_]*|*[!A-Za-z0-9_]*) ;;
          *) export "$_omarchy_m5_kv" ;;
        esac
        ;;
    esac
  done <<EOF_OMARCHY_M5_ENV
$(/usr/lib/omarchy-mac/m5-display-env)
EOF_OMARCHY_M5_ENV
  unset _omarchy_m5_kv
fi
