> 历史初稿（2026-11-06），不作为当前功能或发布验收清单。当前安装、刷新周期与测试状态以根 README、test.sh 和 docs/RELEASING.md 为准。

# Codex Quota Widget Implementation Plan

**Goal:** Display remaining Codex limits and reset times without repeated clicks.

**Architecture:** A small draggable native macOS overlay calls a bounded local Python reader, which obtains sanitized rate-limit snapshots through the Codex app-server JSON-RPC protocol. No agent turns, reset actions, external services, or credential copying are involved.

**Tech Stack:** macOS AppKit and Swift, Python 3 standard library, user LaunchAgent.

**Spec:** docs/superpowers/specs/2026-11-06-quota-widget-design.md

## Global Constraints

- Prefer `rateLimitsByLimitId`, fallback to legacy `rateLimits` only when the map is unavailable.
- Report missing values as unknown, clamp percentages, and do not display stale readings as current.
- Display local absolute reset times; do not infer a reset occurred from time alone.
- Reader uses bounded waits, outputs only sanitized quota fields, and never calls a mutating RPC.
- Install only for the current user; document start, stop and uninstall.

## Review Focus

- Missing or fractional percentages must never claim more remaining quota than returned.
- Both windows and multiple buckets must survive normalization.
- Expired reset timestamps must remain marked as pending, not assumed renewed.
- Missing CLI, malformed responses, errors, and timeouts must produce an unavailable state.
- Repeated refreshes must not overlap; account mismatch and transient failures must be visible.

### Task 1: Quota reader

- [ ] Write failing normalization tests for multiple windows, legacy fallback, and missing fields.
- [ ] Implement `normalize_limits` and a bounded JSON-RPC reader using only `initialize`, `initialized`, and `account/rateLimits/read`.
- [ ] Verify fake-server integration, timeout handling, and a real read against the current account.

### Task 2: Native display and installation

- [ ] Implement a draggable overlay displayed while Codex is in the foreground that renders all returned quota windows and local reset times, polls every two minutes, avoids overlapping calls, and shows failures explicitly.
- [ ] Build a self-contained `.app`, install for this user, add user-login startup, and document removal.
- [ ] Run focused tests, compile, launch, inspect the actual UI, and verify live account data without modifying Codex.
