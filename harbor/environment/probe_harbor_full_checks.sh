#!/usr/bin/env bash
set -euo pipefail

export TF_FULL_PROBE_TASK_ID='213-3'
export TF_FULL_PROBE_TASK_ROOT='/home/ec2-user/task-factory/proto-tasks/213-3'
export TF_FULL_PROBE_FACTORY_ROOT='/home/ec2-user/task-factory'
export TF_FULL_PROBE_ORACLE_SCRIPT='/home/ec2-user/task-factory/proto-tasks/213-3/harbor/environment/probe_harbor_oracle_null.sh'
export TF_FULL_PROBE_REPORT_PATH='/home/ec2-user/task-factory/proto-tasks/213-3/specs/post_build_checks_probe.md'
exec bash '/home/ec2-user/task-factory/harbor/probes/probe_harbor_full_checks.sh' "$@"
