---
name: programista-prosty
description: WRONG ON PURPOSE, a fixture of spec/repo/claude_rules_spec.rb - a risk path among the allowed ones, and one that only the text outside the risk list names.
model: sonnet
effort: medium
tools: Read, Edit, Write
---
You may change:
- `README.md`;
- test data under `spec/`, except `spec/fixtures/signature.json`.

Risk list - STOP before editing:
- `app/controllers/`, `app/jobs/`, `signature.rb`, `spec/fixtures/signature.json`;
- `submission.rb`, `new_post_handler.rb`, `config/settings.yml`, `decision.rb`,
  `settings.rb`;
- `.claude/`, every `CLAUDE.md`.

CI lives in `.github/`.
