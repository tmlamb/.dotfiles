#!/usr/bin/bash -p
# Stream raw NUL records without buffering a repository in Node. All Git
# options are already pinned by git-command.mts. Fail on any pipeline error.
set -euo pipefail
export LC_ALL=C
mode=$1 target=$2
shift 2
git_cmd=(/usr/bin/git "$@")
case $mode in
    index)
        # Reject gitlinks, sparse, unmerged and assume-unchanged entries.
        "${git_cmd[@]}" ls-files --stage -v -z |
            /usr/bin/awk -v RS='\0' '!/^H (100644|100755|120000) / {bad=1} END {exit bad}' ;;
    tree)
        target=$("${git_cmd[@]}" rev-parse --verify --end-of-options "$target^{commit}")
        "${git_cmd[@]}" ls-tree -rz --full-tree --format='%(objectmode) %(path)' "$target" |
            /usr/bin/awk -v RS='\0' -v ORS='\0' '/^160000 / {bad=1} {print substr($0,8)} END {exit bad}' |
            "${git_cmd[@]}" check-attr --source="$target" --stdin -z filter |
            /usr/bin/awk -v RS='\0' 'NR%3==0 && $0!="unspecified" && $0!="unset" {bad=1} END {exit bad || NR%3}' ;;
    *) exit 1 ;;
esac
