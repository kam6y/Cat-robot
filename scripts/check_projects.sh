#!/bin/bash
# Both generators replace their .xcodeproj. Run on a copy to preserve local IDE settings.
set -euo pipefail
scratch=$(mktemp -d)
trap 'rm -rf "$scratch"' EXIT
projects=(CatRobot.xcodeproj tools/face-size-tuner/FaceSizeTuner.xcodeproj)
lock=CatRobot.xcodeproj/project.xcworkspace/xcshareddata/swiftpm/Package.resolved
# Git lists deleted files until the deletion is staged. Copy only files that exist.
git ls-files -z --cached --others --exclude-standard -- CaRot CaRotWidgets CatRobotTests tools/face-size-tuner scripts "${projects[@]}" |
    while IFS= read -r -d '' path; do
        if [[ -f $path ]]; then printf '%s\0' "$path"; fi
    done |
    tar -cf - --null -T - | tar -C "$scratch" -xf -
(
    cd "$scratch"
    ruby scripts/test_generate_project.rb
    ruby scripts/generate_face_size_tuner_project.rb
)
# Xcode adds its own files to project.xcworkspace. Only the package lock in it is tracked.
for project in "${projects[@]}"; do
    diff -ru -x xcuserdata -x project.xcworkspace "$project" "$scratch/$project"
done
diff -u "$lock" "$scratch/$lock"
