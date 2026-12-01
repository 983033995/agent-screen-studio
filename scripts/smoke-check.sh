#!/usr/bin/env bash
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$ROOT_DIR"

echo "[smoke-check] 1/5 Building native agent-capture (Swift)..."
(cd native && swift build)

echo "[smoke-check] 2/5 Checking agent-capture --help..."
./native/.build/debug/agent-capture --help >/dev/null

echo "[smoke-check] 3/5 Checking agent-capture permissions (read-only)..."
./native/.build/debug/agent-capture permissions

echo "[smoke-check] 4/5 Building TypeScript workspace packages..."
pnpm build:ts

echo "[smoke-check] 5/6 Running workspace test suites..."
pnpm test

echo "[smoke-check] 6/6 Building & verifying AgentScreenStudio.app (debug)..."
BUILD_CONFIG=debug bash scripts/build-app.sh
./dist/AgentScreenStudio.app/Contents/MacOS/AgentScreenStudio --self-test >/dev/null
./dist/AgentScreenStudio.app/Contents/Helpers/agent-capture --help >/dev/null
node ./dist/AgentScreenStudio.app/Contents/Resources/pipeline/export-session.js --help >/dev/null

echo "[smoke-check] All read-only checks passed."
