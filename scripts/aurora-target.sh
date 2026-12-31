#!/usr/bin/env bash
# Prints the Aurora MySQL version fleet.tf is on and the newest one to upgrade to, as
# "<current> <newest>" (the same version twice when there's nothing newer). The daily
# release check (fleet-checks.yml) runs it.
#
# Only what AWS lists as an in-place, minor upgrade from the current version counts, and
# only if AWS offers it for the instance class in fleet.tf: without that, the next up
# couldn't build the database. A major version (MySQL 8.4) is never offered: it's a planned
# change, once Fleet recommends it. Read-only; works with the stack down.
set -euo pipefail
cd "$(dirname "$0")/.."
export AWS_REGION="${AWS_REGION:-us-east-1}" AWS_PAGER=""

prefix=8.0.mysql_aurora.
current=$(sed -nE 's/^ *engine_version *= *"8\.0\.mysql_aurora\.([0-9]+\.[0-9]+\.[0-9]+)".*/\1/p' fleet.tf)
class=$(sed -nE 's/^ *instance_class *= *"([a-z0-9.]+)".*/\1/p' fleet.tf)
if [[ ! "$current" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]] || [[ ! "$class" =~ ^db\.[a-z0-9.]+$ ]]; then
  echo "Couldn't read one engine_version and one instance_class from fleet.tf (got '$current' and '$class')." >&2
  exit 1
fi

# Captured first, so an AWS error fails the script instead of reading as "nothing newer".
engine=$(aws rds describe-db-engine-versions --engine aurora-mysql --engine-version "$prefix$current" \
  --include-all --output json)
if [ "$(jq '.DBEngineVersions | length' <<< "$engine")" = 0 ]; then
  echo "AWS doesn't list Aurora MySQL $current." >&2
  exit 1
fi
targets=$(jq -r --arg prefix "$prefix" '.DBEngineVersions[].ValidUpgradeTarget[]?
  | select(.IsMajorVersionUpgrade | not) | .EngineVersion
  | select(startswith($prefix)) | ltrimstr($prefix)
  | select(test("^[0-9]+\\.[0-9]+\\.[0-9]+$"))' <<< "$engine" | sort -rV)

for version in $targets; do
  if [ "$(printf '%s\n%s\n' "$current" "$version" | sort -V | tail -n 1)" = "$current" ]; then
    break
  fi
  offered=$(aws rds describe-orderable-db-instance-options --engine aurora-mysql --engine-version "$prefix$version" \
    --db-instance-class "$class" --query 'length(OrderableDBInstanceOptions)' --output text)
  if [ "$offered" != 0 ]; then
    echo "$current $version"
    exit 0
  fi
  echo "Skipping $version: AWS doesn't offer it on $class." >&2
done
echo "$current $current"
