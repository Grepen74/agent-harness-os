#!/bin/sh
set -eu

package="$1"
output="$2"
repo="$package/../../.."
mkdir -p "$output"
stamp="$output/harness-build.json"
source="$output/AgentOSBuildStamp.generated.swift"
pending="$source.pending"
trap 'rm -f "$stamp" "$pending"' EXIT

# Do not stamp a source copy with the HEAD of an enclosing, unrelated checkout.
rm -f "$stamp"
if [ -e "$repo/.git" ]; then
    GIT_OPTIONAL_LOCKS=0 /bin/sh "$package/../scripts/stamp-harness-build.sh" "$repo" "$stamp"
fi

# Compile the stamp into the executable so it survives moving the binary out of .build.
if [ -f "$stamp" ]; then
    printf 'let agentosBuildStamp: String? = #"%s"#\n' "$(cat "$stamp")" > "$pending"
else
    printf 'let agentosBuildStamp: String? = nil\n' > "$pending"
fi
if ! cmp -s "$pending" "$source"; then
    mv "$pending" "$source"
fi
