#!/bin/bash -eux

#!/usr/bin/env -S bash -e
set -o pipefail

source ~/wip/answer/bin/commands/hx-bootstrap.sh && hx core
source ~/wip/answer/bin/env.sh
source ~/wip/answer/bin/logging.sh

export INFO=1

# $HOME/wip/answer/.hallux/self-assess/self-explore-inkling-2-mini-761927.best/round-1.md
item=$1; shift
assessment=$1; shift
output=$1; shift
if [[ "$item" == "" || "$assessment" == "" || "$output" == "" ]]; then
    echo "usage: $0 item_no assessment_file output_file"
    exit 1
fi


log_info "$assessment"

cd ~/wip/answer/

echo "output=$output" >&2

(bx cat HALLUX.md ;
 bx cat "$assessment" ) |
    ask "Read the assessment "$assessment", which is in the context. 
1. Give a concrete plan for a simple agent to apply the changes of Item $item of section "What would make this materially better..." at the end of the assessment.
Ignore other changes and focus on what is required to implement the specified item.
- IMPORTANT: Stay out of \`.gitignore\`-d files and dirs.
- IMPORTANT: Stay out of any \`.hallux/\` directory. They contain many large temp files of indescribable provenance.

Output: Output the change markdown document, Including changes to be made, files to be read, and files to be written in your plan." | tools minishell --total-iterations=60 | answer > "$output"

log_info "$output"
