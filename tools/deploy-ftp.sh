#!/usr/bin/env bash
# Uploads a built folder to the HostGator account over FTPS (lftp), then removes what the build no longer has.
# Used by azure-pipelines.yml.
#
#   deploy-ftp.sh <local folder> <remote folder> [--main-site] [--exclude-dir <dir>]... [--skip <path>]...
#
#   --main-site          allow public_html itself as the remote folder (only for the account's main site)
#   --exclude-dir <dir>  a folder inside the remote folder that belongs to something else: never uploaded into,
#                        never cleaned up (e.g. agents, when a dashboard lives in public_html/agents)
#   --skip <path>        a file of the build that must never be on the server: not uploaded, and deleted from
#                        the server by the cleanup if an earlier upload put it there
#
# Needs FTP_HOST, FTP_USER and FTP_PASSWORD in the environment.
#   FTP_INSECURE_TLS=1   skips checking the server's certificate (HostGator's is issued to *.hostgator.com, so use
#                        the server's name, e.g. gator4080.hostgator.com, as FTP_HOST instead).
#   FTP_DEBUG=1          prints the whole FTP conversation.
#   FTP_CLEANUP=0        skips step 3; FTP_CLEANUP=dry lists what it would delete without deleting.
#   FTP_CLEANUP_MAX=n    the most files step 3 deletes in one run (default 300). Above that it deletes nothing and
#                        warns: a sign the remote folder is wrong, or holds something else's files.
#   FTP_KEEP=<regex>     extra server paths (relative to the remote folder) that step 3 must keep.
#
# In order:
#   1. Every file except the .html pages, only what changed.
#   2. The .html pages, index.html last, so a visitor never gets a page pointing at files that aren't up yet.
#   3. Cleanup: every file and folder on the server that the build doesn't have is deleted (old hashed bundles,
#      renamed or removed pages and images), except what only belongs on the server: .htaccess, .user.ini,
#      php.ini, *-config.php (lead-config.php, tildawave-config.php...), error logs, .well-known/ at any depth (SSL checks), cgi-bin/, resumes/ (saved by the TildaWave contact form),
#      folders named like a domain (another site's folder), the --exclude-dir folders and FTP_KEEP.
#      Each deleted path is printed in the log.
set -euo pipefail

LOCAL=${1:?local folder}
REMOTE=${2:-}
REMOTE=${REMOTE%/}
shift 2 || true
MAIN_SITE=no
EXCLUDE_DIRS=()
SKIPS=()
while [ $# -gt 0 ]; do
  case $1 in
    --main-site) MAIN_SITE=yes; shift ;;
    --exclude-dir) EXCLUDE_DIRS+=("${2%/}"); shift 2 ;;
    --skip) SKIPS+=("$2"); shift 2 ;;
    *) echo "unknown option: $1" >&2; exit 2 ;;
  esac
done
: "${FTP_HOST:?FTP_HOST is not set}" "${FTP_USER:?FTP_USER is not set}" "${FTP_PASSWORD:?FTP_PASSWORD is not set}"

# An Azure variable that was never defined reaches the script as the literal text "$(NAME)".
case $REMOTE in
  '' | '$('*)
    echo "The remote folder is not set. Add the pipeline variable named in azure-pipelines.yml (Edit > Variables)." >&2
    exit 1 ;;
esac
# The account's main site lives in public_html itself; another site uploaded there would overwrite its pages and
# the cleanup would delete its files. Each other site goes in its own folder.
case $REMOTE in
  . | / | '~')
    echo "Refusing to deploy into '$REMOTE': give the site's own folder." >&2
    exit 1 ;;
  public_html | /public_html | '~/public_html')
    [ $MAIN_SITE = yes ] || {
      echo "Refusing to deploy into '$REMOTE' (the main site's folder) without --main-site." >&2
      exit 1
    } ;;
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

# Paths (relative to the folders) for the --exclude-dir folders and --skip files, as lftp exclude patterns.
MIRROR_EXCLUDES=""
for d in "${EXCLUDE_DIRS[@]}"; do MIRROR_EXCLUDES+=" --exclude '^${d//./\\.}/'"; done
for f in "${SKIPS[@]}"; do MIRROR_EXCLUDES+=" --exclude '^${f//./\\.}\$'"; done
is_skipped() { local f; for f in "${SKIPS[@]}"; do [ "$1" = "$f" ] && return 0; done; return 1; }

