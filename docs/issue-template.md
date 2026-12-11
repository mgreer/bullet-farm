# Issue template

The same text is the **Spec** template in Linear (Settings → Teams → your team → Templates). The planner agent uses it for every issue.

```markdown
## Context
Why this matters; links to related issues, docs, ADRs.

## Spec
What to build, precisely enough that an agent can do it without asking.

## Files likely touched
- path/or/directory/

## Acceptance criteria
- [ ] Testable outcome 1
- [ ] Testable outcome 2

## Out of scope
What this issue deliberately does not do.
```

Labels: one `area` (one of `areas` in the project's `factory.yaml`, when it lists any), one `size` (S / M / L), plus `parallel-safe` or `needs-human` when they apply. New issues start in **Spec**; the owner moves them to **Ready to implement**.
