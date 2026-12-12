## Summary

- What changed and why?

## Verification Checklist (Tern Plugin)

- [ ] `tern plugin reload trajectory` succeeds with `status: "ready"` and `problems: []` (`tern plugin list --json`)
- [ ] `tern ctl css` shows `plugin:local:trajectory:styles` loaded with zero CSS errors in `tern.log`
- [ ] Pure Luau only — no external runtime/binary dependencies introduced
- [ ] Strictly read-only — never writes to or interrupts running agent panes
- [ ] Updated `CHANGELOG.md` (and `plugin.toml` `version` if releasing)
