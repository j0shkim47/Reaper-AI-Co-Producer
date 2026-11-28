#!/bin/bash
cd "$(dirname "$0")"
{
  bash build_helpers.sh && bash eval/run_eval.sh
} 2>&1 | tee build_log.txt
echo
echo "Finished. You can close this window."
