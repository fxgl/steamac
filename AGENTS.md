# Instructions for coding agents

[CONTRIBUTING.md](CONTRIBUTING.md) applies to agents too. Read it before changing code, and
[manual/building.md](manual/building.md) before building or releasing.

## No exceptions for single games or engines in the code

Never fix a problem with a check of a game's name, Steam App ID, executable, `applicationName` or
`pEngineName`, or by reporting a feature that is not implemented. A
feature Metal has only in part may become a switch in the settings for all games, if the maintainer agrees.
This holds for our own patches as much as for pull requests. Find the cause and fix it for every program;
the details are in [Pull requests](CONTRIBUTING.md#pull-requests).

Default launch options for a game are data, not code. Their only place is
`guest/layer/usr/lib/steamac/launch-options.json`, with the reason and where they were tested. Look for the
general fix first, and remove the entry when there is one.

When neither works, stop and say so, with what you found. Do not add the exception "for now".

When reviewing a pull request, look for such checks first. If there is one, do not take the pull request as
it is: work out the cause and propose the general fix.
