#!/usr/bin/env bash
set -euo pipefail

export TF_PROBE_FACTORY_ROOT='/home/ec2-user/task-factory'
export TF_PROBE_REPO_ROOT='/home/ec2-user/china1/generated-codebases'
export TF_PROBE_ENV_SOURCE='/home/ec2-user/china1/generated-codebases/sportsbook-odds-platform'
export TF_PROBE_TASK_HARBOR_DIR='/home/ec2-user/task-factory/proto-tasks/213-3/harbor'
export TF_PROBE_BASE_IMAGE='swe-bench/sportsbook-odds-platform-base:latest'
exec bash '/home/ec2-user/task-factory/harbor/probes/probe_harbor_oracle_null.sh' "$@"
