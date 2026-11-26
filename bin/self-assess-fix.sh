#!/bin/bash -eux

#!/usr/bin/env -S bash -e
set -o pipefail

source ~/wip/answer/bin/commands/hx-bootstrap.sh && hx core
source ~/wip/answer/bin/env.sh
source ~/wip/answer/bin/logging.sh

export INFO=1

# $HOME/wip/answer/.hallux/self-assess/self-explore-inkling-2-mini-761927.best/round-1.md
assessment=$1; shift
output=$1; shift
if [[ "$assessment" == "" ] || [ "$output" == "" ]]; then
    echo "usage: $0 assessment_file output_file"
    exit 1
fi


log_info "$assessment"

cd ~/wip/answer/bin/

(bx cat HALLUX.md ;
 bx cat "$assessment" ) |
    ask 'Give a concrete plan for another Hallux instance to perform Item 1 of section "What would make this materially better..." at the end of your assessment, attached.
Stay out of `.gitignore`-d files and dirs.
Stay out of any `.hallux/` directory. They contain many large temp files of indescribable provenance.

Include changes to be made, files to be read, and files to be written in your plan.' | tools minishell | answer > "$output"

log_info "$output"
