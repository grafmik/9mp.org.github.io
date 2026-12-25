#!/usr/bin/env bash
#
# Assemble le site complet de 9mp.org dans _site/ :
#   1. le contenu versionné ici (index.html, ai/, flat/, guillaumesync/, …)
#   2. chaque projet listé dans sites.json, cloné puis buildé au vol
#
# Usage :
#   SITES_TOKEN=<pat> tools/build-site.sh [dossier_de_sortie]
#
# SITES_TOKEN sert à cloner les repos privés en CI. En local, laisse-le vide :
# le script passe alors par SSH (git@github.com), donc par ta clé habituelle.

set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
MANIFEST="$ROOT/sites.json"
OUT="${1:-$ROOT/_site}"

command -v jq >/dev/null    || { echo "jq est requis"    >&2; exit 1; }
command -v rsync >/dev/null || { echo "rsync est requis" >&2; exit 1; }
command -v node >/dev/null  || { echo "node est requis (page d'accueil)" >&2; exit 1; }

if [ -z "${SITES_TOKEN:-}" ] && [ -n "${GITHUB_ACTIONS:-}" ]; then
  echo "SITES_TOKEN est vide : la CI ne pourra pas cloner les repos privés." >&2
  echo "Pose le secret avec  SITES_TOKEN=<pat> tools/setup-sources.sh" >&2
  exit 1
fi

WORK="$(mktemp -d)"
trap 'rm -rf "$WORK"' EXIT

# field <index> <clé> — vide si la clé est absente
field() {
  jq -r --argjson i "$1" --arg k "$2" '.sites[$i][$k] // empty' "$MANIFEST"
}

# Un transfert qui se fige ne rend jamais la main à git : le 2026-12-25, un clone
# arrêté à 7 Ko de la fin a bloqué le build 1 h avant d'échouer. Sous 1 Ko/s
# pendant 60 s, git abandonne, et clone_repo recommence. (HTTPS seulement, donc
# la CI : ces variables n'ont pas d'effet en SSH.)
export GIT_HTTP_LOW_SPEED_LIMIT=1000 GIT_HTTP_LOW_SPEED_TIME=60

# clone_repo <ref> <url> <dossier> — trois essais, pour passer une coupure réseau
clone_repo() {
  local try=1
  until git clone --quiet --depth 1 --branch "$1" "$2" "$3"; do
    if [ "$try" -ge 3 ]; then
      echo "✗ clone impossible après $try essais" >&2
      return 1
    fi
    echo "  clone raté (essai $try/3), nouvel essai…" >&2
    rm -rf "$3"
    sleep $((try * 5))
    try=$((try + 1))
  done
}

nsites="$(jq '.sites | length' "$MANIFEST")"

# ------------------------------------------------------------- contenu local --
echo "→ contenu local"
rm -rf "$OUT"
mkdir -p "$OUT"

local_excludes=(
  --exclude '/.git' --exclude '/.github' --exclude '/.gitignore'
  --exclude '/tools' --exclude '/sites.json' --exclude '/README.md'
  --exclude '/_site' --exclude '/node_modules' --exclude '.DS_Store'
)
# Les dossiers pilotés par sites.json viennent toujours de leur repo, jamais
# d'ici — même s'il en traîne encore une copie dans l'arbre de travail.
i=0
while [ "$i" -lt "$nsites" ]; do
  local_excludes+=(--exclude "/$(field "$i" path)")
  i=$((i + 1))
done

rsync -a "${local_excludes[@]}" "$ROOT/" "$OUT/"
touch "$OUT/.nojekyll"

# ----------------------------------------------------------- projets externes --
i=0
while [ "$i" -lt "$nsites" ]; do
  path="$(field "$i" path)"
  repo="$(field "$i" repo)"
  ref="$(field "$i" ref)"
  build="$(field "$i" build)"
  output="$(field "$i" output)"
  as="$(field "$i" as)"

  echo "→ $path  ($repo@$ref)"

  if [ -n "${SITES_TOKEN:-}" ]; then
    url="https://x-access-token:${SITES_TOKEN}@github.com/$repo.git"
  else
    # Pas de token : on suppose un poste de dev avec une clé SSH GitHub.
    url="git@github.com:$repo.git"
  fi

  src="$WORK/$(printf '%s' "$path" | tr '/' '_')"
  clone_repo "$ref" "$url" "$src"

  if [ -n "$build" ]; then
    ( cd "$src" && eval "$build" )
  fi

  dest="$OUT/$path"
  mkdir -p "$dest"
  from="$src/${output:-.}"

  if [ -f "$from" ]; then
    # output désigne un fichier : on le pose sous son nom de destination
    cp "$from" "$dest/${as:-$(basename "$from")}"
  else
    excludes=(--exclude '/.git' --exclude '/.github'
              --exclude '.gitignore' --exclude '.DS_Store')
    while IFS= read -r e; do
      if [ -n "$e" ]; then excludes+=(--exclude "/$e"); fi
    done < <(jq -r --argjson i "$i" '.sites[$i].exclude[]?' "$MANIFEST")
    rsync -a "${excludes[@]}" "$from/" "$dest/"
  fi

  i=$((i + 1))
done

# ---------------------------------------------------------- page d'accueil --
# Le portfolio est régénéré à partir de ce qui vient d'être publié : un projet
# ajouté à sites.json apparaît sans qu'on touche à index.html.
echo "→ page d'accueil"
node "$ROOT/tools/render-home.mjs" "$OUT"

echo "✓ $OUT prêt ($(du -sh "$OUT" | cut -f1))"
