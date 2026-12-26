#!/bin/bash

if [[ "${ENV:-}" == staging && -z "${GROCERIES_AWS_STAGING_SESSION:-}" ]]; then
  exec bundle exec ruby spec/support/aws_staging.rb bash "$0" "$@"
fi

# Override the worker count with PARALLELS.
: "${PARALLELS:=5}"

run_parallel() {
  # TODO: fix SITEPRISM_DSL_VALIDATION_DISABLED (just remove the env var and fix errors)
  SITEPRISM_DSL_VALIDATION_DISABLED=true PARALLELS="$PARALLELS" bundle exec parallel_rspec spec/ -n "$PARALLELS" \
    --serialize-stdout --combine-stderr --group-by runtime --runtime-log spec/tmp/parallel_runtime_rspec.log "$@"
}

if [[ "${ENV:-}" == staging ]]; then
  finish() {
    local status=$? sign_out_status=0 cleanup_status=0
    trap '' INT TERM
    trap - EXIT
    ruby spec/scripts/sign_out_of_results.rb || sign_out_status=$?
    ruby spec/scripts/clean_database.rb || cleanup_status=$?
    if (( status == 0 )); then
      status=$sign_in_status
    fi
    if (( status == 0 )); then
      status=$sign_out_status
    fi
    if (( status == 0 )); then
      status=$cleanup_status
    fi
    exit "$status"
  }
  sign_in_status=0
  trap finish EXIT
  trap 'exit 130' INT
  trap 'exit 143' TERM

  ruby spec/scripts/sign_in_to_results.rb || sign_in_status=$?
  run_parallel "$@"
else
  ruby spec/scripts/sign_in_to_results.rb
  run_parallel "$@"
  ruby spec/scripts/sign_out_of_results.rb
  ruby spec/scripts/clean_database.rb
fi