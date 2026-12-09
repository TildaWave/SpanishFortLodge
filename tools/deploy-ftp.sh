#!/usr/bin/env bash
# Uploads a built folder to the HostGator account over FTPS (lftp). Used by azure-pipelines.yml.
#
#   deploy-ftp.sh <local folder> <remote folder>
#
# Needs FTP_HOST, FTP_USER and FTP_PASSWORD in the environment.
#   FTP_INSECURE_TLS=1  skips checking the server's certificate (HostGator's FTPS certificate is issued to the
#                       server's own name, e.g. gator1234.hostgator.com; using that name as FTP_HOST is better).
#   FTP_DEBUG=1         prints the whole FTP conversation.
#
# In order:
#   1. Every file except the .html pages, only what changed. Nothing on the server is deleted here, so files that
#      only live on the server (uploads, config files) are safe.
#   2. The .html pages last, so a visitor never gets a page pointing at files that aren't up yet.
#   3. Old content-hashed bundles the new build no longer uses are deleted (Angular's main-XXXXXXXX.js,
#      chunk-*.js, styles-*.css, polyfills-*.js, and name.0123456789.css/js), only in folders the build has.
set -euo pipefail

LOCAL=${1:?local folder}
REMOTE=${2:-}
REMOTE=${REMOTE%/}
: "${FTP_HOST:?FTP_HOST is not set}" "${FTP_USER:?FTP_USER is not set}" "${FTP_PASSWORD:?FTP_PASSWORD is not set}"

# An Azure variable that was never defined reaches the script as the literal text "$(NAME)".
case $REMOTE in
  '' | '$('*)
    echo "The remote folder is not set. Add the pipeline variable named in azure-pipelines.yml (Edit > Variables)." >&2
    exit 1 ;;
esac
# The account's main site lives in public_html itself; another site uploaded there would overwrite its pages and
# step 3 would delete its bundles. Each site goes in its own folder (e.g. public_html/example.com).
case ${REMOTE%/} in
  '' | . | / | public_html | /public_html | '~' | '~/public_html')
    echo "Refusing to deploy into '$REMOTE': give this site's own folder, e.g. public_html/example.com." >&2
    exit 1 ;;
esac

[ -f "$LOCAL/index.html" ] || { echo "$LOCAL/index.html not found: did the build run?" >&2; exit 1; }

VERIFY=yes
[ "${FTP_INSECURE_TLS:-}" = 1 ] && VERIFY=no
export LFTP_PASSWORD=$FTP_PASSWORD # read by --env-password, so the password isn't on the command line

DEBUG=()
[ "${FTP_DEBUG:-}" = 1 ] && DEBUG=(-d)

# Runs lftp commands ($1, each ending in ";") on the server, over FTPS only.
ftp() {
  local cmds="set ftp:ssl-force true; set ftp:ssl-protect-data true; set ssl:verify-certificate $VERIFY;
    set net:timeout 30; set net:max-retries 3; set net:reconnect-interval-base 5; set cmd:fail-exit true; $1 bye"
  # On one line: lftp misreads a multi-line -e.
  lftp "${DEBUG[@]}" -u "$FTP_USER" --env-password -e "${cmds//$'\n'/ }" "$FTP_HOST"
}

echo "== $LOCAL -> $REMOTE: files (pages last)"
pages=""
while IFS= read -r -d '' f; do
  rel=${f#"$LOCAL/"}
  reldir=$(dirname "$rel"); [ "$reldir" = . ] && reldir=""
  pages+=" put -O '$REMOTE${reldir:+/$reldir}' '$f';"
done < <(find "$LOCAL" -type f -name '*.html' ! -name index.html -print0 | sort -z
         find "$LOCAL" -type f -name index.html -print0 | sort -z) # index.html last of all
ftp "mkdir -p -f '$REMOTE';
     mirror --reverse --verbose --parallel=4 --no-perms --exclude-glob '*.html' '$LOCAL' '$REMOTE';
     $pages"

echo "== $REMOTE: removing old hashed bundles"
is_hashed() {
  [[ $1 =~ ^(main|chunk|styles|polyfills)-[A-Za-z0-9_-]{8}\.(js|css)$ || $1 =~ \.[0-9a-f]{10}\.(js|css)$ ]]
}
cmds=""
# Each folder of the build that holds hashed files: compare the server's copy of that folder with the build.
while IFS= read -r dir; do
  rel=${dir#"$LOCAL"}; rel=${rel#/}
  rdir=$REMOTE${rel:+/$rel}
  while IFS= read -r name; do
    [ -n "$name" ] && is_hashed "$name" && [ ! -e "$dir/$name" ] || continue
    echo "   - $rdir/$name"
    cmds+=" rm -f '$rdir/$name';"
  done <<< "$(ftp "cls -1 '$rdir/';" | tr -d '\r' | sed 's#.*/##')"
done < <(find "$LOCAL" -type f \( -name '*.js' -o -name '*.css' \) -print0 |
         while IFS= read -r -d '' f; do is_hashed "$(basename "$f")" && dirname "$f"; done | sort -u)

if [ -n "$cmds" ]; then
  ftp "set cmd:fail-exit false; $cmds"
else
  echo "   nothing to remove"
fi
echo "== done"
