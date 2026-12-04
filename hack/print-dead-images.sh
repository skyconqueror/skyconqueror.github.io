#!/usr/bin/env bash

managed="$(ruby hack/generate_images.rb --list-managed)"

for img_file in $(find ./img -type f -print); do
    rel="${img_file#./}"
    case "$rel" in
        img/generated/*) continue ;;
    esac
    if printf '%s\n' "$managed" | grep -qx "$rel"; then
        continue
    fi
    rg -q "$rel" . || echo "$img_file"
done
