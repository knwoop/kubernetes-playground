#!/usr/bin/env bash
# Runs inside the measurement 4 Pod (node:22-bookworm, uid 1000). Writes /work/job.log and /work/done.
# Native builds are skipped (--ignore-scripts): the image lacks some libraries vscode's native modules need.
set -uo pipefail
ms() { date +%s%3N; }
mkdir -p "$HOME"
export npm_config_cache=/work/.npm
cd /work || exit 1
t0=$(ms)
git clone --quiet https://github.com/microsoft/vscode /work/vscode
rc=$?
t1=$(ms)
echo "RESULT clone_exit=$rc clone_ms=$((t1 - t0))"
cd /work/vscode || { echo "RESULT failed=clone"; touch /work/done; exit 1; }
echo "RESULT sha=$(git rev-parse HEAD)"
echo "RESULT git_dir=$(du -sh .git | cut -f1)"
echo "RESULT files=$(git ls-files | wc -l)"
echo "RESULT checkout=$(du -sh --exclude=.git . | cut -f1)"
pm=$(node -p "require('./package.json').packageManager || 'pnpm@latest'")
echo "RESULT package_manager=$pm"
t2=$(ms)
npx -y "$pm" install --frozen-lockfile --ignore-scripts --store-dir /work/.pnpm-store >/work/install.log 2>&1
rc=$?
t3=$(ms)
echo "RESULT install_exit=$rc install_ms=$((t3 - t2))"
tail -5 /work/install.log | sed 's/^/install: /'
echo "RESULT node_modules=$(du -sh node_modules 2>/dev/null | cut -f1)"
echo "RESULT pnpm_store=$(du -sh /work/.pnpm-store 2>/dev/null | cut -f1)"
echo "RESULT work_total=$(du -sh /work 2>/dev/null | cut -f1)"
touch /work/done
