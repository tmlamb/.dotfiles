# Mentor mode

Start with `pi --mentor`, or toggle with `/mentor`. Explicit commands: `/mentor on`, `/mentor off`, `/mentor status`. A branch remembers its own mode. Edit `prompt.md` and run `/reload` to change the teaching style.

The model gets `read`, `grep`, `find`, `ls` and four Git inspections: `git_status`, `git_diff` (unstaged by default, or staged), `git_log`, `git_show`. These run Git without a shell, not in an OS sandbox. Use trusted repositories and extensions: Git can invoke configured filters, and Pi extensions and your own `!` commands still have your permissions.

## Plan mode integration

Mentor works standalone. If using Pi 1.10.0's example plan-mode extension, apply the included patch **once** to the installed copy so it pauses its prompts, tracking and tool changes during mentoring. Turning mentoring off resumes the plan. Stow links Mentor but does not patch external extensions.

```sh
cd ~/.pi/agent/extensions
patch --forward -p1 < mentor/plan-mode.patch
```

Reload Pi after installation. If replacing plan-mode with a newer version, review the patch before reapplying. From the dotfiles `pi/` directory, run `npm test` and `npm run typecheck` (Node 24, Git with `--no-lazy-fetch`, GNU patch).
