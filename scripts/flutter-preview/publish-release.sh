#!/usr/bin/env bash
set -euo pipefail
[[ "${GITHUB_ACTIONS:-}" == true && "${GITHUB_REF_NAME:-}" == flutter-preview ]]
[[ "${RELEASE_RUN:-}" =~ ^[0-9]+$ ]]

tag=flutter-preview-v0.2.0
stage="$(mktemp -d "$RUNNER_TEMP/satelite-preview-publish.XXXXXX")"
run="$(gh api "repos/$GITHUB_REPOSITORY/actions/runs/$RELEASE_RUN")"
jq -e --arg repo "$GITHUB_REPOSITORY" '
  .head_repository.full_name == $repo and .head_branch == "flutter-preview" and
  .status == "completed" and .conclusion == "success" and
  (.path == ".github/workflows/flutter-preview.yml" or .path == ".github/workflows/build-windows.yml") and
  (.head_sha | test("^[0-9a-f]{40}$"))' <<< "$run" >/dev/null
test_sha="$(jq -r .head_sha <<< "$run")"
jobs="$(gh api "repos/$GITHUB_REPOSITORY/actions/runs/$RELEASE_RUN/jobs")"
jq -e '
  any(.jobs[]; .conclusion == "success" and
    any(.steps[]; .name == "采集可见桌面窗口的真实进程内存" and .conclusion == "success") and
    any(.steps[]; .name == "验证 Windows 系统代理、TUN 和退出恢复" and .conclusion == "success"))
' <<< "$jobs" >/dev/null

gh run download "$RELEASE_RUN" --repo "$GITHUB_REPOSITORY" \
  --name "satelite-flutter-windows-x64-$test_sha" --dir "$stage/package"
gh run download "$RELEASE_RUN" --repo "$GITHUB_REPOSITORY" \
  --name "satelite-flutter-memory-$test_sha" --dir "$stage/report"

cd "$stage"
cmp package/build.json report/build.json
sha="$(jq -er 'select(.flutter_exe == "satelite_flutter.exe") | .source_commit | select(test("^[0-9a-f]{40}$"))' package/build.json)"
if [[ "$sha" != "$test_sha" ]]; then
  git -C "$GITHUB_WORKSPACE" fetch --no-tags --depth=1 origin "$sha" "$test_sha"
  git -C "$GITHUB_WORKSPACE" diff --exit-code "$sha" "$test_sha" -- flutter_ui src-tauri src index.html \
    package.json pnpm-lock.yaml vite.config.ts
fi
jq -e '.core_running == true and .test_traffic == true and .tray_hide_verified == true and .windows_proxy_unchanged == true' \
  report/environment.json >/dev/null
jq -e 'all(.overview, .nodes; .status == "page_verified" and .traffic.verified == true)' \
  report/comparison.json >/dev/null
jq -e '.system_proxy_applied and .system_proxy_restored and .tun_started and .tun_stopped and .exit_restored and .backend_exit_code == 0' \
  report/capture-smoke.json >/dev/null
for binary in satelite_flutter.exe satelite-proxy.exe; do
  if [[ "$binary" == satelite_flutter.exe ]]; then field=flutter_exe_sha256; else field=backend_exe_sha256; fi
  expected="$(jq -r --arg field "$field" '.[$field]' package/build.json)"
  printf '%s  %s\n' "$expected" "package/Satelite-Flutter-Preview/$binary" | sha256sum -c -
done

portable=Satelite_Flutter_0.2.0_Windows_x64_portable.zip
evidence=Satelite_Flutter_0.2.0_Windows_x64_memory.zip
find package report -type f -exec touch -t 202611300000.00 {} +
(cd package && find Satelite-Flutter-Preview build.json -type f | LC_ALL=C sort | zip -q -X "../$portable" -@)
(cd report && find . -type f | LC_ALL=C sort | zip -q -X "../$evidence" -@)
sha256sum "$portable" "$evidence" > SHA256SUMS.txt
{
  cat <<'EOF'
Windows x64 Flutter 预览版。解压便携 ZIP 后运行 `satelite_flutter.exe`，数据写入包内的 `preview-data`。请保留整套文件。

- 窗口关闭后收进托盘。点击托盘图标恢复界面，从托盘菜单退出并恢复 Windows 接管设置。
- 在概览选择关闭、系统代理或 TUN。TUN 需要 Windows 管理员授权。
- 代理配置、选点、内核启动与停止继续由 Rust 处理。
- 如需与旧版并排比较，请在任一时刻只让一个客户端接管系统代理或 TUN。

Windows CI 已检查关闭窗口后内核继续转发、系统代理写入与恢复、TUN 网卡和接管路由建立、切回系统代理及退出恢复。

EOF
  cat report/comparison.md
  printf '\n构建提交 `%s`。验证任务 https://github.com/%s/actions/runs/%s 。\n' "$sha" "$GITHUB_REPOSITORY" "$RELEASE_RUN"
  if [[ "$sha" != "$test_sha" ]]; then
    printf '验证提交 `%s` 复用相同客户端源码的构建产物。\n' "$test_sha"
  fi
} > release-notes.md

if ! gh release view "$tag" --repo "$GITHUB_REPOSITORY" >/dev/null 2>&1; then
  gh release create "$tag" --repo "$GITHUB_REPOSITORY" --target "$sha" --draft \
    --prerelease --latest=false --title 'Satelite Flutter 0.2.0 预览版' --notes-file release-notes.md
fi
release="$(gh release view "$tag" --repo "$GITHUB_REPOSITORY" --json databaseId,isDraft,isPrerelease,targetCommitish)"
jq -e --arg sha "$sha" '.isDraft and .isPrerelease and .targetCommitish == $sha' <<< "$release" >/dev/null
release_id="$(jq -er .databaseId <<< "$release")"
for file in "$portable" "$evidence" SHA256SUMS.txt; do
  expect="sha256:$(sha256sum "$file" | cut -d' ' -f1)"
  current="$(gh api "repos/$GITHUB_REPOSITORY/releases/$release_id" |
    jq -r --arg name "$file" '.assets[] | select(.name == $name) | .digest')"
  if [[ -z "$current" ]]; then
    gh release upload "$tag" "$file" --repo "$GITHUB_REPOSITORY"
  elif [[ "$current" != "$expect" ]]; then
    printf '现有 Release 资产摘要不同：%s\n' "$file" >&2
    exit 1
  fi
  gh api "repos/$GITHUB_REPOSITORY/releases/$release_id?verify=$(date +%s%N)" |
    jq -e --arg name "$file" --arg digest "$expect" '
      [.assets[]|select(.name == $name)] | length == 1 and .[0].digest == $digest and .[0].state == "uploaded"
    ' >/dev/null
done
gh release edit "$tag" --repo "$GITHUB_REPOSITORY" --draft=false --prerelease --latest=false \
  --notes-file release-notes.md
[[ "$(gh api "repos/$GITHUB_REPOSITORY/commits/$tag" --jq .sha)" == "$sha" ]]