echo "== $LOCAL -> $REMOTE: files (pages last)"
pages=""
while IFS= read -r -d '' f; do
  rel=${f#"$LOCAL/"}
  is_skipped "$rel" && continue
  reldir=$(dirname "$rel"); [ "$reldir" = . ] && reldir=""
  pages+=" put -O '$REMOTE${reldir:+/$reldir}' '$f';"
done < <(find "$LOCAL" -type f -name '*.html' ! -name index.html -print0 | sort -z
         find "$LOCAL" -type f -name index.html -print0 | sort -z) # index.html last of all
ftp "mkdir -p -f '$REMOTE';
     mirror --reverse --verbose --parallel=4 --no-perms --exclude-glob '*.html' $MIRROR_EXCLUDES '$LOCAL' '$REMOTE';
     $pages"

if [ "${FTP_CLEANUP:-1}" = 0 ]; then
  echo "== cleanup skipped (FTP_CLEANUP=0)"
  echo "== done"
  exit 0
fi

echo "== $REMOTE: cleanup (what the build doesn't have)"
# Kept on the server whatever the build has.
KEEP='(^|/)(\.htaccess|\.htpasswd|\.user\.ini|php\.ini|error_log|[A-Za-z0-9_-]+-config\.php)$|\.log$|(^|/)\.well-known(/|$)|^cgi-bin(/|$)|^resumes(/|$)'
KEEP+='|^[^/]+\.[A-Za-z]{2,}/' # a top-level folder named like a domain: another site's folder
for d in "${EXCLUDE_DIRS[@]}"; do KEEP+="|^${d//./\\.}(/|\$)"; done
[ -n "${FTP_KEEP:-}" ] && KEEP+="|$FTP_KEEP"

declare -A built=() # every file and folder of the build, relative
while IFS= read -r -d '' p; do
  rel=${p#"$LOCAL/"}
  is_skipped "$rel" || built[$rel]=1
done < <(find "$LOCAL" -mindepth 1 -print0)

# lftp's find lists the remote folder recursively, one path per line, folders ending in "/".
files=() dirs=() kept=() listed_index=no
while IFS= read -r line; do
  rel=${line#./}
  [ -n "$rel" ] || continue
  [ "$rel" = index.html ] && listed_index=yes
  if [[ $rel == */ ]]; then
    rel=${rel%/}
    if [[ $rel =~ $KEEP || $rel/ =~ $KEEP ]]; then kept+=("$rel"); elif [ -z "${built[$rel]:-}" ]; then dirs+=("$rel"); fi
  else
    if [[ $rel =~ $KEEP ]]; then kept+=("$rel"); elif [ -z "${built[$rel]:-}" ]; then files+=("$rel"); fi
  fi
done <<< "$(ftp "cd '$REMOTE'; find .;" | tr -d '\r')"

# A folder that holds something kept stays, and so does every folder above it
if [ ${#dirs[@]} -gt 0 ] && [ ${#kept[@]} -gt 0 ]; then
  removable=()
  for d in "${dirs[@]}"; do
    holds_kept=no
    for k in "${kept[@]}"; do [[ $k == "$d/"* ]] && { holds_kept=yes; break; }; done
    [ $holds_kept = yes ] && echo "   (kept, holds a kept file) $d/" || removable+=("$d")
  done
  dirs=("${removable[@]}")
fi

MAX=${FTP_CLEANUP_MAX:-300}
if [ $listed_index = no ]; then
  # The index.html just uploaded must be in the listing; if not, the listing wasn't read right: delete nothing.
  echo "##vso[task.logissue type=warning]Cleanup skipped: couldn't read the server's file list for $REMOTE (index.html not in it)."
elif [ $((${#files[@]} + ${#dirs[@]})) -eq 0 ]; then
  echo "   nothing to remove"
elif [ "${FTP_CLEANUP:-1}" = dry ]; then
  echo "   FTP_CLEANUP=dry: nothing deleted. Would remove:"
  printf '   - %s\n' "${files[@]}"
  [ ${#dirs[@]} -eq 0 ] || printf '   - %s/\n' "${dirs[@]}"
elif [ ${#files[@]} -gt "$MAX" ]; then
  echo "##vso[task.logissue type=warning]Cleanup skipped: ${#files[@]} files on the server in $REMOTE aren't in the build (more than FTP_CLEANUP_MAX=$MAX). Check the folder is right, then raise FTP_CLEANUP_MAX for one run."
  printf '   would remove: %s\n' "${files[@]:0:20}"
else
  cmds="cd '$REMOTE'; set cmd:fail-exit false;"
  for f in "${files[@]}"; do
    [[ $f == *"'"* ]] && { echo "   (kept, quote in the name) $f"; continue; }
    echo "   - $f"
    cmds+=" rm '$f';"
  done
  # Deepest folders first; rmdir only removes a folder that is empty by then, so kept files keep their folder.
  while IFS= read -r d; do
    [ -n "$d" ] || continue
    [[ $d == *"'"* ]] && continue
    echo "   - $d/"
    cmds+=" rmdir '$d';"
  done < <(printf '%s\n' "${dirs[@]}" | awk '{ print gsub("/", "/"), $0 }' | sort -rn | cut -d' ' -f2-)
  # The upload already succeeded, so a delete the server refuses (a folder that isn't empty, a locked
  # file) is reported as a warning rather than failing the deploy.
  ftp "$cmds" || echo "##vso[task.logissue type=warning]Cleanup in $REMOTE: the server refused some deletes (see the log above). The upload itself succeeded."
fi
echo "== done"
