#!/usr/bin/env bash
# Loads secrets from a chmod-600 env file, then execs the built escript.
# Ported from MySymphony; retargeted to ./symphony2. One env-loading path for
# dev + prod (deploy/ templates reuse this).
set -euo pipefail

ENV_FILE="${SYMPHONY_ENV_FILE:-$HOME/.config/symphony/env}"

if [[ -f "$ENV_FILE" ]]; then
  perms="$(stat -c '%a' "$ENV_FILE" 2>/dev/null || stat -f '%Lp' "$ENV_FILE")"
  if [[ "$perms" != "600" ]]; then
    echo "refusing to load $ENV_FILE: mode is $perms, must be 600" >&2
    exit 1
  fi
  set -a
  # shellcheck disable=SC1090
  source "$ENV_FILE"
  set +a
fi

if [[ ! -x ./symphony2 ]]; then
  mix escript.build
fi

exec ./symphony2 "$@"
