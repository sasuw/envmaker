# Public contributor instructions

envmaker manages separate dotfiles trees using Bash, Perl and GNU Stow.
Contributors keep shared behavior in `bin/` and use the existing package layout
in `templates/dotfiles/`. A contributor preserves ownership checks and tests
every affected CLI entry point, including deletion, migration and recovery.

Before changes, a contributor reads `README.md` and the related references
under `docs/`. A contributor runs `python3 -I scripts/scan_public.py --root .`
before committing and uses `docs/testing.md` to choose checks for the affected
behavior. The full validation command is `bash scripts/check_public.sh`.
Contributors run runtime tests with a temporary HOME and XDG directories. Prerequisites are in
`docs/prerequisites.md`. Tests run without package installation or privileges.

`AGENTS.md` and `.public-agent-template.md` are generated from the same public
template. A maintainer changes that template at its source and regenerates
both outputs together. No private development instructions or configuration
belong in this tree. Publishing a release requires explicit maintainer approval
of the destination and exact commit.
