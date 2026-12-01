## Summary

<!-- Briefly describe what this PR changes and why. -->

## Type of Change

- [ ] `feat`: New feature or MCP tool capability
- [ ] `fix`: Bug fix
- [ ] `perf`: Capture / rendering performance improvement
- [ ] `refactor`: Internal code cleanup (no behavior change)
- [ ] `docs`: Documentation / README / template updates
- [ ] `test` / `chore`: Tests, CI, or build maintenance

## Architecture & Contract Checklist

- [ ] If protocol types or coordinate spaces changed, `docs/SESSION_SCHEMA.md`, `native/Sources/AgentCaptureCLI/Models.swift`, and `packages/protocol/src/index.ts` are strictly synchronized 1:1.
- [ ] `native/` remains 100% free of third-party Swift packages.
- [ ] Focus event timing derives strictly from `mach_continuous_time()` relative to the first-frame anchor.
- [ ] Automated tests are strictly read-only and never dispatch real input to desktop windows.

## Verification

<!-- List exact commands run locally after your final edit and their observed results. -->

- [ ] `pnpm build:ts && pnpm test`
- [ ] `pnpm build:native` (if Swift code changed)
- [ ] `pnpm smoke` (if CLI / packaging changed)
